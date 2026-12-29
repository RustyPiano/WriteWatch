#import "../Recorder/Recorder.h"
#import "../Monitor.h"
#include <sys/stat.h>

static int checks;
#define check(...) do { checks++; if (!(__VA_ARGS__)) { fprintf(stderr,"%s:%d %s\n",__FILE__,__LINE__,#__VA_ARGS__); exit(1); } } while (0)

static void testCounters(void) {
    CounterBook *book = [CounterBook new];
    ProcessCounter a[] = {{10,100,5000},{11,100,0}};
    check(![book update:a count:2 tick:1000].count);                       // 第一次只取基线
    ProcessCounter b[] = {{10,100,8000},{11,100,0},{12,1500,700},{13,900,9000}};
    NSDictionary *d = [book update:b count:4 tick:2000];
    check([d[@10] longLongValue]==3000 && !d[@11] && [d[@12] longLongValue]==700);
    check(!d[@13]);                                                        // 旧进程刚变得可读，不算突发
    ProcessCounter reused[] = {{10,2500,400},{13,900,9500}};
    d = [book update:reused count:2 tick:3000];
    check([d[@10] longLongValue]==400 && [d[@13] longLongValue]==500);     // 编号复用
    ProcessCounter lower[] = {{13,900,100}};
    check(![book update:lower count:1 tick:4000].count);
    ProcessCounter back[] = {{13,900,9600}};
    check([[book update:back count:1 tick:5000][@13] longLongValue]==100); // 回升时不重复计算
    check([book peek:(ProcessCounter){13,900,9900}]==300);
    check([book peek:(ProcessCounter){13,900,9900}]==0);
    ProcessCounter zombie[] = {{13,900,9900}};
    check(![book update:zombie count:1 tick:6000].count);                  // 退出补过的部分不再算
    check([book peek:(ProcessCounter){14,5999,99999}]==0 && [book peek:(ProcessCounter){77,1,5}]==0);
    check([book peek:(ProcessCounter){78,6500,5}]==5);   // 两次之间启动的
    ProcessCounter later[] = {{13,900,9900},{78,6500,25}};
    check([[book update:later count:2 tick:7000][@78] longLongValue]==20);
}

