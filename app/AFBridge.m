#import "AFBridge.h"
#import "curve.h"
#import "SysMonitor.h"
#import "AFXController.h"
#import <AppKit/AppKit.h>

/* 本版本 App 要求的驱动版本。主版本必须一致，次版本不能低于此值。 */
static NSString * const AFRequiredDriverVersion = @"2.1.0";
static NSString * const AFLanguageKey = @"AlienFanLanguage";
static NSString * const AFStartMinimizedKey = @"AlienFanStartMinimized";
static NSString * const AFMenuTempSourceKey = @"AlienFanMenuTempSource";
static NSString * const AFTempUnitKey = @"AlienFanTempUnit";
static NSString * const AFLaunchAgentLabel = @"com.dongdong.FanControl";
static NSString * const AFLaunchAgentFile = @"com.dongdong.FanControl.plist";

@implementation AFBridge
{
    NSArray<NSNumber *> *_cachedPowers;
}

+ (NSString *)currentLanguage
{
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:AFLanguageKey];
    if ([saved isEqualToString:@"en"] || [saved isEqualToString:@"zh"]) return saved;
    NSString *preferred = [[NSLocale preferredLanguages] firstObject] ?: @"";
    return [preferred hasPrefix:@"zh"] ? @"zh" : @"en";
}

#pragma mark - 启动与状态栏设置

+ (BOOL)startMinimized
{
    return [[NSUserDefaults standardUserDefaults] boolForKey:AFStartMinimizedKey];
}

+ (void)setStartMinimized:(BOOL)on
{
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:on forKey:AFStartMinimizedKey];
    [ud synchronize];
}

+ (NSInteger)menuTempSource
{
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:AFMenuTempSourceKey];
    return (v >= 0 && v <= 2) ? v : 0;   /* 0=最高温 1=CPU 2=显卡，默认最高温 */
}

+ (void)setMenuTempSource:(NSInteger)source
{
    if (source < 0 || source > 2) source = 0;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:source forKey:AFMenuTempSourceKey];
    [ud synchronize];
}

/* 温度显示单位：0 = 摄氏度, 1 = 华氏度（默认摄氏） */
+ (NSInteger)tempUnit
{
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:AFTempUnitKey];
    return (v == 1) ? 1 : 0;
}

+ (void)setTempUnit:(NSInteger)unit
{
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:(unit == 1 ? 1 : 0) forKey:AFTempUnitKey];
    [ud synchronize];
}

/* 显示层换算：摄氏度 → 显示值。内部温度计算不受影响。 */
+ (int)displayTemp:(int)celsius
{
    if ([self tempUnit] == 1) {
        return (int)lround(celsius * 9.0 / 5.0 + 32.0);
    }
    return celsius;
}

+ (NSString *)launchAgentPath
{
    return [NSHomeDirectory() stringByAppendingPathComponent:
            [@"Library/LaunchAgents" stringByAppendingPathComponent:AFLaunchAgentFile]];
}

+ (BOOL)isLaunchAtLogin
{
    return [[NSFileManager defaultManager] fileExistsAtPath:[self launchAgentPath]];
}

