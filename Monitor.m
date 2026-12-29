#import "Monitor.h"

NSString *const diskKey = @"内置 SSD";
NSString *const swapKey = @"交换空间";
const double MB = 1000000, GB = 1000000000, cooldown = 1800;

double currentTime(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9;
}

NSString *sizeText(double n) {
    if (n>=1e12) return [NSString stringWithFormat:@"%.2f TB",n/1e12];
    if (n>=GB) return [NSString stringWithFormat:@"%.2f GB",n/GB];
    if (n>=MB) return [NSString stringWithFormat:@"%.1f MB",n/MB];
    if (n>=1000) return [NSString stringWithFormat:@"%.0f KB",n/1000];
    return [NSString stringWithFormat:@"%.0f B",n];
}

typedef NS_ENUM(NSUInteger, SourceKind) { Application, SystemProcess, OtherProcess };

static SourceKind sourceKind(NSString *source) {
    if ([source hasPrefix:@"/System/Library/"] || [source hasPrefix:@"/usr/libexec/"] ||
        [source hasPrefix:@"/usr/sbin/"] || [source hasPrefix:@"/sbin/"] ||
        [source hasPrefix:@"/usr/lib/"] || [source hasPrefix:@"/Library/Apple/System/Library/"])
        return SystemProcess;
    if ([source.pathExtension isEqual:@"app"]) return Application;
    return OtherProcess;
}

NSString *displayName(NSString *source) {
    if ([source isEqual:diskKey]) return @"整盘 · 内置 SSD";
    if ([source isEqual:swapKey]) return @"系统 · 交换空间";
    NSString *name = source.lastPathComponent;
    if ([name.pathExtension isEqual:@"app"]) name = name.stringByDeletingPathExtension;
    switch (sourceKind(source)) {
        case Application: return [@"应用 · " stringByAppendingString:name];
        case SystemProcess: return [@"系统进程 · " stringByAppendingString:name];
        case OtherProcess: return [@"其他进程 · " stringByAppendingString:name];
    }
}

static NSString *visibleWrites(WriteAmounts values) {
    // 设备和进程的计数范围不同，不能将差额归给系统。
    double apps = 0, system = 0, other = 0;
    for (NSString *key in values) {
        if ([key isEqual:diskKey]) continue;
        double bytes = values[key].doubleValue;
        switch (sourceKind(key)) {
            case Application: apps += bytes; break;
            case SystemProcess: system += bytes; break;
            case OtherProcess: other += bytes; break;
        }
    }
    if (!apps && !system && !other) return @"没有可归属的进程写入，来源未确定。";
    NSString *line = [NSString stringWithFormat:@"可见应用 %@ · 可见系统进程 %@",
                      apps ? sizeText(apps) : @"—", system ? sizeText(system) : @"—"];
    return other ? [line stringByAppendingFormat:@" · 其他进程 %@",sizeText(other)] : line;
}

NSArray<NSString *> *rankedApps(WriteAmounts values) {
    NSMutableArray *apps = [values.allKeys mutableCopy];
    [apps removeObject:diskKey];
    [apps sortUsingComparator:^NSComparisonResult(NSString *a,NSString *b) {
        NSComparisonResult order = [values[b] compare:values[a]];
        return order==NSOrderedSame ? [a compare:b] : order;
    }];
    return apps;
}

@implementation Sample
@end
@implementation Alert
@end

@interface Monitor ()
@property NSMutableArray<Sample *> *frames;
@property NSMutableDictionary<NSString *,NSNumber *> *sent;
@property NSMutableSet<NSString *> *quietRecords;
@property NSNumber *rate;
@property double session;
@property WriteAmounts five;
@property WriteAmounts minute;
@property double swapGrowth;
@property Sample *latest;
@property DiskCounters lastReadable;
@property double regularAfter;
@end

@implementation Monitor
- (instancetype)init {
    self = [super init];
    if (self) {
        _frames = [NSMutableArray array];
        _sent = [NSMutableDictionary dictionary];
        _quietRecords = [NSMutableSet set];
    }
    return self;
}

- (void)setMutedUntil:(double)time {
    _mutedUntil = time;
    if (time>0) [_quietRecords removeAllObjects];
}

- (BOOL)settling {
    return _latest && _latest.time < _regularAfter;
}

