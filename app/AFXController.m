#import "AFXController.h"
#import "alienfx/ScreenStateObserver.h"
#import "alienfx/AlienFX_Bridge.hpp"

#import <AppKit/AppKit.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <Carbon/Carbon.h>
#import <ApplicationServices/ApplicationServices.h>

static const NSTimeInterval kAFXHIDWriteInterval = 0.080; /* 12.5 Hz max while dragging */
static const NSInteger kAFXBrightnessStep = 10;
static const NSInteger kAFXSleepPowerIndicatorBrightness = 10;
static const NSTimeInterval kAFXTouchGuardDefaultInterval = 1.0;

static const OSType kAFXHotKeySignature = 'AFXK';
static const UInt32 kAFXHotKeyBrightnessDown = 1;
static const UInt32 kAFXHotKeyBrightnessUp = 2;

static NSString * const kAFXKeyboardBrightnessKey        = @"AFXKeyboardBrightness";
static NSString * const kAFXChassisBrightnessKey         = @"AFXChassisBrightness";
static NSString * const kAFXActiveProfileKey             = @"AFXActiveProfile";
static NSString * const kAFXOffWithDisplayKey            = @"AFXOffWithDisplay";
static NSString * const kAFXOffWhileLockedKey            = @"AFXOffWhileLocked";
static NSString * const kAFXBatteryProfileEnabledKey     = @"AFXBatteryProfileEnabled";
static NSString * const kAFXBatteryKeyboardBrightnessKey = @"AFXBatteryKeyboardBrightness";
static NSString * const kAFXBatteryChassisBrightnessKey  = @"AFXBatteryChassisBrightness";
static NSString * const kAFXTouchGuardEnabledKey         = @"AFXTouchGuardEnabled";
static NSString * const kAFXTouchGuardIntervalKey        = @"AFXTouchGuardInterval";

static NSString * const kAFXProfileDaily  = @"Daily";
static NSString * const kAFXProfileFocus  = @"Focus";
static NSString * const kAFXProfileNight  = @"Night";
static NSString * const kAFXProfileMovie  = @"Movie";
static NSString * const kAFXProfileOff    = @"Lights Off";
static NSString * const kAFXProfileCustom = @"Custom";

static NSArray<NSNumber *> *AFXValidTouchGuardIntervals(void)
{
    return @[@0.3, @0.5, @0.8, @1.0];
}

static NSArray<NSString *> *AFXAllProfiles(void)
{
    return @[kAFXProfileDaily, kAFXProfileFocus, kAFXProfileNight, kAFXProfileMovie, kAFXProfileOff];
}

@interface AFXController () <ScreenStateObserverDelegate>
@property (nonatomic, strong) ScreenStateObserver *screenObserver;
@property (nonatomic) CFRunLoopSourceRef powerSourceRunLoopSource;

@property (nonatomic) EventHotKeyRef brightnessDownHotKey;
@property (nonatomic) EventHotKeyRef brightnessUpHotKey;
@property (nonatomic) EventHandlerRef hotKeyEventHandler;

@property (nonatomic) CFMachPortRef touchGuardTap;
@property (nonatomic) CFRunLoopSourceRef touchGuardSource;
@property (nonatomic) BOOL touchGuardRequested;
@property (nonatomic) NSTimeInterval touchGuardInterval;
@property (nonatomic) NSTimeInterval touchGuardDeadline;
@property (nonatomic) NSUInteger touchGuardRecoveryCount;

@property (nonatomic) NSInteger desiredKeyboardBrightness;
@property (nonatomic) NSInteger desiredChassisBrightness;
@property (nonatomic) NSInteger effectiveKeyboardBrightness;
@property (nonatomic) NSInteger effectiveChassisBrightness;
@property (nonatomic, copy) NSString *activeProfile;

@property (nonatomic) BOOL displaySleeping;
@property (nonatomic) BOOL sessionLocked;
@property (nonatomic) BOOL computerSleeping;
@property (nonatomic) BOOL onBattery;

