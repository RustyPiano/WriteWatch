#import "Recorder.h"
#import "../Monitor.h"

// 每分钟一格的时间线。规则都在这上面重放。
@interface Track : NSObject {
@public
    double *wrote, *front, *own, *placed, *grew, *unsure, *replaced;
}
@property NSUInteger minutes;
@property NSString *name;
@property double total;
@property int loopTimes, loopMinutes;
@property double loopSize;
@end
@implementation Track
- (instancetype)initWithName:(NSString *)name minutes:(NSUInteger)n {
    if ((self = [super init])) {
        _name = name;
        _minutes = n;
        wrote = calloc(n*7,sizeof(double));
        front = wrote+n; own = front+n; placed = own+n; grew = placed+n; unsure = grew+n; replaced = unsure+n;
    }
    return self;
}
- (void)dealloc { free(wrote); }
@end

@interface Timeline : NSObject
@property double start;
@property NSUInteger minutes;
@property NSDictionary<NSString *, Track *> *tracks;
@property NSMutableIndexSet *skipped;        // 刚唤醒，不参与短时判断
@property double seconds, gap, disk, seen, late, swap, files, sure, missed;
@property NSUInteger starts;
@end
@implementation Timeline
@end

static double number(id value) { return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0; }
static NSDictionary *table(id value) { return [value isKindOfClass:NSDictionary.class] ? value : @{}; }

static Timeline *timeline(NSArray<NSDictionary *> *rows) {
    Timeline *line = [Timeline new];
    NSMutableArray *minutes = [NSMutableArray array];
    for (NSDictionary *row in rows) {
        if (row[@"start"]) line.starts++;
        else [minutes addObject:row];
    }
    line.skipped = [NSMutableIndexSet indexSet];
    if (!minutes.count) { line.tracks = @{}; return line; }
    line.start = number(minutes.firstObject[@"t"]);
    double last = number([minutes.lastObject objectForKey:@"t"]);
    // 系统时间被大幅改动时，时间线会长得离谱。只取最近 40 天。
    if (last-line.start>40*86400) line.start = last-40*86400;
    line.minutes = (NSUInteger)((last-line.start)/60)+1;
    NSMutableDictionary<NSString *, Track *> *tracks = [NSMutableDictionary dictionary];
    Track *(^track)(NSString *) = ^(NSString *name) {
        return tracks[name] ?: (tracks[name] = [[Track alloc] initWithName:name minutes:line.minutes]);
    };
    // 命令行工具算在启动它的 App 头上，判断“正在用”时要看那个 App。
    NSMutableDictionary *via = [NSMutableDictionary dictionary], *front = [NSMutableDictionary dictionary];
    for (NSDictionary *row in minutes) {
        double t = number(row[@"t"]);
        if (t<line.start) continue;
        NSUInteger i = (NSUInteger)((t-line.start)/60);
        line.seconds += number(row[@"s"]);
        line.gap += number(row[@"gap"]);
        line.disk += number(row[@"disk"]);
        line.swap += number(row[@"swap"]);
        line.missed += number(row[@"skip"]);
        line.seen += number(row[@"rest"]);
        for (id bytes in table(row[@"late"]).allValues) { line.late += number(bytes); line.seen += number(bytes); }
        if (row[@"wake"]) [line.skipped addIndex:i];
        NSDictionary *who = table(row[@"front"]);
        for (NSString *name in who) {
            NSMutableDictionary *seconds = front[name] ?: (front[name] = [NSMutableDictionary dictionary]);
            seconds[@(i)] = @(number(seconds[@(i)])+number(who[name]));
        }
        NSDictionary *apps = table(row[@"apps"]);
        for (NSString *name in apps) {
            NSDictionary *app = table(apps[name]);
            Track *one = track(name);
            double w = number(app[@"w"]);
            one->wrote[i] += w;
            one.total += w;
            line.seen += w;
            one->grew[i] += number(app[@"grow"]);
            one->unsure[i] += number(app[@"unsure"]);
            one->replaced[i] += number(app[@"old"]);
            NSDictionary *to = table(app[@"to"]);
            for (NSString *place in to) {
                NSArray *entry = [to[place] isKindOfClass:NSArray.class] ? to[place] : nil;
                double bytes = number(entry.firstObject);
                one->placed[i] += bytes;
                if (placeIsOwn(place)) one->own[i] += bytes;
            }
            NSArray *loop = [app[@"loop"] isKindOfClass:NSArray.class] ? app[@"loop"] : nil;
            if (loop.count==3 && number(loop[1])>=1) {
                one.loopTimes += number(loop[1]);
                one.loopMinutes++;
                one.loopSize = MAX(one.loopSize,number(loop[2]));
            }
            if ([app[@"via"] isKindOfClass:NSString.class]) {
                NSMutableSet *parents = via[name] ?: (via[name] = [NSMutableSet set]);
                [parents addObject:app[@"via"]];
            }
        }
    }
    for (Track *one in tracks.allValues) {
        for (NSString *name in [[NSSet setWithObject:one.name] setByAddingObjectsFromSet:via[one.name] ?: [NSSet set]]) {
            NSDictionary *seconds = front[name];
            for (NSNumber *i in seconds) one->front[i.unsignedIntegerValue] = MIN(60,one->front[i.unsignedIntegerValue]+number(seconds[i]));
        }
    }
    line.tracks = tracks;
    return line;
}

