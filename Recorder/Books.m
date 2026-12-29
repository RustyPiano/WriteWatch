#import "Recorder.h"

@implementation CounterBook {
    NSMutableDictionary<NSNumber *, NSData *> *_last;
    uint64_t _tick;
}
- (instancetype)init {
    if ((self = [super init])) _last = [NSMutableDictionary dictionary];
    return self;
}
- (NSDictionary<NSNumber *, NSNumber *> *)update:(const ProcessCounter *)list count:(NSUInteger)count tick:(uint64_t)tick {
    NSMutableDictionary *next = [NSMutableDictionary dictionaryWithCapacity:count];
    NSMutableDictionary *deltas = [NSMutableDictionary dictionary];
    for (NSUInteger i=0;i<count;i++) {
        ProcessCounter now = list[i], old = {0};
        NSNumber *key = @(now.pid);
        NSData *before = _last[key];
        [before getBytes:&old length:sizeof old];
        BOOL same = before && old.start==now.start;
        // 计数器只增不减。读到更小的值就保留旧基线，免得回升时重复计算。
        if (same && now.bytes<old.bytes) now.bytes = old.bytes;
        next[key] = [NSData dataWithBytes:&now length:sizeof now];
        if (!_tick) continue;
        // 只有本次间隔内启动的进程能从零算起，其他新出现的只取基线。
        if (!same) {
            if (!now.start || now.start<_tick) continue;
            old.bytes = 0;
        }
        if (now.bytes>old.bytes) deltas[key] = @(now.bytes-old.bytes);
    }
    _last = next;
    _tick = tick;
    return deltas;
}
- (uint64_t)peek:(ProcessCounter)now {
    ProcessCounter old = {0};
    NSNumber *key = @(now.pid);
    NSData *before = _last[key];
    [before getBytes:&old length:sizeof old];
    if (!before || old.start!=now.start) {
        if (!_tick || !now.start || now.start<_tick) return 0;       // 不是刚启动的，留给下一次 update 取基线
        old.bytes = 0;
    } else if (now.bytes<=old.bytes) return 0;
    _last[key] = [NSData dataWithBytes:&now length:sizeof now];
    return now.bytes-old.bytes;
}
@end

#pragma mark 分钟

static void bump(NSMutableDictionary *into, id key, double amount) {
    if (amount) into[key] = @([into[key] doubleValue]+amount);
}

@implementation Tick
@end