@property (nonatomic) NSTimeInterval lastKeyboardWrite;
@property (nonatomic) NSTimeInterval lastChassisWrite;
@property (nonatomic) NSInteger pendingKeyboardBrightness;
@property (nonatomic) NSInteger pendingChassisBrightness;
@property (nonatomic) BOOL keyboardWriteScheduled;
@property (nonatomic) BOOL chassisWriteScheduled;

@property (nonatomic) NSUInteger reconnectGeneration;
@property (nonatomic) NSInteger reconnectAttempt;
@property (nonatomic) NSUInteger powerButtonRestoreGeneration;
@property (nonatomic) BOOL started;

- (void)powerSourceDidChange;
@end

static void AFXPowerSourceChangedCB(void *context)
{
    AFXController *ctrl = (__bridge AFXController *)context;
    dispatch_async(dispatch_get_main_queue(), ^{
        [ctrl powerSourceDidChange];
    });
}

static OSStatus AFXHotKeyPressedCB(EventHandlerCallRef nextHandler, EventRef event, void *userData)
{
    EventHotKeyID hotKeyID = {0};
    OSStatus status = GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID,
                                        NULL, sizeof(hotKeyID), NULL, &hotKeyID);
    if (status != noErr || hotKeyID.signature != kAFXHotKeySignature) return eventNotHandledErr;

    AFXController *ctrl = (__bridge AFXController *)userData;
    NSInteger delta = 0;
    if (hotKeyID.id == kAFXHotKeyBrightnessDown) delta = -kAFXBrightnessStep;
    else if (hotKeyID.id == kAFXHotKeyBrightnessUp) delta = kAFXBrightnessStep;
    else return eventNotHandledErr;

    dispatch_async(dispatch_get_main_queue(), ^{
        [ctrl adjustKeyboardBrightnessByDelta:delta];
    });
    return noErr;
}

static CGEventRef AFXTouchGuardCallback(CGEventTapProxy proxy, CGEventType type,
                                        CGEventRef event, void *context)
{
    AFXController *ctrl = (__bridge AFXController *)context;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (ctrl.touchGuardRequested && ctrl.touchGuardTap) {
            CGEventTapEnable(ctrl.touchGuardTap, true);
            ctrl.touchGuardRecoveryCount++;
        }
        return event;
    }
    if (!ctrl.touchGuardRequested) return event;

    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (type == kCGEventKeyDown || type == kCGEventKeyUp) {
        ctrl.touchGuardDeadline = now + ctrl.touchGuardInterval;
    } else if (now < ctrl.touchGuardDeadline &&
               (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseUp ||
                type == kCGEventRightMouseDown || type == kCGEventRightMouseUp)) {
        return NULL;
    }
    return event;
}

@implementation AFXController

+ (instancetype)shared
{
    static AFXController *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [AFXController new]; });
    return s;
}

- (NSString *)keyboardKeyForProfile:(NSString *)profile
{
    return [NSString stringWithFormat:@"AFXProfile.%@.Keyboard", profile];
}

- (NSString *)chassisKeyForProfile:(NSString *)profile
{
    return [NSString stringWithFormat:@"AFXProfile.%@.Chassis", profile];
}

- (void)registerDefaults
{
    NSDictionary *defs = @{
        kAFXKeyboardBrightnessKey:        @35,
        kAFXChassisBrightnessKey:         @35,
        kAFXActiveProfileKey:             kAFXProfileDaily,
        kAFXOffWithDisplayKey:            @YES,
        kAFXOffWhileLockedKey:            @YES,
        kAFXBatteryProfileEnabledKey:     @NO,
        kAFXBatteryKeyboardBrightnessKey: @12,
        kAFXBatteryChassisBrightnessKey:  @0,
        kAFXTouchGuardEnabledKey:         @NO,
        kAFXTouchGuardIntervalKey:        @(kAFXTouchGuardDefaultInterval),
        [self keyboardKeyForProfile:kAFXProfileDaily]: @35,
        [self chassisKeyForProfile:kAFXProfileDaily]:  @35,
        [self keyboardKeyForProfile:kAFXProfileFocus]: @25,
        [self chassisKeyForProfile:kAFXProfileFocus]:  @0,
        [self keyboardKeyForProfile:kAFXProfileNight]: @12,
        [self chassisKeyForProfile:kAFXProfileNight]:  @0,
        [self keyboardKeyForProfile:kAFXProfileMovie]: @5,
        [self chassisKeyForProfile:kAFXProfileMovie]:  @0,
        [self keyboardKeyForProfile:kAFXProfileOff]:   @0,
        [self chassisKeyForProfile:kAFXProfileOff]:    @0,
    };
    [NSUserDefaults.standardUserDefaults registerDefaults:defs];
}