static NSUInteger dayAt(Timeline *line, NSUInteger i) {
    double local = line.start+i*60;
    return (NSUInteger)floor((local+[NSTimeZone.localTimeZone secondsFromGMTForDate:[NSDate dateWithTimeIntervalSince1970:local]])/86400);
}

enum { useMask = 1, ownMask = 2, beforeMask = 4 };
typedef struct { NSUInteger minute; double bytes, front, own, placed, grew, unsure, before; NSUInteger days; int reasons; } Moment;

// 滑动窗口走一遍，超过限额就看有没有理由。同一来源 6 小时内只算一次。
static void replay(Timeline *line, Track *one, int window, double limit, int mask, void (^ask)(Moment)) {
    double sum = 0, frontHour = 0, own = 0, placed = 0, grew = 0, unsure = 0;
    double best = 0, today = 0;                    // 之前各天的最高值，和今天到目前为止的最高值
    NSUInteger days = 0, day = NSNotFound;
    NSInteger quietUntil = -1;
    for (NSUInteger i=0;i<line.minutes;i++) {
        NSUInteger now = dayAt(line,i);
        if (now!=day) {
            if (day!=NSNotFound) { best = MAX(best,today); days++; }
            today = 0;
            day = now;
        }
        BOOL counted = ![line.skipped containsIndex:i];
        sum += counted ? one->wrote[i] : 0;
        frontHour += one->front[i];
        own += one->own[i]; placed += one->placed[i]; grew += one->grew[i]; unsure += one->unsure[i];
        if (i>=(NSUInteger)window) {
            NSUInteger j = i-window;
            sum -= [line.skipped containsIndex:j] ? 0 : one->wrote[j];
            own -= one->own[j]; placed -= one->placed[j]; grew -= one->grew[j]; unsure -= one->unsure[j];
        }
        if (i>=60) frontHour -= one->front[i-60];
        today = MAX(today,sum);
        if (sum<limit || (NSInteger)i<=quietUntil) {
            if (sum>=limit) quietUntil = i+360;     // 还没停，就接着算同一次
            continue;
        }
        Moment m = {i,sum,frontHour,own,placed,grew,unsure,best,days,0};
        if (frontHour>=600) m.reasons |= useMask;
        // 看清了至少两成去向，且一半以上在自己的文件夹里
        if (placed>=sum*0.2 && own>=placed*0.5) m.reasons |= ownMask;
        if (days>=3 && best>0 && sum<=best*1.5) m.reasons |= beforeMask;
        if (m.reasons & mask) continue;
        quietUntil = i+360;
        ask(m);
    }
}
static BOOL isSystem(NSString *name) { return [name hasPrefix:@"系统进程"]; }

static NSUInteger asks(Timeline *line, int window, double limit, int mask) {
    __block NSUInteger n = 0;
    for (Track *one in line.tracks.allValues) if (!isSystem(one.name)) replay(line,one,window,limit,mask,^(Moment m){ n++; });
    return n;
}
NSUInteger askCount(NSArray<NSDictionary *> *rows, int window, double limit, int mask) {
    return asks(timeline(rows),window,limit,mask);
}

static NSString *when(double time, NSString *format) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = format;
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:time]];
}
static NSString *percent(double part, double whole) {
    return whole>0 ? [NSString stringWithFormat:@"%.0f%%",MIN(1,MAX(0,part/whole))*100] : @"—";
}

