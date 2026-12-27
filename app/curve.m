#import "curve.h"
#include <math.h>
#include <stdlib.h>
#include <unistd.h>

NSString * const AFCurveDidTickNotification = @"AFCurveDidTick";

/* 曲线启停状态记忆：写入 NSUserDefaults，重启后据此恢复引擎，避免
   “按钮显示启用曲线，实际风扇却是别的策略在驱动”的状态漂移。 */
static NSString * const AFCurveEnabledKey = @"AlienFanCurveEnabled";
static NSString * const AFSyncFansKey     = @"AlienFanSyncFans";

/* ---------------- 曲线点 ---------------- */

@implementation AFCurvePoint
- (instancetype)initWithTemp:(CGFloat)t boost:(CGFloat)b
{
    self = [super init];
    if (self) { _temp = t; _boost = b; }
    return self;
}
- (id)copyWithZone:(NSZone *)zone
{
    return [[AFCurvePoint alloc] initWithTemp:_temp boost:_boost];
}
@end

/* ---------------- 预设 ---------------- */

@implementation AFPreset

+ (AFPreset *)presetWithName:(NSString *)name
{
    AFPreset *p = [AFPreset new];
    p.name = name;
    p.powerRaw = -1;
    p.gmode = -1;
    p.useCurve = YES;
    p.fixedBoost = 60;
    return p;
}

+ (AFPreset *)defaultQuiet
{
    /* 静音预设：直接切回硬件 BIOS 安静档（0xA3）且 boost=0，避免手动低 boost 引发停转或噪声 */
    AFPreset *p = [AFPreset presetWithName:@"静音"];
    p.powerRaw = 0xA3;
    p.useCurve = NO;
    p.fixedBoost = 0;
    p.points = [@[
        [[AFCurvePoint alloc] initWithTemp:30 boost:0],
        [[AFCurvePoint alloc] initWithTemp:37 boost:0],
        [[AFCurvePoint alloc] initWithTemp:44 boost:0],
        [[AFCurvePoint alloc] initWithTemp:51 boost:0],
        [[AFCurvePoint alloc] initWithTemp:58 boost:5],
        [[AFCurvePoint alloc] initWithTemp:64 boost:15],
        [[AFCurvePoint alloc] initWithTemp:70 boost:30],
        [[AFCurvePoint alloc] initWithTemp:76 boost:48],
        [[AFCurvePoint alloc] initWithTemp:82 boost:68],
        [[AFCurvePoint alloc] initWithTemp:88 boost:85],
        [[AFCurvePoint alloc] initWithTemp:94 boost:95],
        [[AFCurvePoint alloc] initWithTemp:100 boost:100]
    ] mutableCopy];
    return p;
}

+ (AFPreset *)defaultBalanced
{
    /* 均衡预设：自动切到 0x00（手动解锁）使 boost 在 Area-51m R2 等 AMW1 机型真正生效 */
    AFPreset *p = [AFPreset presetWithName:@"均衡"];
    p.powerRaw = 0x00;
    p.useCurve = YES;
    p.points = [@[
        [[AFCurvePoint alloc] initWithTemp:30 boost:0],
        [[AFCurvePoint alloc] initWithTemp:37 boost:0],
        [[AFCurvePoint alloc] initWithTemp:44 boost:10],
        [[AFCurvePoint alloc] initWithTemp:51 boost:20],
        [[AFCurvePoint alloc] initWithTemp:58 boost:32],
        [[AFCurvePoint alloc] initWithTemp:64 boost:45],
        [[AFCurvePoint alloc] initWithTemp:70 boost:58],
        [[AFCurvePoint alloc] initWithTemp:76 boost:70],
        [[AFCurvePoint alloc] initWithTemp:82 boost:82],
        [[AFCurvePoint alloc] initWithTemp:88 boost:92],
        [[AFCurvePoint alloc] initWithTemp:94 boost:100],
        [[AFCurvePoint alloc] initWithTemp:100 boost:100]
    ] mutableCopy];
    return p;
}