+ (BOOL)setLaunchAtLogin:(BOOL)on
{
    NSString *path = [self launchAgentPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!on) {
        if ([fm fileExistsAtPath:path]) return [fm removeItemAtPath:path error:NULL];
        return YES;
    }

    NSString *bundlePath = [[NSBundle mainBundle] bundlePath] ?: @"";
    if (!bundlePath.length) return NO;
    /* 通过 LaunchServices (open -a) 在 Aqua 图形会话中启动 .app：
       直接由 launchd 拉起裸 Mach-O + ProcessType=Background 会导致 macOS TCC
       在重启后丢掉 .app 包归属，从而触发“明明给了输入监控权限却仍报无权限”。 */
    NSString *xml = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        @"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        @"<plist version=\"1.0\"><dict>\n"
        @"  <key>Label</key><string>%@</string>\n"
        @"  <key>AssociatedBundleIdentifiers</key><string>com.dongdong.FanControl</string>\n"
        @"  <key>LimitLoadToSessionType</key><string>Aqua</string>\n"
        @"  <key>ProgramArguments</key><array>\n"
        @"    <string>/usr/bin/open</string>\n"
        @"    <string>-a</string>\n"
        @"    <string>%@</string>\n"
        @"    <string>--args</string>\n"
        @"    <string>--background</string>\n"
        @"  </array>\n"
        @"  <key>RunAtLoad</key><true/>\n"
        @"  <key>KeepAlive</key><false/>\n"
        @"</dict></plist>\n", AFLaunchAgentLabel, bundlePath];

    NSString *dir = [path stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    return [xml writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

+ (NSDictionary *)appSettings
{
    return @{
        @"launchAtLogin":   @([self isLaunchAtLogin]),
        @"startMinimized":  @([self startMinimized]),
        @"menuTempSource":  @([self menuTempSource]),
        @"tempUnit":        @([self tempUnit])
    };
}

#pragma mark - 驱动绑定与状态

/* 解析 "2.1.0" → @[@2,@1,@0]，用于版本兼容判断 */
static NSArray<NSNumber *> *AFParseVersion(NSString *s)
{
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *part in [s componentsSeparatedByString:@"."]) {
        NSInteger v = [part integerValue];
        [out addObject:@(MAX(0, v))];
    }
    while (out.count < 3) [out addObject:@0];
    return [out subarrayWithRange:NSMakeRange(0, 3)];
}

static BOOL AFVersionCompatible(NSString *installed, NSString *required)
{
    if (installed.length == 0) return NO;
    NSArray<NSNumber *> *a = AFParseVersion(installed);
    NSArray<NSNumber *> *b = AFParseVersion(required);
    if (a[0].integerValue != b[0].integerValue) return NO;   /* 主版本必须一致 */
    if (a[1].integerValue != b[1].integerValue) return a[1].integerValue > b[1].integerValue;
    return a[2].integerValue >= b[2].integerValue;
}

- (NSString *)installedKextVersionFromDisk
{
    NSArray *paths = @[
        @"/Library/Extensions/AlienFan.kext/Contents/Info.plist",
        @"/System/Library/Extensions/AlienFan.kext/Contents/Info.plist"
    ];
    for (NSString *path in paths) {
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:path];
        NSString *v = info[@"CFBundleVersion"] ?: info[@"CFBundleShortVersionString"];
        if ([v isKindOfClass:[NSString class]] && v.length) return v;
    }
    return @"";
}

- (NSDictionary *)driverStatus
{
    AFDriverScan scan;
    int rc = af_scan(&scan);
    if (rc < 0) memset(&scan, 0, sizeof(scan));

    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL installed = [fm fileExistsAtPath:@"/Library/Extensions/AlienFan.kext"];
    BOOL cliInstalled = [fm fileExistsAtPath:@"/usr/local/bin/alienfanctl"];

    NSString *kextVer = @"";
    if (scan.bundleVersion[0]) kextVer = [NSString stringWithUTF8String:scan.bundleVersion];
    if (!kextVer.length) kextVer = [self installedKextVersionFromDisk];

    AFFan fans[AF_MAX_FANS] = {0};
    int nf = [_engine readFans:fans max:AF_MAX_FANS];
    AFInfo inf = _engine.info;

    NSString *appVer = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    BOOL compatible = AFVersionCompatible(kextVer, AFRequiredDriverVersion);

    return @{
        @"installed":       @(installed),
        @"cliInstalled":    @(cliInstalled),
        @"loaded":          @(scan.instances > 0),
        @"instances":       @(scan.instances),
        @"readyInstances":  @(scan.readyInstances),
        @"userClient":      @(_engine.connected),
        @"role":            scan.role[0] ? [NSString stringWithUTF8String:scan.role] : @"",
        @"diag":            scan.diag[0] ? [NSString stringWithUTF8String:scan.diag] : @"",
        @"device":          scan.device[0] ? [NSString stringWithUTF8String:scan.device] : @"",
        @"kextVersion":     kextVer,
        @"requiredVersion": AFRequiredDriverVersion,
        @"appVersion":      appVer,
        @"compatible":      @(compatible),
        @"fanCount":        @(scan.fanCount >= 0 ? scan.fanCount : inf.fans),
        @"sensorCount":     @(scan.sensorCount >= 0 ? scan.sensorCount : inf.sensors),
        @"powerCount":      @(scan.powerCount >= 0 ? scan.powerCount : inf.powers),
        @"systemId":        @(scan.systemId),
        @"boost":           @(nf > 0 ? fans[0].boost : -1),
        @"mode":            @([_engine currentPowerRaw]),
        @"lastError":       _engine.lastError ?: @""
    };
}