@implementation MinuteBook {
    NSMutableDictionary *_row, *_late;
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_apps;
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_loops;
    NSMutableDictionary *_front, *_loose;
    double _clock, _settling;               // 不受改系统时间影响的计时；到这一刻为止算刚唤醒
}
- (void)begin:(double)minute {
    _row = [@{@"t":@(minute)} mutableCopy];
    _apps = [NSMutableDictionary dictionary];
    _loops = [NSMutableDictionary dictionary];
    _front = [NSMutableDictionary dictionary];
    _loose = [NSMutableDictionary dictionary];
    _late = [NSMutableDictionary dictionary];
}
- (NSMutableDictionary *)app:(NSString *)name {
    return _apps[name] ?: (_apps[name] = [NSMutableDictionary dictionary]);
}
static void place(NSMutableDictionary *into, FileEffect *effect) {
    NSMutableArray *entry = into[effect.place] ?: (into[effect.place] = [@[@0,@0] mutableCopy]);
    entry[0] = @([entry[0] longLongValue]+effect.written);
    entry[1] = @([entry[1] intValue]+1);
}
- (NSArray<NSDictionary *> *)add:(Tick *)tick {
    NSMutableArray *done = [NSMutableArray array];
    double minute = floor(tick.wall/60)*60;
    if (_row && [_row[@"t"] doubleValue]!=minute) [done addObjectsFromArray:[self flush]];
    if (!_row) [self begin:minute];
    // 休眠或采样中断期间的写入说不清是哪一刻发生的，单独记，不参与短时判断。
    BOOL interrupted = tick.elapsed>30 || tick.elapsed-tick.awake>1;
    _clock += tick.elapsed;
    if (interrupted) _settling = _clock+90;
    if (_clock<_settling) _row[@"wake"] = @1;
    if (!tick.first) bump(_row,interrupted ? @"gap" : @"s",tick.elapsed);
    if (tick.disk) bump(_row,@"disk",tick.disk.doubleValue);
    if (tick.swapOut) bump(_row,@"swap",tick.swapOut.doubleValue);
    if (tick.freeSpace) _row[@"free"] = tick.freeSpace;
    if (tick.skipped) bump(_row,@"skip",tick.skipped);
    if (tick.faults) bump(_row,@"fault",tick.faults);
    if (tick.front && tick.active && !interrupted) bump(_front,tick.front,tick.elapsed);
    for (NSString *source in tick.writes) {
        if (interrupted) { bump(_late,source,tick.writes[source].doubleValue); continue; }
        NSMutableDictionary *app = [self app:source];
        bump(app,@"w",tick.writes[source].doubleValue);
        if (tick.via[source]) app[@"via"] = tick.via[source];
    }
    NSMutableSet *counted = [NSMutableSet set];
    for (FileEffect *effect in tick.files) {
        if (!effect.source) { place(_loose,effect); continue; }
        NSMutableDictionary *app = [self app:effect.source];
        bump(app,@"grow",effect.growth);
        bump(app,@"old",effect.replaced);
        bump(app,@"unsure",effect.unsure);
        NSMutableDictionary *how = app[@"how"] ?: (app[@"how"] = [NSMutableDictionary dictionary]);
        bump(how,[NSString stringWithFormat:@"%C",effect.how],1);
        place(app[@"to"] ?: (app[@"to"] = [NSMutableDictionary dictionary]),effect);
        if (!effect.again || !effect.mark) continue;
        // 同一次采样里，打开的文件和改动通知可能都报了它
        NSArray *key = @[effect.source,effect.mark];
        if ([counted containsObject:key]) continue;
        [counted addObject:key];
        NSMutableDictionary *loops = _loops[effect.source] ?: (_loops[effect.source] = [NSMutableDictionary dictionary]);
        NSArray *loop = loops[effect.mark];
        loops[effect.mark] = @[@([loop.firstObject intValue]+1),@(effect.size)];
    }
    return done;
}
- (NSArray<NSDictionary *> *)flush {
    if (!_row) return @[];
    NSMutableDictionary *row = _row, *apps = [NSMutableDictionary dictionary];
    double rest = 0;
    for (NSString *name in _apps) {
        NSMutableDictionary *app = _apps[name];
        // 零碎写入合并成一项，保证各项相加仍等于总数。
        if ([app[@"w"] doubleValue]<100000 && llabs([app[@"grow"] longLongValue])<100000 && [app[@"old"] doubleValue]<100000) {
            rest += [app[@"w"] doubleValue];
            continue;
        }
        NSString *top = nil;
        for (NSString *mark in _loops[name])
            if (!top || [_loops[name][mark][0] intValue]>[_loops[name][top][0] intValue]) top = mark;
        if (top) app[@"loop"] = [@[top] arrayByAddingObjectsFromArray:_loops[name][top]];
        apps[name] = app;
    }
    for (NSString *key in @[@"s",@"gap"]) if (row[key]) row[key] = @(lround([row[key] doubleValue]));
    for (NSString *name in _front.allKeys) _front[name] = @(lround([_front[name] doubleValue]));
    if (rest) row[@"rest"] = @(rest);
    if (apps.count) row[@"apps"] = apps;
    if (_front.count) row[@"front"] = _front;
    if (_loose.count) row[@"loose"] = _loose;
    if (_late.count) row[@"late"] = _late;
    _row = nil;
    return @[row];
}
@end

#pragma mark 存储

#include <fcntl.h>
#include <sys/stat.h>

