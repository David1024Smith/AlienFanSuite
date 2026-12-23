#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AFXController : NSObject

@property (nonatomic, copy, nullable) void (^onStateChanged)(void);

+ (instancetype)shared;

- (void)start;
- (void)shutdown;

- (NSDictionary *)snapshot;

- (void)setKeyboardBrightness:(NSInteger)value immediate:(BOOL)immediate;
- (void)setChassisBrightness:(NSInteger)value immediate:(BOOL)immediate;
- (void)adjustKeyboardBrightnessByDelta:(NSInteger)delta;

- (void)applyProfile:(NSString *)profile;
- (void)saveCurrentAsProfile:(NSString *)profile;

- (void)setOffWithDisplay:(BOOL)on;
- (void)setOffWhileLocked:(BOOL)on;
- (void)setBatteryProfileEnabled:(BOOL)on;
- (void)saveCurrentAsBatteryProfile;

- (void)setTouchGuardEnabled:(BOOL)on promptPermissions:(BOOL)prompt;
- (void)setTouchGuardInterval:(double)seconds;

- (void)reconnectInteractive:(BOOL)interactive;
- (void)openInputMonitoringSettings;
- (void)openAccessibilitySettings;

@end

NS_ASSUME_NONNULL_END