NSString *reportText(NSArray<NSDictionary *> *rows, NSUInteger badLines) {
    Timeline *line = timeline(rows);
    NSMutableString *out = [NSMutableString stringWithString:@"写入记录小结（格式 1）\n"];
    if (!line.minutes || line.seconds<60) return [out stringByAppendingString:@"还没有足够的记录，请再等几分钟。\n"];
    [out appendFormat:@"%@ 到 %@，共记录 %.1f 小时，休眠或中断 %.1f 小时，启动 %lu 次",when(line.start,@"yyyy-MM-dd HH:mm"),
        when(line.start+line.minutes*60,@"yyyy-MM-dd HH:mm"),line.seconds/3600,line.gap/3600,(unsigned long)line.starts];
    if (badLines) [out appendFormat:@"，跳过 %lu 行损坏的记录",(unsigned long)badLines];
    [out appendFormat:@"\n内置 SSD 共写入 %@，能看到的进程写入 %@，交换空间写出 %@\n",sizeText(line.disk),sizeText(line.seen),sizeText(line.swap)];

    NSArray<Track *> *ranked = [line.tracks.allValues sortedArrayUsingComparator:^NSComparisonResult(Track *a, Track *b) {
        return a.total==b.total ? [a.name compare:b.name] : a.total<b.total ? NSOrderedDescending : NSOrderedAscending;
    }];
    double placed = 0, wrote = 0;
    for (Track *one in ranked) for (NSUInteger i=0;i<line.minutes;i++) {
        wrote += one->wrote[i];
        placed += MIN(one->placed[i],one->wrote[i]);
    }
    [out appendFormat:@"看清去向的写入约占 %@，来不及看的文件改动 %.0f 个\n",percent(placed,wrote),line.missed];

    [out appendString:@"\n一、每套规则会问你几次（不含系统进程，同一来源 6 小时内只算一次）\n"];
    [out appendString:@"超过多少\t只看多少\t加上在用\t加上自己的文件夹\t加上以前也这样\t三条都加\n"];
    for (NSNumber *window in @[@10,@60]) for (NSNumber *gb in @[@0.5,@1,@2,@5,@10]) {
        double limit = gb.doubleValue*GB;
        int w = window.intValue;
        [out appendFormat:@"%@ %g GB\t%lu\t%lu\t%lu\t%lu\t%lu\n",w==60 ? @"1 小时" : @"10 分钟",gb.doubleValue,
            (unsigned long)asks(line,w,limit,0),(unsigned long)asks(line,w,limit,useMask),(unsigned long)asks(line,w,limit,ownMask),
            (unsigned long)asks(line,w,limit,beforeMask),(unsigned long)asks(line,w,limit,useMask|ownMask|beforeMask)];
    }
    [out appendString:@"“以前也这样”要先记满 3 天才会起作用。\n"];

    [out appendString:@"\n二、一小时写入超过 0.5 GB 的时候\n"];
    NSMutableArray *moments = [NSMutableArray array];
    for (Track *one in ranked) replay(line,one,60,0.5*GB,0,^(Moment m) {
        NSMutableArray *why = [NSMutableArray array];
        if (m.reasons & useMask) [why addObject:@"在用"];
        if (m.reasons & ownMask) [why addObject:@"自己的文件夹"];
        if (m.reasons & beforeMask) [why addObject:@"以前也这样"];
        double t = line.start+m.minute*60;
        [moments addObject:@[@(t),[NSString stringWithFormat:@"%@\t%@\t%@\t前台 %.0f 分钟\t自己的文件夹 %@\t留下 %@（拿不准 %@）\t理由：%@\n",
            when(t,@"MM-dd HH:mm"),one.name,sizeText(m.bytes),m.front/60,percent(m.own,m.placed),
            percent(m.grew,m.bytes),percent(m.unsure,m.bytes),why.count ? [why componentsJoinedByString:@"、"] : @"没有"]]];
    });
    [moments sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [a[0] compare:b[0]]; }];
    if (!moments.count) [out appendString:@"没有\n"];
    for (NSUInteger i=0;i<MIN(moments.count,60);i++) [out appendString:moments[i][1]];
    if (moments.count>60) [out appendFormat:@"另有 %lu 次未列出\n",(unsigned long)moments.count-60];

    [out appendString:@"\n三、反复改写同一个文件\n"];
    BOOL any = NO;
    for (Track *one in ranked) {
        if (one.loopTimes<20 || one.loopSize*one.loopTimes<100*MB) continue;
        any = YES;
        [out appendFormat:@"%@\t%d 分钟里改写 %d 次\t文件最大 %@\n",one.name,one.loopMinutes,one.loopTimes,sizeText(one.loopSize)];
    }
    if (!any) [out appendString:@"没有\n"];

    [out appendString:@"\n四、写入最多的来源\n"];
    for (NSUInteger i=0;i<MIN(ranked.count,15);i++) [out appendFormat:@"%@\t%@\n",ranked[i].name,sizeText(ranked[i].total)];

    // 供重新计算其他规则：来源、当天第几小时、写入、前台分钟、自己的文件夹、看清去向、净增、拿不准、换掉（MB）
    [out appendString:@"\n五、按小时明细（MB，供重新计算规则）\n"];
    NSUInteger lines = 0;
    NSTimeInterval offset = [NSTimeZone.localTimeZone secondsFromGMTForDate:[NSDate dateWithTimeIntervalSince1970:line.start]];
    for (Track *one in ranked) {
        NSInteger i = -(NSInteger)(((long long)(line.start+offset)%3600)/60);
        for (;i<(NSInteger)line.minutes && lines<1500;i+=60) {
            double v[7] = {0};
            double *from[7] = {one->wrote,one->front,one->own,one->placed,one->grew,one->unsure,one->replaced};
            for (NSInteger j=MAX(0,i);j<MIN(i+60,(NSInteger)line.minutes);j++) for (int k=0;k<7;k++) v[k] += from[k][j];
            if (v[0]<50*MB) continue;
            [out appendFormat:@"%@\t%@\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\n",when(line.start+i*60,@"MM-dd HH"),one.name,v[0]/MB,v[1]/60,
                v[2]/MB,v[3]/MB,v[4]/MB,v[5]/MB,v[6]/MB];
            lines++;
        }
    }
    if (!lines) [out appendString:@"没有超过 50 MB 的小时\n"];
    return out;
}
