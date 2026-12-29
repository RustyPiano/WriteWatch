#import "Recorder.h"
#import "../Monitor.h"

// 每分钟一格的时间线。规则都在这上面重放。
@interface Track : NSObject {
@public
    float *wrote, *front, *own, *placed, *grew, *unsure, *replaced;     // 写得很少的来源不建，省内存
}
@property NSUInteger minutes;
@property NSString *name;
@property double total;
@property NSMutableDictionary<NSNumber *, NSNumber *> *peaks;
@property int loopTimes, loopMinutes;
@property double loopSize;
@end
@implementation Track
- (instancetype)initWithName:(NSString *)name minutes:(NSUInteger)n total:(double)total {
    if ((self = [super init])) {
        _name = name;
        _minutes = n;
        _total = total;
        _peaks = [NSMutableDictionary dictionary];
        if (total<50*MB || !(wrote = calloc(n*7,sizeof(float)))) return self;
        front = wrote+n; own = front+n; placed = own+n; grew = placed+n; unsure = grew+n; replaced = unsure+n;
    }
    return self;
}
- (void)dealloc { free(wrote); }
@end

@interface Timeline : NSObject {
@public
    uint8_t *skip;                          // 刚唤醒，不参与规则
    uint32_t *day;
    double *recorded;                       // 这一分钟里记录了几秒
}
@property double start;
@property NSUInteger minutes;
@property NSDictionary<NSString *, Track *> *tracks;
@property double seconds, gap, disk, seen, late, swap, missed, faults, loose;
@property NSUInteger starts;
@end
@implementation Timeline
- (void)dealloc { free(skip); free(day); free(recorded); }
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
    if (!minutes.count) { line.tracks = @{}; return line; }
    line.start = number(minutes.firstObject[@"t"]);
    double last = number([minutes.lastObject objectForKey:@"t"]);
    // 系统时间被大幅改动时，时间线会长得离谱。只取最近 40 天。
    if (last-line.start>40*86400) line.start = last-40*86400;
    line.minutes = (NSUInteger)((last-line.start)/60)+1;
    line->skip = calloc(line.minutes,1);
    line->day = calloc(line.minutes,sizeof *line->day);
    line->recorded = calloc(line.minutes,sizeof(double));
    NSTimeZone *zone = NSTimeZone.localTimeZone;
    double offset = 0;
    for (NSUInteger i=0;i<line.minutes;i++) @autoreleasepool {
        double t = line.start+i*60;
        if (i%15==0) offset = [zone secondsFromGMTForDate:[NSDate dateWithTimeIntervalSince1970:t]];
        line->day[i] = (uint32_t)floor((t+offset)/86400);
    }
    NSMutableDictionary<NSString *, NSNumber *> *totals = [NSMutableDictionary dictionary];
    for (NSDictionary *row in minutes) {
        if (number(row[@"t"])<line.start) continue;
        NSDictionary *apps = table(row[@"apps"]);
        for (NSString *name in apps) totals[name] = @(totals[name].doubleValue+number(table(apps[name])[@"w"]));
    }
    NSMutableDictionary<NSString *, Track *> *tracks = [NSMutableDictionary dictionary];
    for (NSString *name in totals) tracks[name] = [[Track alloc] initWithName:name minutes:line.minutes total:totals[name].doubleValue];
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
        line.faults += number(row[@"fault"]);
        line.seen += number(row[@"rest"]);
        for (id bytes in table(row[@"late"]).allValues) { line.late += number(bytes); line.seen += number(bytes); }
        line->recorded[i] += number(row[@"s"]);
        for (id entry in table(row[@"loose"]).allValues) if ([entry isKindOfClass:NSArray.class]) line.loose += number([entry firstObject]);
        if (row[@"wake"]) line->skip[i] = 1;
        NSDictionary *who = table(row[@"front"]);
        for (NSString *name in who) {
            NSMutableDictionary *seconds = front[name] ?: (front[name] = [NSMutableDictionary dictionary]);
            seconds[@(i)] = @(number(seconds[@(i)])+number(who[name]));
        }
        NSDictionary *apps = table(row[@"apps"]);
        for (NSString *name in apps) {
            NSDictionary *app = table(apps[name]);
            Track *one = tracks[name];
            double w = number(app[@"w"]);
            line.seen += w;
            if (one->wrote) {
                one->wrote[i] += w;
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
        if (!one->wrote) continue;
        for (NSString *name in [[NSSet setWithObject:one.name] setByAddingObjectsFromSet:via[one.name] ?: [NSSet set]]) {
            NSDictionary *seconds = front[name];
            for (NSNumber *i in seconds) one->front[i.unsignedIntegerValue] = MIN(60,one->front[i.unsignedIntegerValue]+number(seconds[i]));
        }
    }
    line.tracks = tracks;
    return line;
}