- (void)notifyChanged
{
    if (self.onStateChanged) self.onStateChanged();
}

- (void)start
{
    if (self.started) return;
    self.started = YES;

    [self registerDefaults];
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    self.desiredKeyboardBrightness = MAX(0, MIN(100, [ud integerForKey:kAFXKeyboardBrightnessKey]));
    self.desiredChassisBrightness  = MAX(0, MIN(100, [ud integerForKey:kAFXChassisBrightnessKey]));
    self.activeProfile = [ud stringForKey:kAFXActiveProfileKey] ?: kAFXProfileCustom;
    self.touchGuardRequested = [ud boolForKey:kAFXTouchGuardEnabledKey];
    double iv = [ud doubleForKey:kAFXTouchGuardIntervalKey];
    self.touchGuardInterval = [AFXValidTouchGuardIntervals() containsObject:@(iv)] ? iv : kAFXTouchGuardDefaultInterval;

    self.screenObserver = [ScreenStateObserver new];
    self.screenObserver.delegate = self;

    [self startPowerSourceMonitoring];
    [[AlienFX_Bridge sharedManager] initAlienFx];
    [self registerGlobalHotKeys];
    [self startTouchGuardIfPossible];
    [self applyEffectiveBrightnessImmediate:YES];
}

- (void)shutdown
{
    if (!self.started) return;
    self.started = NO;
    [self stopTouchGuard];
    [self unregisterGlobalHotKeys];
    self.reconnectGeneration++;
    self.powerButtonRestoreGeneration++;
    if (self.powerSourceRunLoopSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), self.powerSourceRunLoopSource, kCFRunLoopDefaultMode);
        CFRelease(self.powerSourceRunLoopSource);
        self.powerSourceRunLoopSource = NULL;
    }
    [[AlienFX_Bridge sharedManager] uninitAlienFx];
}

#pragma mark - Brightness & Throttling

- (void)persistDesiredState
{
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setInteger:self.desiredKeyboardBrightness forKey:kAFXKeyboardBrightnessKey];
    [ud setInteger:self.desiredChassisBrightness forKey:kAFXChassisBrightnessKey];
    [ud setObject:self.activeProfile ?: kAFXProfileCustom forKey:kAFXActiveProfileKey];
}

- (void)setKeyboardBrightness:(NSInteger)value immediate:(BOOL)immediate
{
    self.desiredKeyboardBrightness = MAX(0, MIN(100, value));
    self.activeProfile = kAFXProfileCustom;
    [self persistDesiredState];
    [self applyEffectiveBrightnessImmediate:immediate];
}

- (void)setChassisBrightness:(NSInteger)value immediate:(BOOL)immediate
{
    self.desiredChassisBrightness = MAX(0, MIN(100, value));
    self.activeProfile = kAFXProfileCustom;
    [self persistDesiredState];
    [self applyEffectiveBrightnessImmediate:immediate];
}

- (void)adjustKeyboardBrightnessByDelta:(NSInteger)delta
{
    NSInteger nv = MAX(0, MIN(100, self.desiredKeyboardBrightness + delta));
    if (nv == self.desiredKeyboardBrightness) return;
    [self setKeyboardBrightness:nv immediate:YES];
}