static NSMutableDictionary<NSString *, NSArray *> *disk;
static FileLedger *ledger(double time) {
    disk = [NSMutableDictionary dictionary];
    return [[FileLedger alloc] initWithTime:time salt:7 probe:^BOOL(NSString *path, FileFact *fact) {
        check(placeIsSafeToRead(placeForPath(path,NSHomeDirectory())));    // 绝不去读受隐私保护的位置
        NSArray *f = disk[path];
        if (!f) return NO;
        *fact = (FileFact){f.count>4 ? [f[4] unsignedIntValue] : 1,[f[0] unsignedLongLongValue],[f[1] longLongValue],[f[2] doubleValue],[f[3] doubleValue]};
        return YES;
    }];
}
static FileEffect *one(FileLedger *l, NSDictionary *paths) {
    NSArray *all = [l changed:paths time:0];
    check(all.count<=1 && all.count==l.lastPaths.count);
    return all.firstObject;
}
static void testFiles(void) {
    NSString *base = [NSHomeDirectory() stringByAppendingString:@"/Library/Application Support/Notes/"];
    NSString *file = [base stringByAppendingString:@"library.json"], *temp = [base stringByAppendingString:@"library.tmp"];
    FileLedger *l = ledger(1000);
    // 早就有的文件只取基线，之后按变化算
    disk[file] = @[@1,@50,@900,@500];
    FileEffect *e = one(l,@{file:@NO});
    check(e.growth==0 && !e.unsure && !e.again);
    disk[file] = @[@1,@80,@1001,@500];
    e = one(l,@{file:@NO});
    check(e.growth==30 && e.written==30 && !e.again);                      // 接着往后写，不是改写
    check(!one(l,@{file:@NO}));                                            // 没变就没有效果
    disk[file] = @[@1,@80,@1002,@500];
    e = one(l,@{file:@NO});
    check(e.growth==0 && e.again && e.size==80 && !e.written);                           // 原地改写
    // 新文件替换：先写临时文件，再改名盖上去
    disk[temp] = @[@2,@80,@1003,@1003];
    e = one(l,@{temp:@NO});
    check(e.growth==80 && e.written==80 && !e.settled);
    [l writer:@"甲" of:temp];
    [disk removeObjectForKey:temp];
    disk[file] = @[@2,@80,@1003,@1003];
    NSArray *both = [l changed:@{temp:@YES,file:@YES} time:0];
    check(both.count==1);
    e = both.firstObject;
    check(e.growth==-80 && e.replaced==80 && !e.unsure && e.again && !e.written);
    check(e.settled && [e.file.writer isEqual:@"甲"]);                          // 改名不是新写入，沿用原来的来源        // 合计净增 0
    // 一次通知里就换完了，看不到临时文件
    disk[file] = @[@3,@90,@1004,@1004];
    both = [l changed:@{temp:@YES,file:@YES} time:0];
    check(both.count==1);
    e = both.firstObject;
    check(e.growth==10 && e.replaced==80 && !e.unsure && e.written==90 && !e.settled && [e.file.writer isEqual:@"甲"]);
    [disk removeObjectForKey:file];
    e = one(l,@{file:@NO});
    check(e.growth==-90 && e.settled);

    // 没见过的文件被替换：分不清是新建还是覆盖，要标出来
    l = ledger(1000);
    disk[file] = @[@5,@70,@1001,@1001];
    e = one(l,@{file:@YES});
    check(e.growth==70 && e.unsure==70);
    l = ledger(1000);
    disk[temp] = @[@6,@70,@1001,@1001];
    check(one(l,@{temp:@NO}).growth==70);
    [disk removeObjectForKey:temp];
    disk[file] = @[@6,@70,@1001,@1001];
    e = one(l,@{temp:@YES,file:@YES});
    check(e.growth==0 && e.unsure==70);
    // 硬链接不是新写入
    NSString *link = [base stringByAppendingString:@"copy.json"];
    disk[link] = disk[file];
    check(one(l,@{link:@NO}).growth==0);
    // 别的盘上编号碰巧相同的文件，是另一个文件
    NSString *other = [base stringByAppendingString:@"other.json"];
    disk[other] = @[@6,@33,@1006,@1006,@2];
    e = one(l,@{other:@NO});
    check(e.growth==33 && e.written==33);
    // 从临时目录挪过来，算作写到了这里
    l = ledger(1000);
    NSString *staged = @"/private/tmp/staged";
    disk[staged] = @[@8,@60,@1001,@1001];
    check(one(l,@{staged:@NO}).growth==60);
    [disk removeObjectForKey:staged];
    disk[file] = @[@8,@60,@1001,@1001];
    e = one(l,@{staged:@YES,file:@YES});
    check(e.growth==0 && e.written==60);

    // 受保护的位置：只记有改动，不读取；从打开的文件得到大小
    NSString *own = [NSHomeDirectory() stringByAppendingString:@"/Downloads/a.zip.part"];
    NSString *final = [NSHomeDirectory() stringByAppendingString:@"/Downloads/a.zip"];
    e = one(l,@{own:@NO});
    check(e.growth==0 && [e.place isEqual:@"downloads"]);
    check([l open:own fact:(FileFact){1,9,500,1005,1004} time:0].growth==500);
    check([l open:own fact:(FileFact){1,9,900,1006,1004} time:0].growth==400);
    check(![l open:own fact:(FileFact){1,9,900,1006,1004} time:0]);
    e = [l open:final fact:(FileFact){1,9,900,1006,1004} time:0];
    check(e.growth==0);                                                    // 改名后不重复算

    // 容量到顶后重新取基线，旧文件不会被当成新的
    l = ledger(1000);
    l.capacity = 2;
    for (int i=0;i<3;i++) {
        NSString *path = [base stringByAppendingFormat:@"%d",i];
        disk[path] = @[@(100+i),@10,@2000,@2000];
        [l changed:@{path:@NO} time:3000];
    }
    check(l.count<=2);
    NSString *first = [base stringByAppendingString:@"0"];
    disk[first] = @[@100,@12,@3001,@2000];
    check(one(l,@{first:@NO}).growth==0);
}