+ (AFPreset *)defaultPerformance
{
    /* 性能预设：0x00 解锁 + 积极降温曲线，适配 3600/3400 RPM 及高功耗独显 */
    AFPreset *p = [AFPreset presetWithName:@"性能"];
    p.powerRaw = 0x00;
    p.useCurve = YES;
    p.points = [@[
        [[AFCurvePoint alloc] initWithTemp:30 boost:30],
        [[AFCurvePoint alloc] initWithTemp:37 boost:35],
        [[AFCurvePoint alloc] initWithTemp:44 boost:42],
        [[AFCurvePoint alloc] initWithTemp:51 boost:52],
        [[AFCurvePoint alloc] initWithTemp:58 boost:64],
        [[AFCurvePoint alloc] initWithTemp:64 boost:74],
        [[AFCurvePoint alloc] initWithTemp:70 boost:84],
        [[AFCurvePoint alloc] initWithTemp:76 boost:92],
        [[AFCurvePoint alloc] initWithTemp:82 boost:100],
        [[AFCurvePoint alloc] initWithTemp:88 boost:100],
        [[AFCurvePoint alloc] initWithTemp:94 boost:100],
        [[AFCurvePoint alloc] initWithTemp:100 boost:100]
    ] mutableCopy];
    return p;
}

- (CGFloat)boostForTemp:(CGFloat)temp
{
    if (_points.count == 0) return 0;
    NSArray *sorted = [_points sortedArrayUsingComparator:^NSComparisonResult(AFCurvePoint *a, AFCurvePoint *b) {
        return a.temp < b.temp ? NSOrderedAscending : (a.temp > b.temp ? NSOrderedDescending : NSOrderedSame);
    }];

    AFCurvePoint *first = sorted[0];
    if (temp <= first.temp) return first.boost;

    AFCurvePoint *last = sorted.lastObject;
    if (temp >= last.temp) return last.boost;

    for (NSInteger i = 1; i < (NSInteger)sorted.count; i++) {
        AFCurvePoint *a = sorted[i-1], *b = sorted[i];
        if (temp >= a.temp && temp <= b.temp) {
            CGFloat span = b.temp - a.temp;
            if (span <= 0) return b.boost;
            CGFloat t = (temp - a.temp) / span;
            return a.boost + (b.boost - a.boost) * t;
        }
    }
    return last.boost;
}

- (NSDictionary *)toDict
{
    NSMutableArray *pts = [NSMutableArray array];
    for (AFCurvePoint *p in _points)
        [pts addObject:@[@(p.temp), @(p.boost)]];
    return @{
        @"name": _name ?: @"未命名",
        @"useCurve": @(_useCurve),
        @"fixedBoost": @(_fixedBoost),
        @"powerRaw": @(_powerRaw),
        @"gmode": @(_gmode),
        @"points": pts
    };
}

+ (AFPreset *)fromDict:(NSDictionary *)d
{
    if (![d isKindOfClass:[NSDictionary class]]) return nil;
    AFPreset *p = [AFPreset presetWithName:d[@"name"] ?: @"未命名"];
    p.useCurve = [d[@"useCurve"] boolValue];
    p.fixedBoost = [d[@"fixedBoost"] integerValue];
    p.powerRaw = d[@"powerRaw"] ? [d[@"powerRaw"] integerValue] : -1;
    p.gmode = d[@"gmode"] ? [d[@"gmode"] integerValue] : -1;

    NSMutableArray *pts = [NSMutableArray array];
    for (NSArray *pair in (NSArray *)d[@"points"] ?: @[]) {
        if (![pair isKindOfClass:[NSArray class]] || pair.count < 2) continue;
        double tv = fmax(30.0, fmin(100.0, [pair[0] doubleValue]));
        double bv = fmax(0.0, fmin(100.0, [pair[1] doubleValue]));
        [pts addObject:[[AFCurvePoint alloc] initWithTemp:tv boost:bv]];
    }
    p.points = pts;
    return p;
}

