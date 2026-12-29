// 在真实的 macOS 上跑引擎，制造已知的写入，再核对记录。会写约 800 MB 临时文件，跑完删除。
#import "../Recorder/Recorder.h"
#import "../Monitor.h"
#import <AppKit/AppKit.h>
#include <fcntl.h>
#include <sys/resource.h>
#include <sys/stat.h>

static void writeFile(NSString *path, int megabytes, BOOL append) {
    int fd = open(path.fileSystemRepresentation,O_WRONLY|O_CREAT|(append ? O_APPEND : O_TRUNC),0600);
    NSMutableData *block = [NSMutableData dataWithLength:1000000];
    for (int i=0;i<megabytes;i++) {
        arc4random_buf(block.mutableBytes,block.length);
        if (write(fd,block.bytes,block.length)!=(ssize_t)block.length) { perror("write"); exit(1); }
    }
    fsync(fd);
    close(fd);
}
// 换个名字运行自己，扮演不同寿命的程序：写完后停留若干秒再退出。
static void play(NSString *folder, NSString *name, NSArray<NSString *> *arguments) {
    NSString *path = [folder stringByAppendingPathComponent:name];
    [NSFileManager.defaultManager copyItemAtPath:NSProcessInfo.processInfo.arguments[0] toPath:path error:nil];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = arguments;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) { NSLog(@"%@",error); exit(1); }
    [task waitUntilExit];
}
static double sum(NSArray *rows, NSString *name, NSString *key) {
    double n = 0;
    for (NSDictionary *row in rows) n += [row[@"apps"][name][key] doubleValue];
    return n;
}
static void near(const char *what, double got, double low, double high) {
    static int failed;
    if (!what[0]) exit(failed>0);
    BOOL ok = got>=low && got<=high;
    printf("%s %s: %.0f MB（应在 %.0f 到 %.0f）\n",ok ? "ok  " : "FAIL",what,got/MB,low/MB,high/MB);
    if (!ok) failed++;
}

static double cpu(void) {
    struct rusage u;
    getrusage(RUSAGE_SELF,&u);
    return u.ru_utime.tv_sec+u.ru_stime.tv_sec+(u.ru_utime.tv_usec+u.ru_stime.tv_usec)/1e6;
}
static NSString *tool(NSString *name) { return [@"其他进程 · " stringByAppendingString:name]; }

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        setvbuf(stdout,NULL,_IOLBF,0);
        if (argc==5 && !strcmp(argv[1],"write")) {
            writeFile(@(argv[2]),atoi(argv[3]),NO);
            usleep((useconds_t)(atof(argv[4])*1e6));
            return 0;
        }
        if (argc==4 && !strcmp(argv[1],"replace")) {
            NSString *temp = [@(argv[2]) stringByAppendingString:@".tmp"];
            for (int i=0;i<atoi(argv[3]);i++) {
                writeFile(temp,40,NO);
                rename(temp.fileSystemRepresentation,argv[2]);
                sleep(7);                  // 比采样间隔长，每一次替换都看得到
            }
            return 0;
        }
        NSString *home = NSHomeDirectory();
        NSString *work = [home stringByAppendingPathComponent:@"Library/Caches/RecorderLive"];
        NSString *records = [NSTemporaryDirectory() stringByAppendingPathComponent:@"RecorderLiveRecords"];
        NSString *tools = [NSTemporaryDirectory() stringByAppendingPathComponent:@"RecorderLiveTools"];
        NSFileManager *files = NSFileManager.defaultManager;
        for (NSString *path in @[work,records,tools]) { [files removeItemAtPath:path error:nil]; [files createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]; }
        NSString *old = [work stringByAppendingPathComponent:@"library.json"];
        writeFile(old,40,NO);
        sleep(3);

        RecordStore *store = [[RecordStore alloc] initWithFolder:records];
        Engine *engine = [[Engine alloc] initWithStore:store salt:1 watching:@[home,@"/private/tmp"]];
        [engine start];
        printf("监听文件改动：%s\n",engine.filesWatched ? "是" : "否");
        printf("距上次操作：%.0f 秒（系统另一处读数 %.0f 秒）\n",idleSeconds(),CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState,kCGAnyInputEventType));
        double busy = cpu();
        sleep(12);
        printf("空闲时 CPU：%.2f%%\n",(cpu()-busy)/12*100);
        play(tools,@"writer-long",@[@"write",[work stringByAppendingPathComponent:@"long"],@"200",@"6"]);
        sleep(16);
        play(tools,@"writer-short",@[@"write",[work stringByAppendingPathComponent:@"short"],@"100",@"1.3"]);
        sleep(16);
        for (int i=0;i<3;i++) play(tools,@"writer-instant",@[@"write",[work stringByAppendingFormat:@"/instant%d",i],@"60",@"0"]);
        sleep(16);
        play(tools,@"writer-replace",@[@"replace",old,@"6"]);
        sleep(8);
        [engine stop];

        NSUInteger bad = 0;
        NSArray *rows = [store rowsSkippingBad:&bad];
        for (NSDictionary *row in rows) {
            NSData *json = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nil];
            printf("%.*s\n",(int)MIN(json.length,6000),(const char *)json.bytes);
        }
        printf("%s\n",reportText(rows,bad).UTF8String);
        struct rusage usage;
        getrusage(RUSAGE_SELF,&usage);
        printf("记录期间 CPU 共 %.2f 秒，内存最高 %.0f MB，自己写入 %.0f KB\n",cpu()-busy,usage.ru_maxrss/MB,engine.ownBytes/1000);
        double total = 0;
        BOOL readable = NO;
        for (NSDictionary *row in rows) { total += [row[@"disk"] doubleValue]; readable |= row[@"disk"]!=nil; }
        // 有的虚拟机没有内置 SSD，读不到整盘计数
        if (readable) near("整盘写入",total,700*MB,40*GB);
        else printf("skip 整盘写入：这台机器没有可读的内置 SSD\n");
        near("长时间运行的程序，写入",sum(rows,tool(@"writer-long"),@"w"),190*MB,230*MB);
        near("长时间运行的程序，净增",sum(rows,tool(@"writer-long"),@"grow"),190*MB,230*MB);
        near("一秒多就退出的程序，写入",sum(rows,tool(@"writer-short"),@"w"),90*MB,120*MB);
        near("写完马上退出的程序，写入（可能漏）",sum(rows,tool(@"writer-instant"),@"w"),0,200*MB);
        near("替换保存，写入",sum(rows,tool(@"writer-replace"),@"w"),225*MB,280*MB);
        // 第一次替换时还没见过旧文件，只能算五次
        near("替换保存，换掉旧内容",sum(rows,tool(@"writer-replace"),@"old"),195*MB,205*MB);
        near("替换保存，净增",sum(rows,tool(@"writer-replace"),@"grow"),-5*MB,45*MB);
        near("损坏的行",bad*MB,0,0);
        double faults = 0;
        for (NSDictionary *row in rows) faults += [row[@"fault"] doubleValue];
        near("内部出错",faults*MB,0,0);
        for (NSString *path in @[work,records,tools]) [files removeItemAtPath:path error:nil];
        near("",0,1,2);
    }
}