- (void)sendKeyboardThrottled:(NSInteger)value immediate:(BOOL)immediate
{
    self.pendingKeyboardBrightness = value;
    if (self.computerSleeping) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSTimeInterval elapsed = now - self.lastKeyboardWrite;
    if (immediate || elapsed >= kAFXHIDWriteInterval) {
        self.keyboardWriteScheduled = NO;
        self.lastKeyboardWrite = now;
        [[AlienFX_Bridge sharedManager] setKeyboardBrightness:(uint8_t)value];
        return;
    }
    if (self.keyboardWriteScheduled) return;
    self.keyboardWriteScheduled = YES;
    NSTimeInterval delay = MAX(0.001, kAFXHIDWriteInterval - elapsed);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.keyboardWriteScheduled = NO;
        if (self.computerSleeping) return;
        self.lastKeyboardWrite = NSProcessInfo.processInfo.systemUptime;
        [[AlienFX_Bridge sharedManager] setKeyboardBrightness:(uint8_t)self.pendingKeyboardBrightness];
    });
}

- (void)sendChassisThrottled:(NSInteger)value immediate:(BOOL)immediate
{
    self.pendingChassisBrightness = value;
    if (self.computerSleeping) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSTimeInterval elapsed = now - self.lastChassisWrite;
    if (immediate || elapsed >= kAFXHIDWriteInterval) {
        self.chassisWriteScheduled = NO;
        self.lastChassisWrite = now;
        [[AlienFX_Bridge sharedManager] setChassisBrightness:(uint8_t)value];
        return;
    }
    if (self.chassisWriteScheduled) return;
    self.chassisWriteScheduled = YES;
    NSTimeInterval delay = MAX(0.001, kAFXHIDWriteInterval - elapsed);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.chassisWriteScheduled = NO;
        if (self.computerSleeping) return;
        self.lastChassisWrite = NSProcessInfo.processInfo.systemUptime;
        [[AlienFX_Bridge sharedManager] setChassisBrightness:(uint8_t)self.pendingChassisBrightness];
    });
}

- (BOOL)shouldForceLightsOff
{
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    BOOL d = self.displaySleeping && [ud boolForKey:kAFXOffWithDisplayKey];
    BOOL l = self.sessionLocked && [ud boolForKey:kAFXOffWhileLockedKey];
    return d || l;
}

- (void)calculateEffectiveKeyboard:(NSInteger *)kb chassis:(NSInteger *)ch
{
    if ([self shouldForceLightsOff]) {
        *kb = 0; *ch = 0; return;
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (self.onBattery && [ud boolForKey:kAFXBatteryProfileEnabledKey]) {
        *kb = [ud integerForKey:kAFXBatteryKeyboardBrightnessKey];
        *ch = [ud integerForKey:kAFXBatteryChassisBrightnessKey];
        return;
    }
    *kb = self.desiredKeyboardBrightness;
    *ch = self.desiredChassisBrightness;
}

- (void)applyEffectiveBrightnessImmediate:(BOOL)immediate
{
    NSInteger kb = 0, ch = 0;
    [self calculateEffectiveKeyboard:&kb chassis:&ch];
    self.effectiveKeyboardBrightness = kb;
    self.effectiveChassisBrightness  = ch;

    AlienFX_Bridge *bridge = AlienFX_Bridge.sharedManager;
    if ([bridge keyboardConnected]) {
        [self sendKeyboardThrottled:kb immediate:immediate];
    }
    if ([bridge chassisConnected]) {
        if ([self shouldForceLightsOff]) {
            if (immediate) {
                [bridge setChassisSleepStateWithPowerBrightness:(uint8_t)kAFXSleepPowerIndicatorBrightness];
            }
        } else {
            [self sendChassisThrottled:ch immediate:immediate];
        }
    }
    if (!self.computerSleeping && (![bridge keyboardConnected] || ![bridge chassisConnected])) {
        [self scheduleReconnectStartingAtAttempt:0 delay:0.25];
    }
    [self notifyChanged];
}

#pragma mark - Presets & Automation

- (void)applyProfile:(NSString *)profile
{
    if (![AFXAllProfiles() containsObject:profile]) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    self.desiredKeyboardBrightness = MAX(0, MIN(100, [ud integerForKey:[self keyboardKeyForProfile:profile]]));
    self.desiredChassisBrightness  = MAX(0, MIN(100, [ud integerForKey:[self chassisKeyForProfile:profile]]));
    self.activeProfile = profile;
    [self persistDesiredState];
    [self applyEffectiveBrightnessImmediate:YES];
}

- (void)saveCurrentAsProfile:(NSString *)profile
{
    if (![AFXAllProfiles() containsObject:profile]) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setInteger:self.desiredKeyboardBrightness forKey:[self keyboardKeyForProfile:profile]];
    [ud setInteger:self.desiredChassisBrightness  forKey:[self chassisKeyForProfile:profile]];
    self.activeProfile = profile;
    [self persistDesiredState];
    [self notifyChanged];
}