- (instancetype)initWithEngine:(AFCurveEngine *)engine
{
    if ((self = [super init])) {
        _engine = engine;
        NSArray *loaded = [engine loadPresets];
        _presets = [loaded mutableCopy] ?: [NSMutableArray array];
        if (_presets.count == 0) _presets = [[self builtinPresets] mutableCopy];
        _activeName = [engine loadActiveName] ?: @"性能";
        if (![self presetNamed:_activeName]) _activeName = ((AFPreset *)_presets[0]).name;
        engine.activePreset = [self presetNamed:_activeName];

        /* 一次性升级：把内置三套的旧稀疏曲线（3–4 点）换成 12 点密集版。
           只替换曲线点，保留用户对该预设做的模式 / G 模式 / boost 等设置；
           用户自定义的其它预设完全不动。用标记确保只升一次，之后用户改点不会被重置。 */
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if (![ud boolForKey:@"AlienFanCurveDenseV2"]) {
            NSDictionary *builtins = @{
                @"静音": [AFPreset defaultQuiet],
                @"均衡": [AFPreset defaultBalanced],
                @"性能": [AFPreset defaultPerformance]
            };
            BOOL changed = NO;
            for (AFPreset *p in _presets) {
                AFPreset *def = builtins[p.name];
                if (def && p.points.count < def.points.count) {
                    p.points = def.points;
                    changed = YES;
                }
            }
            [ud setBool:YES forKey:@"AlienFanCurveDenseV2"];
            if (changed) [_engine savePresets:_presets activeName:_activeName];
        }

        /* Area-51m R2 / AMW1 适配迁移（一次性）：
         * 1) 为旧版 powerRaw=-1 的三套内置预设补齐正确的散热模式（静音→0xA3，均衡/性能→0x00 解锁）；
         * 2) 修正旧版拖动残留的越界点并落盘。 */
        if (![ud boolForKey:@"AlienFanAMW1PresetFixV1"]) {
            NSDictionary *builtins = @{
                @"静音": [AFPreset defaultQuiet],
                @"均衡": [AFPreset defaultBalanced],
                @"性能": [AFPreset defaultPerformance]
            };
            BOOL changed = NO;
            for (NSUInteger i = 0; i < _presets.count; i++) {
                AFPreset *p = _presets[i];
                AFPreset *def = builtins[p.name];
                if (def && p.powerRaw < 0) {
                    _presets[i] = [def copy];
                    changed = YES;
                }
            }
            [ud setBool:YES forKey:@"AlienFanAMW1PresetFixV1"];
            if (changed) {
                _engine.activePreset = [self presetNamed:_activeName] ?: _presets[0];
                [_engine savePresets:_presets activeName:_activeName];
            }
        }
    }
    return self;
}

#pragma mark - 预设

- (AFPreset *)presetNamed:(NSString *)name
{
    for (AFPreset *p in _presets) if ([p.name isEqualToString:name]) return p;
    return nil;
}

- (NSArray<AFPreset *> *)builtinPresets
{
    return @[[AFPreset defaultQuiet], [AFPreset defaultBalanced], [AFPreset defaultPerformance]];
}

- (void)resetToBuiltins
{
    _presets = [[self builtinPresets] mutableCopy];
    _activeName = @"性能";
    _engine.activePreset = [self presetNamed:_activeName];
    [self persistPresets];
}

- (void)persistPresets
{
    [_engine savePresets:_presets activeName:_activeName];
    if (_onPresetsChanged) _onPresetsChanged();
}

- (void)activatePresetNamed:(NSString *)name
{
    AFPreset *p = [self presetNamed:name];
    if (!p) return;
    _activeName = name;
    _engine.activePreset = p;
    [self persistPresets];
}

#pragma mark - JS 消息入口