@interface RecordStore ()
@property NSString *problem;
@end
@implementation RecordStore {
    NSMutableArray<NSDictionary *> *_waiting;
}
- (instancetype)initWithFolder:(NSString *)folder {
    if ((self = [super init])) {
        _folder = [folder copy];
        _keepDays = 30;
        _waiting = [NSMutableArray array];
    }
    return self;
}
static NSString *fileName(double time) {
    NSDateComponents *c = [[NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian]
        components:NSCalendarUnitYear|NSCalendarUnitMonth|NSCalendarUnitDay fromDate:[NSDate dateWithTimeIntervalSince1970:time]];
    return [NSString stringWithFormat:@"%04ld-%02ld-%02ld.jsonl",(long)c.year,(long)c.month,(long)c.day];
}
// 一次写完整批。写不全就截回原来的长度，文件里不会留下半批。
static BOOL appendData(NSString *path, NSData *data, NSString **problem) {
    int fd = open(path.fileSystemRepresentation,O_RDWR|O_CREAT|O_APPEND|O_CLOEXEC|O_NOFOLLOW,0600);
    struct stat info;
    if (fd<0 || fstat(fd,&info)) {
        *problem = @(strerror(errno));
        if (fd>=0) close(fd);
        return NO;
    }
    NSMutableData *whole = [NSMutableData data];
    char last = '\n';
    // 上次若因断电留下半行，另起一行，只损失那一行。
    if (info.st_size>0 && pread(fd,&last,1,info.st_size-1)==1 && last!='\n') [whole appendBytes:"\n" length:1];
    [whole appendData:data];
    const char *bytes = whole.bytes;
    size_t done = 0;
    while (done<whole.length) {
        ssize_t n = write(fd,bytes+done,whole.length-done);
        if (n<0 && errno==EINTR) continue;
        if (n<=0) break;
        done += n;
    }
    BOOL ok = done==whole.length;
    if (!ok) {
        *problem = @(strerror(errno));
        ftruncate(fd,info.st_size);
    }
    close(fd);
    return ok;
}
- (BOOL)append:(NSArray<NSDictionary *> *)rows {
    @synchronized (self) {
        [_waiting addObjectsFromArray:rows];
        if (!_waiting.count) return YES;
        NSFileManager *files = NSFileManager.defaultManager;
        [files createDirectoryAtPath:_folder withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:nil];
        NSString *problem = nil;
        BOOL created = NO;
        while (_waiting.count) {
            NSString *name = fileName([_waiting[0][@"t"] doubleValue]);
            NSMutableData *data = [NSMutableData data];
            NSUInteger n = 0;
            for (NSDictionary *row in _waiting) {
                if (![fileName([row[@"t"] doubleValue]) isEqual:name]) break;
                NSData *line = [NSJSONSerialization isValidJSONObject:row]
                    ? [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nil] : nil;
                if (line) { [data appendData:line]; [data appendBytes:"\n" length:1]; }
                n++;
            }
            NSString *path = [_folder stringByAppendingPathComponent:name];
            created = created || ![files fileExistsAtPath:path];
            if (!appendData(path,data,&problem)) break;
            [_waiting removeObjectsInRange:NSMakeRange(0,n)];
        }
        self.problem = problem;
        // 磁盘写不进去时先留在内存，最多一天，免得越积越多。
        if (_waiting.count>1440) [_waiting removeObjectsInRange:NSMakeRange(0,_waiting.count-1440)];
        if (created) [self prune];
        return !problem;
    }
}
- (NSArray<NSString *> *)files {
    NSArray *all = [NSFileManager.defaultManager contentsOfDirectoryAtPath:_folder error:nil];
    NSPredicate *ours = [NSPredicate predicateWithFormat:@"SELF MATCHES '[0-9]{4}-[0-9]{2}-[0-9]{2}\\\\.jsonl'"];
    return [[all filteredArrayUsingPredicate:ours] sortedArrayUsingSelector:@selector(compare:)];
}
- (void)prune {
    NSArray *files = [self files];
    for (NSUInteger i=0;i+_keepDays<files.count;i++)
        [NSFileManager.defaultManager removeItemAtPath:[_folder stringByAppendingPathComponent:files[i]] error:nil];
}
- (NSArray<NSDictionary *> *)rowsSkippingBad:(NSUInteger *)bad {
    NSMutableArray *rows = [NSMutableArray array];
    @synchronized (self) {
        for (NSString *name in [self files]) @autoreleasepool {
            NSData *data = [NSData dataWithContentsOfFile:[_folder stringByAppendingPathComponent:name]];
            const char *at = data.bytes, *end = at+data.length;
            while (at<end) {
                const char *stop = memchr(at,'\n',end-at) ?: end;
                if (stop>at) {
                    NSData *line = [NSData dataWithBytesNoCopy:(void *)at length:stop-at freeWhenDone:NO];
                    NSDictionary *row = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
                    if ([row isKindOfClass:NSDictionary.class] && [row[@"t"] isKindOfClass:NSNumber.class]) [rows addObject:row];
                    else if (bad) (*bad)++;
                }
                at = stop+1;
            }
        }
        [rows addObjectsFromArray:_waiting];
    }
    return [rows sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"t" ascending:YES]]];
}
@end