enum { useMask = 1, ownMask = 2, beforeMask = 4 };
typedef struct { NSUInteger minute; double bytes, front, own, placed, grew, unsure, before; NSUInteger days; int reasons; } Moment;

// 滑动窗口走一遍，超过限额就看有没有理由。
// 有理由就放过已经写下的这些，再写满一个限额才重新看，否则写完之后窗口一滑，理由没了，会平白多问一次。
// 问过一次后，要停下来满 6 小时才会再问。
static void replay(Timeline *line, Track *one, int window, double limit, int mask, void (^ask)(Moment)) {
    if (one.total<limit || !one->wrote) return;
    double sum = 0, fresh = 0, frontHour = 0, own = 0, placed = 0, grew = 0, unsure = 0;
    double best = 0, last = 0, today = 0, recorded = 0;      // 之前各天的最高值；昨天、今天的最高值；今天的记录时长
    NSUInteger days = 0, turned = 0;
    NSInteger quietUntil = -1, settled = -1;       // 到哪一分钟为止的写入已经放过
    for (NSUInteger i=0;i<line.minutes;i++) {
        if (i && line->day[i]!=line->day[i-1]) {
            last = today;
            turned = i;
            days += recorded>=6*3600;              // 记满 6 小时才算一天
            today = recorded = 0;
        }
        // 跨过零点的这一次写入不能拿自己当先例，等窗口里都是今天的了再算上昨天
        if (turned && i==turned+window) best = MAX(best,last);
        recorded += line->recorded[i];
        frontHour += one->front[i];
        if (i>=60) frontHour -= one->front[i-60];
        if (!line->skip[i]) {
            sum += one->wrote[i]; fresh += one->wrote[i];
            own += one->own[i]; placed += one->placed[i]; grew += one->grew[i]; unsure += one->unsure[i];
        }
        NSInteger j = (NSInteger)i-window;
        if (j>=0 && !line->skip[j]) {
            sum -= one->wrote[j];
            if (j>settled) fresh -= one->wrote[j];
            own -= one->own[j]; placed -= one->placed[j]; grew -= one->grew[j]; unsure -= one->unsure[j];
        }
        today = MAX(today,sum);
        if ((NSInteger)i<=quietUntil) {
            if (sum>=limit) quietUntil = i+360;    // 还没停，就接着算同一次
            continue;
        }
        if (fresh<limit) continue;
        Moment m = {i,sum,frontHour,own,placed,grew,unsure,best,days,0};
        if (frontHour>=600) m.reasons |= useMask;
        // 看清了至少两成去向，且一半以上在自己的文件夹里
        if (placed>=sum*0.2 && own>=placed*0.5) m.reasons |= ownMask;
        if (days>=3 && best>0 && sum<=best*1.5) m.reasons |= beforeMask;
        fresh = 0;
        settled = i;
        if (m.reasons & mask) continue;
        quietUntil = i+360;
        ask(m);
    }
}
static BOOL isSystem(NSString *name) { return [name hasPrefix:@"系统进程"]; }