- (id)copyWithZone:(NSZone *)zone
{
    AFPreset *p = [AFPreset presetWithName:_name];
    p.points = [[NSMutableArray alloc] initWithArray:_points copyItems:YES];
    p.powerRaw = _powerRaw;
    p.gmode = _gmode;
    p.useCurve = _useCurve;
    p.fixedBoost = _fixedBoost;
    return p;
}
@end

/* ---------------- 引擎 ---------------- */

@interface AFCurveEngine ()
{
    NSInteger _appliedBoostPerFan[AF_MAX_FANS];
    double    _lastWriteTempPerFan[AF_MAX_FANS];
    NSTimeInterval _lastWriteTimePerFan[AF_MAX_FANS];
    double    _tempSmooth[AF_MAX_SENSORS];
    BOOL      _tempSmoothValid[AF_MAX_SENSORS];
    NSInteger _stuckFanTicks;
    NSInteger _ecRecoveryStrikes;
    NSTimeInterval _lastEcRecoveryTime;
    NSUInteger _tickSeq;
}
@property (nonatomic) AFClient *client;
@property (nonatomic) NSTimer *timer;
@property (nonatomic) NSInteger lastPowerRaw;
@property (nonatomic) NSInteger lastGMode;
@end

@implementation AFCurveEngine

+ (BOOL)curveEnabledRemembered
{
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    /* 未写过时默认启用：符合“开机希望风扇转快些”的产品意图 */
    if ([ud objectForKey:AFCurveEnabledKey] == nil) return YES;
    return [ud boolForKey:AFCurveEnabledKey];
}

+ (void)setCurveEnabledRemembered:(BOOL)on
{
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:AFCurveEnabledKey];
}

+ (instancetype)shared
{
    static AFCurveEngine *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [AFCurveEngine new];
        s->_interval = 3.0;  /* 默认 3.0s 采样：铜管有热容，兼顾响应与极低 EC 负载 */
        s->_maxStep = 10;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        s->_syncFans = ([ud objectForKey:AFSyncFansKey] == nil) ? YES : [ud boolForKey:AFSyncFansKey];
        for (int i = 0; i < AF_MAX_FANS; i++) {
            s->_appliedBoostPerFan[i] = -1;
            s->_lastWriteTempPerFan[i] = -1000.0;
            s->_lastWriteTimePerFan[i] = 0;
        }
        for (int i = 0; i < AF_MAX_SENSORS; i++) { s->_tempSmooth[i] = 0; s->_tempSmoothValid[i] = NO; }
        s->_lastPowerRaw = -999;
        s->_lastGMode = -999;
    });
    return s;
}