static void testPlaces(void) {
    NSString *h = @"/Users/me";
    NSDictionary *cases = @{@"/Users/me/Downloads/a.dmg":@"downloads",@"/Users/me/Library/Caches/x/y":@"cache",@"/Users/me/Library/Containers/a/Data/b":@"container",
        @"/Users/me/Library/Mobile Documents/com~apple~CloudDocs/a":@"cloud",@"/Users/me/Projects/a/node_modules/b/c.js":@"build",@"/Users/me/Projects/a/main.m":@"home",
        @"/Users/me/Documents/app/build/x.o":@"ownbuild",@"/Users/me/.npm/x/y":@"hidden",@"/private/var/folders/a/b/T/c":@"temp",@"/private/tmp/x":@"temp",
        @"/Volumes/Disk/a":@"external",@"/Users/meow/Downloads/a":@"system",@"/Library/Logs/a":@"logs",@"/private/var/vm/swapfile0":@"swap",@"/Users/me/build":@"home",
        @"/Users/me/Library/Developer/Xcode/DerivedData/a":@"build",@"/Users/me/Library/Preferences/a.plist":@"library",
        @"/Users/me/Library/Application Support/AddressBook/a":@"library",@"/Users/me/Library/Application Support/Notes/a":@"support",@"/Users/me/.Trash/a":@"trash"};
    for (NSString *path in cases) if (![placeForPath(path,h) isEqual:cases[path]]) { fprintf(stderr,"%s -> %s\n",path.UTF8String,placeForPath(path,h).UTF8String); exit(1); }
    checks += (int)cases.count;
    for (NSString *place in @[@"downloads",@"documents",@"desktop",@"cloud",@"container",@"pictures",@"music",@"movies",@"external",@"ownbuild",@"library",@"trash"]) check(!placeIsSafeToRead(place));
    check(!placeIsOwn(@"build") && !placeIsOwn(@"ownbuild") && !placeIsOwn(@"cache") && placeIsOwn(@"home"));
    check([folderForPath(@"/Users/me/Library/Caches/com.a/b/c/d",h) isEqual:@"/Users/me/Library/Caches/com.a"]);
    check([folderForPath(@"/private/tmp/a/b",h) isEqual:@"/private/tmp/a"]);
}

static Tick *tick(double wall, NSDictionary *writes) {
    Tick *t = [Tick new];
    t.wall = wall;
    t.elapsed = t.awake = 5;
    t.writes = writes;
    t.disk = @1000;
    return t;
}
static void testMinutes(void) {
    MinuteBook *book = [MinuteBook new];
    Tick *t = tick(600,@{@"A":@(5*MB)});
    t.first = YES; t.elapsed = t.awake = 0;
    check(![book add:t].count);
    for (int i=1;i<12;i++) {
        t = tick(600+i*5,@{@"A":@(MB),@"small":@100});
        t.front = @"A"; t.active = i%2; t.via = @{@"A":@"终端"};
        FileEffect *e = [FileEffect new];
        e.place = @"cache"; e.source = @"A"; e.how = 'o'; e.growth = 1000; e.replaced = 10; e.written = 1010; e.mark = @"m"; e.size = 77; e.again = YES;
        t.files = @[e];
        check(![book add:t].count);
    }
    NSArray *rows = [book add:tick(661,@{})];
    check(rows.count==1);
    NSDictionary *row = rows[0], *a = row[@"apps"][@"A"];
    check([NSJSONSerialization isValidJSONObject:row]);
    check([row[@"t"] intValue]==600 && [row[@"s"] intValue]==55 && [a[@"w"] doubleValue]==16*MB && [row[@"rest"] intValue]==1100);
    check([row[@"front"][@"A"] intValue]==30 && [a[@"via"] isEqual:@"终端"] && [a[@"grow"] intValue]==11000);
    check([a[@"to"][@"cache"][0] intValue]==11110 && [a[@"to"][@"cache"][1] intValue]==11 && [a[@"loop"][1] intValue]==11 && !row[@"wake"]);
    // 休眠两小时后醒来：写入另记，并进入 90 秒观察
    t = tick(661+7200,@{@"A":@(900*MB)});
    t.elapsed = 7200; t.awake = 4;
    rows = [book add:t];
    row = [book flush][0];
    check([row[@"late"][@"A"] doubleValue]==900*MB && !row[@"apps"] && [row[@"gap"] intValue]==7200 && row[@"wake"]);
    check(![book flush].count);
    // 就算系统时间被往回拨，90 秒后也会恢复正常
    for (int i=1;i<=17;i++) [book add:tick(600,@{})];
    check([book flush][0][@"wake"]);
    [book add:tick(600,@{})];
    check(![book flush][0][@"wake"]);
}