// 窗口里最多写过多少。从没到过限额的来源不用重放，小结能快很多。
static double peak(Timeline *line, Track *one, int window) {
    double sum = 0, best = 0;
    for (NSInteger i=0;one->wrote && i<(NSInteger)line.minutes;i++) {
        if (!line->skip[i]) sum += one->wrote[i];
        if (i>=window && !line->skip[i-window]) sum -= one->wrote[i-window];
        best = MAX(best,sum);
    }
    return best;
}
static NSUInteger asks(Timeline *line, int window, double limit, int mask) {
    __block NSUInteger n = 0;
    for (Track *one in line.tracks.allValues) if (!isSystem(one.name) && one.total>=limit) @autoreleasepool {
        NSNumber *known = one.peaks[@(window)];
        if (!known) one.peaks[@(window)] = known = @(peak(line,one,window));
        if (known.doubleValue<limit) continue;
        replay(line,one,window,limit,mask,^(Moment m){ n++; }); }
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
    if (line.faults) [out appendFormat:@"，记录过程出错 %.0f 次",line.faults];
    if (badLines) [out appendFormat:@"，跳过 %lu 行损坏的记录",(unsigned long)badLines];
    [out appendFormat:@"\n内置 SSD 共写入 %@，能看到的进程写入 %@，交换空间写出 %@\n",sizeText(line.disk),sizeText(line.seen),sizeText(line.swap)];

    NSArray<Track *> *ranked = [line.tracks.allValues sortedArrayUsingComparator:^NSComparisonResult(Track *a, Track *b) {
        return a.total==b.total ? [a.name compare:b.name] : a.total<b.total ? NSOrderedDescending : NSOrderedAscending;
    }];
    double placed = 0, wrote = 0;
    for (Track *one in ranked) for (NSUInteger i=0;one->wrote && i<line.minutes;i++) {
        wrote += one->wrote[i];
        placed += MIN(one->placed[i],one->wrote[i]);
    }
    [out appendFormat:@"看清去向的写入约占 %@（原地改写看不出写了多少，不算在内），认不出是谁写的文件共 %@，来不及看的文件改动至少 %.0f 个\n",percent(placed,wrote),sizeText(line.loose),line.missed];

    [out appendString:@"\n一、每套规则会问你几次（不含系统进程；问过之后停下来满 6 小时，再超过才另算一次）\n"];
    [out appendString:@"超过多少\t只看多少\t加上在用\t加上自己的文件夹\t加上以前也这样\t三条都加\n"];
    for (NSNumber *window in @[@10,@60]) for (NSNumber *gb in @[@0.5,@1,@2,@5,@10]) {
        double limit = gb.doubleValue*GB;
        int w = window.intValue;
        [out appendFormat:@"%@ %g GB\t%lu\t%lu\t%lu\t%lu\t%lu\n",w==60 ? @"1 小时" : @"10 分钟",gb.doubleValue,
            (unsigned long)asks(line,w,limit,0),(unsigned long)asks(line,w,limit,useMask),(unsigned long)asks(line,w,limit,ownMask),
            (unsigned long)asks(line,w,limit,beforeMask),(unsigned long)asks(line,w,limit,useMask|ownMask|beforeMask)];
    }
    [out appendString:@"“以前也这样”要先记满 3 天才会起作用，每天记录超过 6 小时才算一天。\n"];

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

    [out appendString:@"\n三、反复改写同一个文件（每 5 秒最多看到一次）\n"];
    BOOL any = NO;
    for (Track *one in ranked) {
        if (one.loopTimes<20 || one.loopSize*one.loopTimes<100*MB) continue;
        any = YES;
        [out appendFormat:@"%@\t%d 分钟里看到改写 %d 次\t文件最大 %@\n",one.name,one.loopMinutes,one.loopTimes,sizeText(one.loopSize)];
    }
    if (!any) [out appendString:@"没有\n"];

    [out appendString:@"\n四、写入最多的来源\n"];
    for (NSUInteger i=0;i<MIN(ranked.count,15);i++) [out appendFormat:@"%@\t%@\n",ranked[i].name,sizeText(ranked[i].total)];

    [out appendString:@"\n五、按小时明细（只列写入超过 50 MB 的小时；依次是写入、前台分钟、自己的文件夹、看清去向、净增、拿不准、换掉，除分钟外单位都是 MB）\n"];
    NSUInteger lines = 0;
    NSTimeInterval offset = [NSTimeZone.localTimeZone secondsFromGMTForDate:[NSDate dateWithTimeIntervalSince1970:line.start]];
    for (Track *one in ranked) {
        if (!one->wrote) break;                    // 按总量排过，后面的更少
        NSInteger i = -(NSInteger)(((long long)(line.start+offset)%3600)/60);
        for (;i<(NSInteger)line.minutes && lines<400;i+=60) {
            double v[7] = {0};
            float *from[7] = {one->wrote,one->front,one->own,one->placed,one->grew,one->unsure,one->replaced};
            for (NSInteger j=MAX(0,i);j<MIN(i+60,(NSInteger)line.minutes);j++) for (int k=0;k<7;k++) v[k] += from[k][j];
            if (v[0]<50*MB) continue;
            [out appendFormat:@"%@\t%@\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\n",when(line.start+i*60,@"MM-dd HH"),one.name,v[0]/MB,v[1]/60,
                v[2]/MB,v[3]/MB,v[4]/MB,v[5]/MB,v[6]/MB];
            lines++;
        }
    }
    if (!lines) [out appendString:@"没有超过 50 MB 的小时\n"];
    if (lines>=400) [out appendString:@"明细太长，写入较少的来源没有列完\n"];
    return out;
}