- (NSArray<Alert *> *)record:(Sample *)sample afterWake:(BOOL)wake {
    double elapsed = sample.time-_latest.time;
    // 后台唤醒可能早于桌面的唤醒通知。两个时钟的差值只在休眠时增长。
    if (_latest.awakeTime>0 && sample.awakeTime>0 && elapsed-(sample.awakeTime-_latest.awakeTime)>1)
        wake = YES;
    if (wake) {
        _regularAfter = sample.time + wakeGraceSeconds;
    } else if (_latest.time<_regularAfter && sample.time>_regularAfter) {
        // 跨过观察期边界的一个采样间隔无法拆分，常规判断从下一段开始。
        _regularAfter = sample.time;
    }
    BOOL reset = wake || !_latest || elapsed<=0 || elapsed>30;
    double written = 0;
    BOOL comparable = sample.disks.count && sample.disks.count==_latest.disks.count;
    for (NSNumber *device in sample.disks) {
        NSNumber *before = _lastReadable[device], *after = sample.disks[device];
        if (!before || [after compare:before]==NSOrderedAscending) {
            comparable = NO;
            continue;
        }
        written += after.unsignedLongLongValue-before.unsignedLongLongValue;
    }
    if (sample.disks.count) self.lastReadable = sample.disks;
    // 休眠或调度中断期间的增量只计入累计值，不拿它推算短时速度。
    self.session += written;
    self.rate = !reset && comparable ? @(written/elapsed) : nil;
    if (reset) {
        [_frames removeAllObjects];
        sample.changes = @{};
    } else if (comparable) {
        NSMutableDictionary *values = [sample.changes mutableCopy];
        values[diskKey] = @(written);
        sample.changes = values;
    }
    self.latest = sample;
    [_frames addObject:sample];
    while (_frames.firstObject.time<sample.time-300) [_frames removeObjectAtIndex:0];

    NSMutableDictionary *minute = [NSMutableDictionary dictionary];
    NSMutableDictionary *five = [NSMutableDictionary dictionary];
    double low = sample.swap.doubleValue;
    for (Sample *frame in _frames) {
        if (frame.swap) low = MIN(low,frame.swap.doubleValue);
        double age = sample.time-frame.time;
        if (age>=300) continue;
        for (NSString *key in frame.changes) {
            double n = frame.changes[key].doubleValue;
            five[key] = @([five[key] doubleValue]+n);
            if (age<60) minute[key] = @([minute[key] doubleValue]+n);
        }
    }
    self.swapGrowth = sample.swap.doubleValue-low;
    self.minute = minute;
    self.five = five;
    return [self newAlerts];
}

- (NSUInteger)periodFor:(NSString *)source {
    double recent = [_minute[source] doubleValue], longer = [_five[source] doubleValue];
    if (recent>=GB) return 1;
    if (self.settling || (recent<120*MB && longer<300*MB)) return 0;
    double buckets[30] = {0};
    for (Sample *frame in _frames) {
        if (frame.time<=_regularAfter) continue;
        int i = (int)((_latest.time-frame.time)/10);
        if (i>=0 && i<30) buckets[i] += frame.changes[source].doubleValue;
    }
    int active = 0;
    double eligible = 0;
    for (int i=0;i<30;i++) {
        eligible += buckets[i];
        if (buckets[i]>=MB) active++;
        if (i==5 && active>=4 && eligible>=120*MB) return 1;
    }
    return active>=12 && eligible>=300*MB ? 5 : 0;
}

- (NSArray<Alert *> *)newAlerts {
    double now = _latest.time;
    for (NSString *source in _sent.allKeys) {
        if (_sent[source].doubleValue<=now) [_sent removeObjectForKey:source];
    }
    BOOL muted = _mutedUntil>now;
    if (!muted && _mutedUntil) self.mutedUntil = 0;
    NSMutableArray *events = [NSMutableArray array];
    NSMutableArray *sources = [rankedApps(_five) mutableCopy];
    if (_swapGrowth>=GB) [sources addObject:swapKey];
    if (_rate) [sources addObject:diskKey];

    if (!muted) {
        for (NSString *key in _quietRecords.allObjects) {
            if (![sources containsObject:key]) [_quietRecords removeObject:key];
        }
    }
    for (NSString *key in sources) {
        if (_sent[key]) continue;
        BOOL swap = [key isEqual:swapKey];
        NSUInteger period = swap ? 5 : [self periodFor:key];
        if ([_quietRecords containsObject:key]) {
            if (muted) continue;
            if (period && !swap && [_latest.changes[key] doubleValue]<MB) continue;
            [_quietRecords removeObject:key];
        }
        if (!period) continue;
        Alert *alert = [Alert new];
        alert.source = key;
        alert.muted = muted;
        WriteAmounts values = period==1 ? _minute : _five;
        if (swap) {
            alert.detail = [NSString stringWithFormat:@"近 5 分钟增长 %@",sizeText(_swapGrowth)];
            alert.hint = @"可在活动监视器中检查内存占用。";
        } else {
            alert.detail = [NSString stringWithFormat:@"近 %lu 分钟写入 %@",(unsigned long)period,
                            sizeText([values[key] doubleValue])];
        }
        if ([key isEqual:diskKey]) alert.hint = visibleWrites(values);
        [events addObject:alert];
        if (muted) [_quietRecords addObject:key];
        else _sent[key] = @(now+cooldown);
    }
    return events;
}
@end