- (void)setOffWithDisplay:(BOOL)on
{
    [NSUserDefaults.standardUserDefaults setBool:on forKey:kAFXOffWithDisplayKey];
    [self applyEffectiveBrightnessImmediate:YES];
}

- (void)setOffWhileLocked:(BOOL)on
{
    [NSUserDefaults.standardUserDefaults setBool:on forKey:kAFXOffWhileLockedKey];
    [self applyEffectiveBrightnessImmediate:YES];
}

- (void)setBatteryProfileEnabled:(BOOL)on
{
    [NSUserDefaults.standardUserDefaults setBool:on forKey:kAFXBatteryProfileEnabledKey];
    [self applyEffectiveBrightnessImmediate:YES];
}

- (void)saveCurrentAsBatteryProfile
{
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setInteger:self.desiredKeyboardBrightness forKey:kAFXBatteryKeyboardBrightnessKey];
    [ud setInteger:self.desiredChassisBrightness  forKey:kAFXBatteryChassisBrightnessKey];
    if (self.onBattery && [ud boolForKey:kAFXBatteryProfileEnabledKey]) {
        [self applyEffectiveBrightnessImmediate:YES];
    } else {
        [self notifyChanged];
    }
}

#pragma mark - Touch Guard

- (void)startTouchGuardIfPossible
{
    if (!self.touchGuardRequested) return;
    if (!AXIsProcessTrusted() || !CGPreflightListenEventAccess()) {
        [self stopTouchGuard];
        return;
    }
    if (self.touchGuardTap && CFMachPortIsValid(self.touchGuardTap)) {
        if (!CGEventTapIsEnabled(self.touchGuardTap)) CGEventTapEnable(self.touchGuardTap, true);
        return;
    }
    [self stopTouchGuard];
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
        CGEventMaskBit(kCGEventLeftMouseDown) | CGEventMaskBit(kCGEventLeftMouseUp) |
        CGEventMaskBit(kCGEventRightMouseDown) | CGEventMaskBit(kCGEventRightMouseUp);
    self.touchGuardTap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap,
                                          kCGEventTapOptionDefault, mask,
                                          AFXTouchGuardCallback, (__bridge void *)self);
    if (!self.touchGuardTap) return;
    self.touchGuardSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, self.touchGuardTap, 0);
    if (!self.touchGuardSource) { [self stopTouchGuard]; return; }
    CFRunLoopAddSource(CFRunLoopGetMain(), self.touchGuardSource, kCFRunLoopCommonModes);
    CGEventTapEnable(self.touchGuardTap, true);
}

- (void)stopTouchGuard
{
    if (self.touchGuardTap) {
        CGEventTapEnable(self.touchGuardTap, false);
        CFMachPortInvalidate(self.touchGuardTap);
    }
    if (self.touchGuardSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), self.touchGuardSource, kCFRunLoopCommonModes);
        CFRunLoopSourceInvalidate(self.touchGuardSource);
        CFRelease(self.touchGuardSource);
        self.touchGuardSource = NULL;
    }
    if (self.touchGuardTap) {
        CFRelease(self.touchGuardTap);
        self.touchGuardTap = NULL;
    }
    self.touchGuardDeadline = 0;
}

- (NSString *)touchGuardStatus
{
    if (!self.touchGuardRequested) return @"off";
    if (!AXIsProcessTrusted() || !CGPreflightListenEventAccess()) return @"permission";
    if (!self.touchGuardTap || !CFMachPortIsValid(self.touchGuardTap)) return @"unavailable";
    return CGEventTapIsEnabled(self.touchGuardTap) ? @"active" : @"disabled";
}