- (NSString *)configDir
{
    NSString *d = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/AlienFan"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:d])
        [fm createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}

- (NSString *)configPath
{
    return [[self configDir] stringByAppendingPathComponent:@"presets.json"];
}

- (BOOL)connect
{
    if (_client) return YES;
    _client = af_open();
    if (!_client) {
        self.lastError = [NSString stringWithUTF8String:af_last_error()];
        return NO;
    }
    return YES;
}

- (BOOL)connected { return _client != NULL; }

- (void)disconnect
{
    [self stop];
    if (_client) { af_close(_client); _client = NULL; }
}

- (AFInfo)info
{
    AFInfo i = {0};
    if (_client) af_info(_client, &i);
    return i;
}

- (int)readFans:(AFFan *)out max:(int)max
{
    return _client ? af_fans(_client, out, max) : 0;
}

- (int)readTemps:(int *)out max:(int)max
{
    return _client ? af_temps(_client, out, max) : 0;
}

- (int)readPowers:(int *)out max:(int)max
{
    return _client ? af_powers(_client, out, max) : 0;
}

- (int)currentPowerRaw
{
    int raw = -1, idx = -1;
    if (_client) af_get_power(_client, &raw, &idx);
    return raw;
}

- (int)currentGMode
{
    int on = 0;
    if (_client && af_get_gmode(_client, &on) == 0) return on;
    return 0;
}

- (BOOL)start
{
    if (_running) return YES;
    if (![self connect]) return NO;
    _running = YES;
    [AFCurveEngine setCurveEnabledRemembered:YES];
    [self tick];
    _timer = [NSTimer scheduledTimerWithTimeInterval:_interval
                                              target:self
                                            selector:@selector(tick)
                                            userInfo:nil
                                             repeats:YES];
    return YES;
}

- (void)stop
{
    [_timer invalidate];
    _timer = nil;
    _running = NO;
    [AFCurveEngine setCurveEnabledRemembered:NO];
}

/* 运行中调整采样间隔必须立即重建 timer，否则界面显示改了、实际仍按旧频率采样 */
- (void)setInterval:(NSTimeInterval)interval
{
    if (interval <= 0) interval = 0.5;
    if (_interval == interval) return;
    BOOL wasRunning = _running;
    if (wasRunning) {
        [_timer invalidate];
        _timer = nil;
    }
    _interval = interval;
    if (wasRunning) {
        _timer = [NSTimer scheduledTimerWithTimeInterval:_interval
                                                  target:self
                                                selector:@selector(tick)
                                                userInfo:nil
                                                 repeats:YES];
    }
}

- (void)setSyncFans:(BOOL)syncFans
{
    if (_syncFans == syncFans) return;
    _syncFans = syncFans;
    [[NSUserDefaults standardUserDefaults] setBool:syncFans forKey:AFSyncFansKey];
    if (_running) {
        [self applyOnce];
    }
}

- (void)ensureManualModeIfNeeded
{
    if (!_client) return;
    int cur = [self currentPowerRaw];
    if (cur != 0x00) {
        af_set_power_raw(_client, 0x00);
        _lastPowerRaw = 0x00;
        usleep(250000); /* Area-51m R2 等 AMW1 机型切换热表需短暂稳定 */
    }
}

- (BOOL)hasStuckFanReading
{
    if (!_client) return NO;
    AFFan fans[AF_MAX_FANS] = {0};
    int nf = af_fans(_client, fans, AF_MAX_FANS);
    for (int i = 0; i < nf; i++) {
        if (fans[i].maxRpm > 0 && fans[i].rpm >= (int)(fans[i].maxRpm * 1.45)) {
            return YES;
        }
    }
    return NO;
}

- (void)resetECFanLatchToMode:(int)targetMode
{
    if (!_client) return;
    /* Area-51m R2 实测：当 GPU 风扇(0x33) EC 锁死在 6000 RPM 时，直接切 0xA0/0x00 无法解除，
     * 先短暂切入 0xA3(安静) 触发 EC 重载温控表，再切回目标模式即可立刻恢复双风扇正常读数与调速。 */
    af_set_power_raw(_client, 0xA3);
    usleep(450000);
    af_set_power_raw(_client, targetMode);
    _lastPowerRaw = targetMode;
    usleep(250000);
}

- (void)restoreBios
{
    [self stop];
    if (![self connect]) return;
    if ([self hasStuckFanReading]) {
        [self resetECFanLatchToMode:0xA0];
    } else {
        af_set_power_raw(_client, 0xA0);
        _lastPowerRaw = 0xA0;
    }
    AFInfo inf; af_info(_client, &inf);
    af_set_all_boost(_client, 0, inf.fans);
    for (int i = 0; i < AF_MAX_FANS; i++) _appliedBoostPerFan[i] = -1;
    _stuckFanTicks = 0;
}

- (void)resetECAndRestoreBios
{
    [self stop];
    if (![self connect]) return;
    /* 无条件执行 0xA3 → 0xA0 复位 EC 风扇锁存并清零 boost，彻底替代“重启进 Windows 救风扇” */
    [self resetECFanLatchToMode:0xA0];
    AFInfo inf; af_info(_client, &inf);
    af_set_all_boost(_client, 0, inf.fans);
    for (int i = 0; i < AF_MAX_FANS; i++) _appliedBoostPerFan[i] = -1;
    _stuckFanTicks = 0;
    _ecRecoveryStrikes = 0;
}

- (void)handoffToBiosKeepMemory
{
    [_timer invalidate];
    _timer = nil;
    _running = NO;
    if (!_client) return;
    af_set_power_raw(_client, 0xA0);
    _lastPowerRaw = 0xA0;
    AFInfo inf; af_info(_client, &inf);
    af_set_all_boost(_client, 0, inf.fans);
    for (int i = 0; i < AF_MAX_FANS; i++) _appliedBoostPerFan[i] = -1;
}

- (void)tick
{
    if (!_client || !_activePreset) return;

    AFInfo inf;
    if (af_info(_client, &inf) != 0 || !inf.ready || inf.fans <= 0) return;
    _tickSeq++;

    /* 1. 读取各传感器温度并做指数平滑（EMA α=0.45），消除短时温度毛刺造成的风扇拉锯 */
    int temps[AF_MAX_SENSORS] = {0};
    int n = af_temps(_client, temps, AF_MAX_SENSORS);
    if (n <= 0) return;

    double hottest = -1000.0;
    for (int s = 0; s < n; s++) {
        if (!_tempSmoothValid[s]) {
            _tempSmooth[s] = temps[s];
            _tempSmoothValid[s] = YES;
        } else {
            _tempSmooth[s] = _tempSmooth[s] * 0.55 + temps[s] * 0.45;
        }
        if (_tempSmooth[s] > hottest) hottest = _tempSmooth[s];
    }

    /* 2. 计算各风扇目标 boost：
     *    - 双扇同步模式（默认，护硬件）：统一按 max(CPU, GPU) 最高平滑温度算同一档 boost，
     *      吃满双侧鳍片+桥接热管、压低峰值转速、均衡左右轴承寿命并大幅减少 EC 写入触发次数；
     *    - 双扇独立模式：Fan0 按 CPU、Fan1 按 GPU 各自独立计算。 */
    int fanCount = inf.fans < AF_MAX_FANS ? inf.fans : AF_MAX_FANS;
    NSInteger targetBoost[AF_MAX_FANS] = {0};
    double refTemps[AF_MAX_FANS] = {0};
    for (int f = 0; f < fanCount; f++) {
        double refTemp = (_syncFans || n < fanCount) ? hottest : _tempSmooth[f];
        refTemps[f] = refTemp;
        CGFloat target = 0;
        if (_activePreset.useCurve) {
            if (refTemp < -500.0) continue;
            target = [_activePreset boostForTemp:refTemp];
        } else {
            target = _activePreset.fixedBoost;
        }
        NSInteger t = (NSInteger)lround(target);
        /* 5% 步进量化：Area-51m R2 转速按 100 RPM 跳变，1% 微调毫无意义却会频繁写 EC 与抖动电机 */
        t = ((t + 2) / 5) * 5;
        NSInteger step = MAX(5, ((NSInteger)lround(_maxStep) / 5) * 5);
        if (_appliedBoostPerFan[f] >= 0 && labs(t - _appliedBoostPerFan[f]) > step) {
            t = _appliedBoostPerFan[f] + (t > _appliedBoostPerFan[f] ? step : -step);
        }
        targetBoost[f] = MAX(0, MIN(100, t));
    }

    /* 3. EC 异常自愈（每 2 拍检查一次风扇真实 RPM，减轻 EC 负载）：
     *    同时捕获两种 Area-51m R2 EC 异常：
     *      a) 锁死超速（如 6000 RPM >= 1.45 * MaxRPM）
     *      b) 高温停转（rpm == 0 但对应传感器 >= 65°C 且目标 boost >= 15%）
     *    连续异常 3 次先用 0xA3 复位 EC 锁存；若仍高温停转则自动退回 BIOS 平衡档(0xA0)保底。 */
    BOOL periodicSync = ((_tickSeq % 20) == 0); /* 约每 60 秒低频校验一次 EC 真实 boost 与模式 */
    AFFan fans[AF_MAX_FANS] = {0};
    int nf = 0;
    if ((_tickSeq % 2) == 0 || _stuckFanTicks > 0 || periodicSync) {
        nf = af_fans(_client, fans, AF_MAX_FANS);
        BOOL abnormal = NO;
        BOOL hotStall = NO;
        for (int i = 0; i < nf && i < fanCount; i++) {
            if (fans[i].maxRpm > 0 && fans[i].rpm >= (int)(fans[i].maxRpm * 1.45)) {
                abnormal = YES;
            }
            if (fans[i].rpm == 0 && refTemps[i] >= 65.0 && targetBoost[i] >= 15) {
                abnormal = YES;
                hotStall = YES;
            }
        }
        if (abnormal) {
            _stuckFanTicks++;
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            if (_stuckFanTicks >= 3 && (now - _lastEcRecoveryTime) >= 45.0) {
                _lastEcRecoveryTime = now;
                _stuckFanTicks = 0;
                _ecRecoveryStrikes++;
                int desired = (_activePreset.powerRaw >= 0) ? (int)_activePreset.powerRaw : 0x00;
                if (hotStall && _ecRecoveryStrikes >= 2 && hottest >= 72.0) {
                    /* 连续复位仍停转且温度高：切回 BIOS 平衡档 0xA0 兜底防过热 */
                    [self resetECFanLatchToMode:0xA0];
                    af_set_all_boost(_client, 0, fanCount);
                    for (int i = 0; i < AF_MAX_FANS; i++) _appliedBoostPerFan[i] = -1;
                    return;
                } else {
                    [self resetECFanLatchToMode:desired];
                    for (int i = 0; i < AF_MAX_FANS; i++) _appliedBoostPerFan[i] = -1;
                }
            }
        } else {
            _stuckFanTicks = 0;
            _ecRecoveryStrikes = 0;
        }
    }

    /* 4. 散热模式：仅在首次或周期校验发现偏离时下发，避免每 2 秒反复读/切热表 */
    NSInteger desiredPower = _activePreset.powerRaw;
    if (_activePreset.useCurve && desiredPower < 0) {
        desiredPower = 0x00;
    }
    if (desiredPower >= 0 && (_lastPowerRaw != desiredPower || periodicSync)) {
        int curPower = [self currentPowerRaw];
        if (curPower != desiredPower) {
            af_set_power_raw(_client, (int)desiredPower);
            _lastPowerRaw = desiredPower;
            usleep(300000);
            for (int i = 0; i < AF_MAX_FANS; i++) _appliedBoostPerFan[i] = -1;
        } else {
            _lastPowerRaw = desiredPower;
        }
    }
    if (inf.hasGmode && _activePreset.gmode >= 0 && _activePreset.gmode != _lastGMode) {
        af_set_gmode(_client, (int)_activePreset.gmode);
        _lastGMode = _activePreset.gmode;
    }

    /* 5. 按需下发 boost（5% 死区 + 3°C 降温迟滞 + 5 秒冷却）：
     *    - 升温提速（t > prev）且变化 >= 5%：立即响应散热；
     *    - 降温降速（t < prev）：需同时满足变化 >= 5%、温度比上次写入回落 >= 3°C、且距上次写入 >= 5s；
     *    - 周期校验（每 ~60s）若发现 EC 实际 boost 偏离 >= 5% 才补发。
     *    日常办公时几分钟才写 1 次 EC，彻底避免电机反复加减速磨损。 */
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL wroteAny = NO;
    for (int f = 0; f < fanCount; f++) {
        NSInteger t = targetBoost[f];
        NSInteger prev = _appliedBoostPerFan[f];
        BOOL ecDrift = (periodicSync && f < nf && labs(fans[f].boost - (prev >= 0 ? prev : t)) >= 5);
        BOOL shouldWrite = NO;
        if (prev < 0 || ecDrift) {
            shouldWrite = YES;
        } else if (t > prev && (t - prev) >= 5) {
            shouldWrite = YES; /* 升温提速：及时响应 */
        } else if (t < prev && (prev - t) >= 5) {
            BOOL cooledEnough = (_lastWriteTempPerFan[f] < -500.0) || ((_lastWriteTempPerFan[f] - refTemps[f]) >= 3.0);
            BOOL coolDownOk   = (now - _lastWriteTimePerFan[f]) >= 5.0;
            if (cooledEnough && coolDownOk) shouldWrite = YES;
        }
        if (shouldWrite) {
            if (wroteAny) usleep(30000);
            if (af_set_boost(_client, f, (int)t) == 0) {
                _appliedBoostPerFan[f] = t;
                _lastWriteTempPerFan[f] = refTemps[f];
                _lastWriteTimePerFan[f] = now;
            }
            wroteAny = YES;
        }
    }

    [[NSNotificationCenter defaultCenter] postNotificationName:AFCurveDidTickNotification object:self];
}

- (void)applyOnce
{
    for (int i = 0; i < AF_MAX_FANS; i++) {
        _appliedBoostPerFan[i] = -1;
        _lastWriteTempPerFan[i] = -1000.0;
        _lastWriteTimePerFan[i] = 0;
    }
    for (int i = 0; i < AF_MAX_SENSORS; i++) _tempSmoothValid[i] = NO;
    _lastPowerRaw = -999;
    _lastGMode = -999;
    [self tick];
}

- (BOOL)setFixedBoost:(int)pct
{
    if (![self connect]) return NO;
    AFInfo inf; af_info(_client, &inf);
    if (pct > 0) {
        [self ensureManualModeIfNeeded];
    }
    int rc = af_set_all_boost(_client, pct, inf.fans);
    if (pct == 0 && [self currentPowerRaw] == 0x00) {
        /* 归零时若处于手动解锁模式，交还 BIOS 默认平衡档（0xA0），防止低载停转 */
        af_set_power_raw(_client, 0xA0);
        _lastPowerRaw = 0xA0;
    }
    self.lastError = rc == 0 ? nil : @"下发 boost 失败";
    return rc == 0;
}

- (BOOL)setFanBoost:(int)index percent:(int)pct
{
    if (![self connect]) return NO;
    if (pct > 0) {
        [self ensureManualModeIfNeeded];
    }
    int rc = af_set_boost(_client, index, pct);
    self.lastError = rc == 0 ? nil : @"单风扇下发失败";
    return rc == 0;
}

- (BOOL)setPowerRaw:(int)raw
{
    if (![self connect]) return NO;
    int rc = af_set_power_raw(_client, raw);
    if (rc == 0) _lastPowerRaw = raw;
    self.lastError = rc == 0 ? nil : @"设置模式失败（检查原始码是否合法）";
    return rc == 0;
}

- (BOOL)setGMode:(int)on
{
    if (![self connect]) return NO;
    if (!self.info.hasGmode) {
        self.lastError = @"当前机型不支持 G 模式";
        return NO;
    }
    int rc = af_set_gmode(_client, on);
    if (rc != 0) {
        /* 兜底：某些 BIOS 只能靠设 0xAB 进 G 模式 */
        rc = af_set_power_raw(_client, 0xAB);
    }
    self.lastError = rc == 0 ? nil : @"G 模式设置失败";
    return rc == 0;
}

- (int)rawCom:(int)com sub:(int)sub a1:(int)a1 a2:(int)a2
{
    if (![self connect]) return -1;
    return af_raw(_client, com, sub, a1, a2);
}

#pragma mark - 预设持久化

- (NSArray<AFPreset *> *)loadPresets
{
    NSData *data = [NSData dataWithContentsOfFile:[self configPath]];
    if (!data) {
        return @[[AFPreset defaultQuiet], [AFPreset defaultBalanced], [AFPreset defaultPerformance]];
    }
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:[NSDictionary class]]) return @[];

    NSMutableArray *list = [NSMutableArray array];
    for (NSDictionary *d in root[@"presets"] ?: @[]) {
        AFPreset *p = [AFPreset fromDict:d];
        if (p) [list addObject:p];
    }
    return list;
}

- (NSString *)loadActiveName
{
    NSData *data = [NSData dataWithContentsOfFile:[self configPath]];
    if (!data) return @"性能";
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return root[@"active"] ?: @"性能";
}

- (void)savePresets:(NSArray<AFPreset *> *)list activeName:(NSString *)name
{
    NSMutableArray *arr = [NSMutableArray array];
    for (AFPreset *p in list) [arr addObject:[p toDict]];
    NSDictionary *root = @{ @"presets": arr, @"active": name ?: @"" };
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:[self configPath] atomically:YES];
}

@end