- (void)userContentController:(WKUserContentController *)uc
      didReceiveScriptMessage:(WKScriptMessage *)message
{
    if (![message.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *body = message.body;
    id ident = body[@"id"] ?: @0;
    NSString *cmd = body[@"cmd"] ?: @"";
    NSDictionary *args = [body[@"args"] isKindOfClass:[NSDictionary class]] ? body[@"args"] : @{};

    NSMutableDictionary *reply = [NSMutableDictionary dictionaryWithObject:@YES forKey:@"ok"];
    id data = nil;

    if ([cmd isEqualToString:@"getState"]) {
        data = [self stateSnapshot];
    } else if ([cmd isEqualToString:@"getDriverStatus"]) {
        data = [self driverStatus];
    } else if ([cmd isEqualToString:@"setLanguage"]) {
        NSString *lang = [args[@"language"] isEqualToString:@"en"] ? @"en" : @"zh";
        [[NSUserDefaults standardUserDefaults] setObject:lang forKey:AFLanguageKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
        data = @{@"language": lang};
        if (_onLanguageChanged) _onLanguageChanged(lang);
    } else if ([cmd isEqualToString:@"getAppSettings"]) {
        data = [AFBridge appSettings];
    } else if ([cmd isEqualToString:@"setLaunchAtLogin"]) {
        BOOL ok = [AFBridge setLaunchAtLogin:[args[@"on"] boolValue]];
        reply[@"ok"] = @(ok);
        if (!ok) reply[@"error"] = @"无法写入登录项";
        data = [AFBridge appSettings];
    } else if ([cmd isEqualToString:@"setStartMinimized"]) {
        [AFBridge setStartMinimized:[args[@"on"] boolValue]];
        data = [AFBridge appSettings];
    } else if ([cmd isEqualToString:@"setMenuTempSource"]) {
        [AFBridge setMenuTempSource:[args[@"source"] integerValue]];
        data = [AFBridge appSettings];
        if (_onMenuTempSourceChanged) _onMenuTempSourceChanged();
    } else if ([cmd isEqualToString:@"setTempUnit"]) {
        [AFBridge setTempUnit:[args[@"unit"] integerValue]];
        data = [AFBridge appSettings];
        if (_onTempUnitChanged) _onTempUnitChanged();
    } else if ([cmd isEqualToString:@"setBoost"]) {
        /* 手动档位与曲线引擎互斥：点固定档位即视为人工接管风扇。
           不先停引擎的话，timer 下一拍会按温度曲线覆盖刚下发的 boost，
           表现就是「点了多级调节没反应、关掉曲线才生效」。 */
        BOOL wasRunning = _engine.running;
        if (wasRunning) {
            [_engine stop];
            if (_onEngineChanged) _onEngineChanged(NO);
        }
        int index = [args[@"index"] intValue];
        int pct = [args[@"pct"] intValue];
        pct = MAX(0, MIN(100, pct));
        BOOL ok = index < 0 ? [_engine setFixedBoost:pct] : [_engine setFanBoost:index percent:pct];
        reply[@"ok"] = @(ok);
        if (!ok) reply[@"error"] = _engine.lastError ?: @"下发失败";
        data = @{@"curveStopped": @(wasRunning)};
    } else if ([cmd isEqualToString:@"setPower"]) {
        int raw = [args[@"raw"] intValue];
        BOOL curveStopped = NO;
        /* 切换到非手动（非 0x00）的 BIOS 原生模式时自动停用曲线，避免 2 秒后被曲线拉回 0x00 */
        if (raw != 0x00 && _engine.running) {
            [_engine stop];
            curveStopped = YES;
            if (_onEngineChanged) _onEngineChanged(NO);
        }
        BOOL ok = [_engine setPowerRaw:raw];
        if (ok && raw != 0x00) {
            [_engine setFixedBoost:0];
        }
        reply[@"ok"] = @(ok);
        if (!ok) reply[@"error"] = _engine.lastError ?: @"设置模式失败";
        data = @{@"curveStopped": @(curveStopped)};
    } else if ([cmd isEqualToString:@"setGMode"]) {
        BOOL ok = [_engine setGMode:[args[@"on"] intValue]];
        reply[@"ok"] = @(ok);
        if (!ok) reply[@"error"] = _engine.lastError ?: @"G 模式设置失败";
    } else if ([cmd isEqualToString:@"raw"]) {
        int r = [_engine rawCom:[args[@"com"] intValue] sub:[args[@"sub"] intValue]
                             a1:[args[@"a1"] intValue] a2:[args[@"a2"] intValue]];
        data = @{@"value": @(r), @"hex": [NSString stringWithFormat:@"0x%02X", (unsigned)r & 0xff]};
    } else if ([cmd isEqualToString:@"engine"]) {
        NSString *op = args[@"op"] ?: @"";
        if ([op isEqualToString:@"start"]) {
            BOOL ok = [_engine start];
            reply[@"ok"] = @(ok);
            if (!ok) reply[@"error"] = _engine.lastError ?: @"启动失败";
        } else if ([op isEqualToString:@"stop"]) {
            [_engine stop];
        } else if ([op isEqualToString:@"apply"]) {
            /* 「立即应用」= 让当前曲线真正生效并持续运行，而不只是补发一拍。
               引擎未运行时先 start（start 内部已 tick 一次），再强制刷新一次。 */
            if (!_engine.running) {
                BOOL ok = [_engine start];
                reply[@"ok"] = @(ok);
                if (!ok) reply[@"error"] = _engine.lastError ?: @"启动失败";
            }
            if (_engine.running) [_engine applyOnce];
        }
        if (_onEngineChanged) _onEngineChanged(_engine.running);
    } else if ([cmd isEqualToString:@"setEngineParams"]) {
        if (args[@"interval"]) _engine.interval = [args[@"interval"] doubleValue];
        if (args[@"maxStep"])  _engine.maxStep  = [args[@"maxStep"] doubleValue];
        if (args[@"syncFans"] != nil) _engine.syncFans = [args[@"syncFans"] boolValue];
        data = @{@"interval": @(_engine.interval), @"maxStep": @(_engine.maxStep), @"syncFans": @(_engine.syncFans)};
    } else if ([cmd isEqualToString:@"setActivePreset"]) {
        AFPreset *p = [AFPreset fromDict:args[@"preset"]];
        if (p) {
            _engine.activePreset = p;
            NSUInteger idx = [self.presets indexOfObjectPassingTest:^BOOL(AFPreset *x, NSUInteger i, BOOL *s) {
                return [x.name isEqualToString:p.name];
            }];
            if (idx != NSNotFound) self.presets[idx] = p;
            [self persistPresets];
        }
    } else if ([cmd isEqualToString:@"savePreset"]) {
        AFPreset *p = [AFPreset fromDict:args[@"preset"]];
        if (p) {
            NSUInteger idx = [self.presets indexOfObjectPassingTest:^BOOL(AFPreset *x, NSUInteger i, BOOL *s) {
                return [x.name isEqualToString:p.name];
            }];
            if (idx != NSNotFound) self.presets[idx] = p; else [self.presets addObject:p];
            _activeName = p.name;
            _engine.activePreset = p;
            [self persistPresets];
            data = [p toDict];
        }
    } else if ([cmd isEqualToString:@"deletePreset"]) {
        NSString *name = args[@"name"];
        NSUInteger idx = [self.presets indexOfObjectPassingTest:^BOOL(AFPreset *x, NSUInteger i, BOOL *s) {
            return [x.name isEqualToString:name];
        }];
        if (idx != NSNotFound) [self.presets removeObjectAtIndex:idx];
        if (self.presets.count == 0) self.presets = [[self builtinPresets] mutableCopy];
        if (![self presetNamed:_activeName]) {
            _activeName = ((AFPreset *)self.presets[0]).name;
            _engine.activePreset = [self presetNamed:_activeName];
        }
        [self persistPresets];
    } else if ([cmd isEqualToString:@"activatePreset"]) {
        AFPreset *p = [self presetNamed:args[@"name"]];
        if (!p) {
            reply[@"ok"] = @NO;
            reply[@"error"] = @"未找到该预设";
        } else {
            [self activatePresetNamed:args[@"name"]];
            /* 让「载入后立即生效」名副其实：曲线预设自动接管引擎，
               固定 boost 预设直接下发。原来只在引擎已运行时 applyOnce，
               停用状态下载入预设只换了名字、风扇毫无变化。 */
            if (p.useCurve) {
                if (!_engine.running) {
                    BOOL ok = [_engine start];
                    reply[@"ok"] = @(ok);
                    if (!ok) reply[@"error"] = _engine.lastError ?: @"启动失败";
                } else {
                    [_engine applyOnce];
                }
            } else {
                if (_engine.running) [_engine stop];
                BOOL ok = YES;
                if (p.powerRaw >= 0) {
                    ok = [_engine setPowerRaw:(int)p.powerRaw];
                }
                if (ok && p.fixedBoost > 0) {
                    ok = [_engine setFixedBoost:(int)p.fixedBoost];
                } else if (ok && p.fixedBoost == 0) {
                    [_engine setFixedBoost:0];
                }
                reply[@"ok"] = @(ok);
                if (!ok) reply[@"error"] = _engine.lastError ?: @"下发失败";
            }
            if (_onEngineChanged) _onEngineChanged(_engine.running);
        }
    } else if ([cmd isEqualToString:@"resetPresets"]) {
        [self resetToBuiltins];
    } else if ([cmd isEqualToString:@"restoreBios"]) {
        [_engine restoreBios];
        if (_onEngineChanged) _onEngineChanged(NO);
    } else if ([cmd isEqualToString:@"resetEC"]) {
        [_engine resetECAndRestoreBios];
        if (_onEngineChanged) _onEngineChanged(NO);
    } else if ([cmd isEqualToString:@"revealConfig"]) {
        NSString *dir = [_engine configDir];
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:dir]];
    } else if ([cmd isEqualToString:@"afxSetKeyboard"]) {
        [[AFXController shared] setKeyboardBrightness:[args[@"value"] integerValue]
                                            immediate:[args[@"immediate"] boolValue]];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxSetChassis"]) {
        [[AFXController shared] setChassisBrightness:[args[@"value"] integerValue]
                                           immediate:[args[@"immediate"] boolValue]];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxApplyProfile"]) {
        [[AFXController shared] applyProfile:args[@"profile"] ?: @""];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxSaveProfile"]) {
        [[AFXController shared] saveCurrentAsProfile:args[@"profile"] ?: @""];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxSetOffWithDisplay"]) {
        [[AFXController shared] setOffWithDisplay:[args[@"on"] boolValue]];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxSetOffWhileLocked"]) {
        [[AFXController shared] setOffWhileLocked:[args[@"on"] boolValue]];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxSetBatteryProfile"]) {
        [[AFXController shared] setBatteryProfileEnabled:[args[@"on"] boolValue]];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxSaveBatteryProfile"]) {
        [[AFXController shared] saveCurrentAsBatteryProfile];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxSetTouchGuard"]) {
        [[AFXController shared] setTouchGuardEnabled:[args[@"on"] boolValue] promptPermissions:YES];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxSetTouchGuardInterval"]) {
        [[AFXController shared] setTouchGuardInterval:[args[@"interval"] doubleValue]];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxReconnect"]) {
        [[AFXController shared] reconnectInteractive:[args[@"interactive"] boolValue]];
        data = [[AFXController shared] snapshot];
    } else if ([cmd isEqualToString:@"afxOpenPrivacy"]) {
        NSString *pane = args[@"pane"] ?: @"";
        if ([pane isEqualToString:@"accessibility"]) [[AFXController shared] openAccessibilitySettings];
        else [[AFXController shared] openInputMonitoringSettings];
    }

    if (data) reply[@"data"] = data;
    [self sendToJS:@"__afReply" args:@[ident, reply]];
}

#pragma mark - 状态

- (NSDictionary *)stateSnapshot
{
    AFInfo inf = _engine.info;
    AFFan fans[AF_MAX_FANS] = {0};
    int temps[AF_MAX_SENSORS] = {0};
    int nf = [_engine readFans:fans max:AF_MAX_FANS];
    int nt = [_engine readTemps:temps max:AF_MAX_SENSORS];

    NSMutableArray *fanArr = [NSMutableArray array];
    for (int i = 0; i < nf; i++)
        [fanArr addObject:@{@"index": @(i), @"rpm": @(fans[i].rpm),
                            @"maxRpm": @(fans[i].maxRpm), @"boost": @(fans[i].boost),
                            @"percent": @(fans[i].percent)}];

    NSMutableArray *tempArr = [NSMutableArray array];
    for (int i = 0; i < nt; i++) [tempArr addObject:@(temps[i])];

    /* 散热模式表在本次启动内恒定不变，首次读到后缓存，避免每次遥测重复触发 6 次 WMAX */
    NSArray *powerArr = _cachedPowers;
    if (!powerArr || powerArr.count == 0) {
        int powers[AF_MAX_POWERS] = {0};
        int np = [_engine readPowers:powers max:AF_MAX_POWERS];
        NSMutableArray *pa = [NSMutableArray array];
        for (int i = 0; i < np; i++) [pa addObject:@(powers[i])];
        if (pa.count > 0) _cachedPowers = [pa copy];
        powerArr = pa;
    }

    NSMutableArray *presetArr = [NSMutableArray array];
    for (AFPreset *p in self.presets) [presetArr addObject:[p toDict]];

    /* 系统资源采样（内部有最小间隔保护，多次调用不会污染历史） */
    SysMonitor *sysmon = [SysMonitor shared];
    [sysmon sample];
    NSDictionary *systemMetrics = [sysmon snapshot];

    return @{
        @"connected": @(_engine.connected),
        @"running": @(_engine.running),
        @"info": @{@"fans": @(inf.fans), @"sensors": @(inf.sensors),
                   @"powers": @(inf.powers), @"hasGmode": @(inf.hasGmode)},
        @"fans": fanArr,
        @"temps": tempArr,
        @"powers": powerArr,
        @"currentPower": @([_engine currentPowerRaw]),
        @"currentGMode": @([_engine currentGMode]),
        @"presets": presetArr,
        @"activeName": self.activeName ?: @"",
        @"configDir": [_engine configDir],
        @"interval": @(_engine.interval),
        @"maxStep": @(_engine.maxStep),
        @"syncFans": @(_engine.syncFans),
        @"language": [AFBridge currentLanguage],
        @"appVersion": [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?",
        @"requiredDriverVersion": AFRequiredDriverVersion,
        @"settings": [AFBridge appSettings],
        @"systemMetrics": systemMetrics,
        @"alienfx": [[AFXController shared] snapshot],
        @"error": _engine.lastError ?: @""
    };
}

- (void)pushTelemetry
{
    if (!self.webView) return;
    NSDictionary *snap = [self stateSnapshot];
    /* 单对象参数：JS 侧 __afPush(state) 期望字典本身，而非包一层数组 */
    NSString *script = [NSString stringWithFormat:@"if(typeof __afPush==='function')__afPush(%@);",
                        [self jsonLiteral:snap]];
    [_webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
        if (error) NSLog(@"[AFBridge] __afPush 失败: %@", error.localizedDescription);
    }];
}

- (void)pushStatus:(NSString *)text warn:(BOOL)warn
{
    [self sendToJS:@"__afStatus" args:@[text ?: @"", @(warn)]];
}

#pragma mark - JS 调用工具

- (void)sendToJS:(NSString *)fn args:(NSArray *)args
{
    if (!self.webView || !fn) return;
    /* 逐个参数序列化，保持 JS 侧函数签名（如 __afReply(id, reply)） */
    NSMutableArray *lits = [NSMutableArray array];
    for (id arg in args) [lits addObject:[self jsonLiteral:arg]];
    NSString *argList = [lits componentsJoinedByString:@","];
    NSString *script = [NSString stringWithFormat:
                        @"if(typeof %@==='function')%@(%@);", fn, fn, argList];
    void (^run)(void) = ^{
        [self.webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
            if (error) NSLog(@"[AFBridge] JS 调用失败 %@: %@", fn, error.localizedDescription);
        }];
    };
    if ([NSThread isMainThread]) run();
    else dispatch_async(dispatch_get_main_queue(), run);
}

- (NSString *)jsonLiteral:(id)obj
{
    /* 允许顶层片段（裸数字/字符串），否则 NSNumber 会抛异常 */
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj
                                                   options:NSJSONWritingFragmentsAllowed
                                                     error:nil];
    if (!data) return @"null";
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    s = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\u2028" withString:@"\\u2028"];
    s = [s stringByReplacingOccurrencesOfString:@"\u2029" withString:@"\\u2029"];
    return [NSString stringWithFormat:@"JSON.parse('%@')", s];
}

@end