- (void)setTouchGuardEnabled:(BOOL)on promptPermissions:(BOOL)prompt
{
    self.touchGuardRequested = on;
    [NSUserDefaults.standardUserDefaults setBool:on forKey:kAFXTouchGuardEnabledKey];
    if (!on) {
        [self stopTouchGuard];
    } else {
        if (prompt && (!AXIsProcessTrusted() || !CGPreflightListenEventAccess())) {
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{
                (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES
            });
            CGRequestListenEventAccess();
        }
        [self startTouchGuardIfPossible];
    }
    [self notifyChanged];
}

- (void)setTouchGuardInterval:(double)seconds
{
    NSNumber *boxed = @(round(seconds * 10.0) / 10.0);
    if (![AFXValidTouchGuardIntervals() containsObject:boxed]) return;
    _touchGuardInterval = boxed.doubleValue;
    self.touchGuardDeadline = 0;
    [NSUserDefaults.standardUserDefaults setDouble:_touchGuardInterval forKey:kAFXTouchGuardIntervalKey];
    [self notifyChanged];
}

#pragma mark - Global HotKeys (Ctrl+Option+F5 / F6)

- (void)registerGlobalHotKeys
{
    EventTypeSpec hotKeyEvent = {kEventClassKeyboard, kEventHotKeyPressed};
    if (InstallApplicationEventHandler(&AFXHotKeyPressedCB, 1, &hotKeyEvent,
                                       (__bridge void *)self, &_hotKeyEventHandler) != noErr) {
        self.hotKeyEventHandler = NULL;
        return;
    }
    EventHotKeyID downID = {kAFXHotKeySignature, kAFXHotKeyBrightnessDown};
    EventHotKeyID upID   = {kAFXHotKeySignature, kAFXHotKeyBrightnessUp};
    if (RegisterEventHotKey(kVK_F5, controlKey | optionKey, downID,
                            GetApplicationEventTarget(), 0, &_brightnessDownHotKey) != noErr)
        self.brightnessDownHotKey = NULL;
    if (RegisterEventHotKey(kVK_F6, controlKey | optionKey, upID,
                            GetApplicationEventTarget(), 0, &_brightnessUpHotKey) != noErr)
        self.brightnessUpHotKey = NULL;
}

- (void)unregisterGlobalHotKeys
{
    if (self.brightnessDownHotKey) { UnregisterEventHotKey(self.brightnessDownHotKey); self.brightnessDownHotKey = NULL; }
    if (self.brightnessUpHotKey)   { UnregisterEventHotKey(self.brightnessUpHotKey);   self.brightnessUpHotKey = NULL; }
    if (self.hotKeyEventHandler)   { RemoveEventHandler(self.hotKeyEventHandler);      self.hotKeyEventHandler = NULL; }
}

#pragma mark - Power Source

- (void)startPowerSourceMonitoring
{
    self.onBattery = [self queryOnBattery];
    self.powerSourceRunLoopSource = IOPSNotificationCreateRunLoopSource(AFXPowerSourceChangedCB, (__bridge void *)self);
    if (self.powerSourceRunLoopSource) {
        CFRunLoopAddSource(CFRunLoopGetMain(), self.powerSourceRunLoopSource, kCFRunLoopDefaultMode);
    }
}

- (BOOL)queryOnBattery
{
    CFTypeRef snap = IOPSCopyPowerSourcesInfo();
    if (!snap) return NO;
    CFStringRef type = IOPSGetProvidingPowerSourceType(snap);
    BOOL batt = type && CFStringCompare(type, CFSTR(kIOPSBatteryPowerValue), 0) == kCFCompareEqualTo;
    CFRelease(snap);
    return batt;
}

- (void)powerSourceDidChange
{
    BOOL b = [self queryOnBattery];
    if (b == self.onBattery) return;
    self.onBattery = b;
    [self applyEffectiveBrightnessImmediate:YES];
}

#pragma mark - ScreenStateObserverDelegate

- (void)screenDidSleep
{
    self.displaySleeping = YES;
    self.powerButtonRestoreGeneration++;
    [self applyEffectiveBrightnessImmediate:YES];
}