static void testStore(void) {
    NSString *folder = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    RecordStore *store = [[RecordStore alloc] initWithFolder:folder];
    double day1 = 1767000000, day2 = day1+2*86400;
    check([store append:@[@{@"t":@(day1)},@{@"t":@(day2)}]] && !store.problem);
    NSUInteger bad = 0;
    check([store rowsSkippingBad:&bad].count==2 && !bad);
    NSArray *files = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil] sortedArrayUsingSelector:@selector(compare:)];
    check(files.count==2);
    NSString *last = [folder stringByAppendingPathComponent:files[1]];
    struct stat info;
    check(!stat(last.fileSystemRepresentation,&info) && (info.st_mode&0777)==0600 && !stat(folder.fileSystemRepresentation,&info) && (info.st_mode&0777)==0700);
    // 断电留下半行：只丢那一行，后面照常
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:last];
    [handle seekToEndOfFile];
    [handle writeData:[@"{\"t\":17670" dataUsingEncoding:NSUTF8StringEncoding]];
    [handle closeFile];
    check([store append:@[@{@"t":@(day2+60)}]]);
    bad = 0;
    NSArray *rows = [store rowsSkippingBad:&bad];
    check(rows.count==3 && bad==1 && [rows.lastObject[@"t"] doubleValue]==day2+60);
    // 写不进去时留在内存，恢复后补上，不重复
    check(!chmod(folder.fileSystemRepresentation,0500));
    double day3 = day2+3*86400;
    if (geteuid()) {
        check(![store append:@[@{@"t":@(day3)}]] && store.problem);
        check([store rowsSkippingBad:NULL].count==4);
    }
    chmod(folder.fileSystemRepresentation,0700);
    check([store append:geteuid() ? @[] : @[@{@"t":@(day3)}]] && !store.problem);
    check([[[RecordStore alloc] initWithFolder:folder] rowsSkippingBad:NULL].count==4);
    // 只留最近几天，也不碰别的文件
    [@"mine" writeToFile:[folder stringByAppendingPathComponent:@"note.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    store.keepDays = 2;
    check([store append:@[@{@"t":@(day3+4*86400)}]]);
    files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil];
    check(files.count==3 && [files containsObject:@"note.txt"]);
    [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
}

static NSDictionary *minuteRow(double t, NSString *name, double w, NSDictionary *extra, NSDictionary *front) {
    NSMutableDictionary *app = [@{@"w":@(w)} mutableCopy];
    [app addEntriesFromDictionary:extra ?: @{}];
    NSMutableDictionary *row = [@{@"t":@(t),@"s":@60,@"disk":@(w*1.1)} mutableCopy];
    if (w) row[@"apps"] = @{name:app};
    if (front) row[@"front"] = front;
    return row;
}
static void testReport(void) {
    double start = 1767000000;
    start -= fmod(start+NSTimeZone.localTimeZone.secondsFromGMT,86400);
    start -= fmod(start,60);
    NSMutableArray *rows = [NSMutableArray array];
    // 五天。甲：每天 10 点写 3 GB。乙：第五天 15 点在后台写 6 GB 缓存。丙：第五天 16 点写 6 GB 到影片。丁：你正在用。
    NSString *a = @"应用 · 甲", *b = @"应用 · 乙", *c = @"应用 · 丙", *d = @"其他进程 · 丁", *sys = @"系统进程 · 戊";
    for (int day=0;day<5;day++) for (int m=0;m<1440;m++) {
        double t = start+day*86400+m*60;
        if (m>=600 && m<630) [rows addObject:minuteRow(t,a,100*MB,nil,nil)];
        else if (day==4 && m>=900 && m<930) [rows addObject:minuteRow(t,b,200*MB,@{@"to":@{@"cache":@[@(200*MB),@3]},@"grow":@(200*MB)},nil)];
        else if (day==4 && m>=960 && m<990) [rows addObject:minuteRow(t,c,200*MB,@{@"to":@{@"movies":@[@(150*MB),@1]}},nil)];
        else if (day==4 && m>=1020 && m<1080) [rows addObject:minuteRow(t,d,100*MB,@{@"via":@"应用 · 终端"},@{@"应用 · 终端":@30})];
        else if (day==4 && m>=1100 && m<1130) [rows addObject:minuteRow(t,sys,200*MB,nil,nil)];
        else [rows addObject:minuteRow(t,a,0,nil,nil)];
    }
    check(askCount(rows,60,2*GB,0)==8);                  // 甲五次，乙丙丁各一次，系统进程不算
    check(askCount(rows,60,2*GB,2)==7);                  // 丙写进了影片
    check(askCount(rows,60,2*GB,4)==6);                  // 甲从第四天起算“以前也这样”
    check(askCount(rows,60,2*GB,1)==7);                  // 丁：终端在前台
    check(askCount(rows,60,2*GB,7)==4);                  // 甲三次，乙一次
    check(askCount(rows,60,20*GB,0)==0 && askCount(rows,10,1.5*GB,0)==2);
    NSString *text = reportText(rows,2);
    check([text containsString:@"跳过 2 行"] && [text containsString:@"1 小时 2 GB\t8\t7\t7\t6\t4\n"] && [text containsString:@"应用 · 乙"]);
    NSMutableDictionary *strange = [rows[0] mutableCopy];
    strange[@"loose"] = @{@"cache":@[@(300*MB),@2],@"x":@3};
    check([reportText([@[strange] arrayByAddingObjectsFromArray:rows],0) containsString:@"认不出是谁写的文件共 300.0 MB"]);
    check([reportText(@[],0) containsString:@"还没有足够的记录"]);
    // 写完时你正在用，之后停下不写了：窗口滑过去也不能再问
    [rows removeAllObjects];
    for (int m=0;m<200;m++) [rows addObject:minuteRow(start+m*60,b,m==12 ? GB : 0,nil,m<12 ? @{b:@60} : nil)];
    check(askCount(rows,60,0.5*GB,0)==1 && askCount(rows,60,0.5*GB,1)==0);
    // 你离开后它还在接着写，要问
    for (int m=200;m<400;m++) [rows addObject:minuteRow(start+m*60,b,50*MB,nil,m<215 ? @{b:@60} : nil)];
    check(askCount(rows,60,0.5*GB,1)==1);
    // 唤醒那几分钟的去向不参与判断
    [rows removeAllObjects];
    for (int m=0;m<100;m++) {
        NSMutableDictionary *row = [minuteRow(start+m*60,b,m==5 ? 2*GB : m==20 ? GB : 0,@{@"to":@{m==5 ? @"movies" : @"cache":@[@(m==5 ? 2*GB : GB),@1]}},nil) mutableCopy];
        if (m==5) row[@"wake"] = @1;
        [rows addObject:row];
    }
    check(askCount(rows,60,0.5*GB,2)==1);
    // 头一天只记了十分钟，不算一天
    [rows removeAllObjects];
    for (int m=1430;m<1440*4;m++) [rows addObject:minuteRow(start+m*60,a,m%1440==720 ? 3*GB : 0,nil,nil)];
    check(askCount(rows,60,2*GB,4)==3);
    // 深夜跨过零点的一次大量写入，不能拿自己当先例
    [rows removeAllObjects];
    for (int m=0;m<1440*5;m++) [rows addObject:minuteRow(start+m*60,b,m>=1440*4-40 && m<1440*4+40 ? 100*MB : 0,nil,nil)];
    check(askCount(rows,60,5*GB,4)==1);
    // 一直不停地写，只算一次
    [rows removeAllObjects];
    for (int m=0;m<1440;m++) [rows addObject:minuteRow(start+m*60,a,57*MB,nil,nil)];
    check(askCount(rows,60,2*GB,0)==1);
    // 刚唤醒的写入不参与短时判断；坏数据和时间倒退不会出错
    NSMutableDictionary *woke = [minuteRow(start+1500*60,b,9*GB,nil,nil) mutableCopy];
    woke[@"wake"] = @1;
    [rows addObject:woke];
    check(askCount(rows,60,2*GB,0)==1);
    [rows addObject:@{@"t":@(start+400*86400),@"apps":@{@"x":@"bad",@"y":@{@"w":@"1",@"to":@[],@"loop":@[@1]}},@"front":@3,@"late":@[]}];
    check(reportText(rows,0).length>0);
}

// 两周、两百个来源，小结要在几秒内出来
static void testLongReport(void) {
    NSMutableArray *rows = [NSMutableArray array];
    for (int m=0;m<14*1440;m++) @autoreleasepool {
        NSMutableDictionary *apps = [NSMutableDictionary dictionary];
        for (int k=0;k<12;k++) apps[[NSString stringWithFormat:@"应用 · %d",(m/7*13+k*17)%200]] = @{@"w":@((k+1)*3*MB),@"to":@{@"cache":@[@(MB),@1]}};
        [rows addObject:@{@"t":@(1767000000+m*60),@"s":@60,@"disk":@(200*MB),@"apps":apps}];
    }
    NSDate *begin = NSDate.date;
    NSString *text = reportText(rows,0);
    double took = -begin.timeIntervalSinceNow;
    printf("两周的小结用了 %.1f 秒，共 %lu 字\n",took,(unsigned long)text.length);
    check(took<60 && text.length<30000);      // 带检查的编译会慢好几倍
}

int main(void) {
    @autoreleasepool {
        testCounters();
        testFiles();
        testPlaces();
        testMinutes();
        testStore();
        testReport();
        testLongReport();
        printf("Recorder tests passed (%d checks)\n",checks);
    }
    return 0;
}