- (void)screenDidWake
{
    self.displaySleeping = NO;
    [self applyEffectiveBrightnessImmediate:YES];
    [self schedulePowerButtonRestoreAfterWake];
}

- (void)sessionDidLock
{
    self.sessionLocked = YES;
    self.powerButtonRestoreGeneration++;
    [self applyEffectiveBrightnessImmediate:YES];
}

- (void)sessionDidUnlock
{
    self.sessionLocked = NO;
    [self applyEffectiveBrightnessImmediate:YES];
    [self schedulePowerButtonRestoreAfterWake];
}

- (void)computerSleep
{
    AlienFX_Bridge *bridge = AlienFX_Bridge.sharedManager;
    if ([bridge keyboardConnected]) [bridge setKeyboardBrightness:0];
    if ([bridge chassisConnected]) {
        [bridge setChassisSleepStateWithPowerBrightness:(uint8_t)kAFXSleepPowerIndicatorBrightness];
    }
    self.computerSleeping = YES;
    self.reconnectGeneration++;
    self.powerButtonRestoreGeneration++;
    [bridge uninitAlienFx];
    [self notifyChanged];
}

- (void)computerWake
{
    self.computerSleeping = NO;
    [self scheduleReconnectStartingAtAttempt:0 delay:1.0];
}

- (void)schedulePowerButtonRestoreAfterWake
{
    if (self.computerSleeping || [self shouldForceLightsOff]) return;
    NSUInteger gen = ++self.powerButtonRestoreGeneration;
    const NSTimeInterval delays[] = {0.75, 2.0};
    for (int i = 0; i < 2; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gen != self.powerButtonRestoreGeneration || self.computerSleeping || [self shouldForceLightsOff]) return;
            AlienFX_Bridge *bridge = AlienFX_Bridge.sharedManager;
            if (![bridge chassisConnected]) return;
            NSInteger pb = MAX(0, MIN(100, self.effectiveChassisBrightness));
            if (pb > 0) [bridge setPowerButtonBrightness:(uint8_t)pb];
        });
    }
}

#pragma mark - Reconnect & Permissions

- (BOOL)keyboardNeedsInputMonitoring
{
    AlienFX_Bridge *bridge = AlienFX_Bridge.sharedManager;
    if ([bridge keyboardConnected]) return NO;
    return !CGPreflightListenEventAccess() || [bridge keyboardBlockedByInputMonitoring];
}

- (void)reconnectInteractive:(BOOL)interactive
{
    if (!interactive || ![self keyboardNeedsInputMonitoring]) {
        [self scheduleReconnectStartingAtAttempt:0 delay:0.0];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp activateIgnoringOtherApps:YES];
        CGRequestListenEventAccess();
        [self scheduleReconnectStartingAtAttempt:0 delay:0.0];
        if (CGPreflightListenEventAccess()) return;
        [self openInputMonitoringSettings];
        [self retryAfterInputMonitoring:self.reconnectGeneration remaining:90];
    });
}

- (void)retryAfterInputMonitoring:(NSUInteger)gen remaining:(NSInteger)rem
{
    if (rem <= 0 || gen != self.reconnectGeneration || self.computerSleeping) return;
    if (CGPreflightListenEventAccess()) {
        [self scheduleReconnectStartingAtAttempt:0 delay:0.0];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self retryAfterInputMonitoring:gen remaining:rem - 1];
    });
}

- (void)openInputMonitoringSettings
{
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"];
    [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)openAccessibilitySettings
{
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)scheduleReconnectStartingAtAttempt:(NSInteger)attempt delay:(NSTimeInterval)delay
{
    if (self.computerSleeping) return;
    NSUInteger gen = ++self.reconnectGeneration;
    self.reconnectAttempt = attempt;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gen != self.reconnectGeneration || self.computerSleeping) return;
        [self performReconnectAttempt:attempt generation:gen];
    });
}

- (void)performReconnectAttempt:(NSInteger)attempt generation:(NSUInteger)gen
{
    if (gen != self.reconnectGeneration || self.computerSleeping) return;
    [[AlienFX_Bridge sharedManager] initAlienFx];
    AlienFX_Bridge *bridge = AlienFX_Bridge.sharedManager;
    NSLog(@"[AFX] initAlienFx attempt=%ld kb=%d(rc=%d) ch=%d(rc=%d) inputMon=%d ax=%d",
          (long)attempt,
          [bridge keyboardConnected], [bridge keyboardInitStatus],
          [bridge chassisConnected], [bridge chassisInitStatus],
          CGPreflightListenEventAccess(), AXIsProcessTrusted());
    [self startTouchGuardIfPossible];
    [self notifyChanged];

    if ([bridge keyboardConnected] && [bridge chassisConnected]) {
        self.reconnectAttempt = attempt;
        [self applyEffectiveBrightnessImmediate:YES];
        if (![self shouldForceLightsOff]) [self schedulePowerButtonRestoreAfterWake];
        return;
    }
    if (attempt >= 4) return;
    static const NSTimeInterval delays[] = {1.0, 2.0, 3.0, 5.0, 8.0};
    NSTimeInterval nextDelay = delays[MIN((NSInteger)4, attempt + 1)];
    self.reconnectAttempt = attempt + 1;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(nextDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gen != self.reconnectGeneration || self.computerSleeping) return;
        [self performReconnectAttempt:attempt + 1 generation:gen];
    });
}

#pragma mark - Snapshot for UI & Popover

- (NSDictionary *)snapshot
{
    [self startTouchGuardIfPossible];
    AlienFX_Bridge *bridge = AlienFX_Bridge.sharedManager;
    /* 若权限刚刚被系统批准但键盘尚未连接，自动静默触发重连（带 5s 冷却） */
    if (!self.computerSleeping && ![bridge keyboardConnected] && CGPreflightListenEventAccess()) {
        static NSTimeInterval sLastAutoReconnect = 0;
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        if (now - sLastAutoReconnect >= 5.0) {
            sLastAutoReconnect = now;
            [self scheduleReconnectStartingAtAttempt:0 delay:0.2];
        }
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;

    NSMutableArray *profiles = [NSMutableArray array];
    for (NSString *name in AFXAllProfiles()) {
        [profiles addObject:@{
            @"id":       name,
            @"keyboard": @([ud integerForKey:[self keyboardKeyForProfile:name]]),
            @"chassis":  @([ud integerForKey:[self chassisKeyForProfile:name]])
        }];
    }

    return @{
        @"keyboardConnected":    @([bridge keyboardConnected]),
        @"chassisConnected":     @([bridge chassisConnected]),
        @"needsInputMonitoring": @([self keyboardNeedsInputMonitoring]),
        @"accessibilityGranted": @(AXIsProcessTrusted()),
        @"inputMonitoringGranted": @(CGPreflightListenEventAccess()),
        @"keyboardBrightness":   @(self.desiredKeyboardBrightness),
        @"chassisBrightness":    @(self.desiredChassisBrightness),
        @"effectiveKeyboard":    @(self.effectiveKeyboardBrightness),
        @"effectiveChassis":     @(self.effectiveChassisBrightness),
        @"activeProfile":        self.activeProfile ?: kAFXProfileCustom,
        @"profiles":             profiles,
        @"offWithDisplay":       @([ud boolForKey:kAFXOffWithDisplayKey]),
        @"offWhileLocked":       @([ud boolForKey:kAFXOffWhileLockedKey]),
        @"batteryProfileEnabled":@([ud boolForKey:kAFXBatteryProfileEnabledKey]),
        @"batteryKeyboard":      @([ud integerForKey:kAFXBatteryKeyboardBrightnessKey]),
        @"batteryChassis":       @([ud integerForKey:kAFXBatteryChassisBrightnessKey]),
        @"onBattery":            @(self.onBattery),
        @"touchGuardEnabled":    @(self.touchGuardRequested),
        @"touchGuardInterval":   @(self.touchGuardInterval),
        @"touchGuardStatus":     [self touchGuardStatus],
        @"hotKeysRegistered":    @(self.brightnessDownHotKey != NULL && self.brightnessUpHotKey != NULL)
    };
}

@end
