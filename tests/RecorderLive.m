// 在真实的 macOS 上跑引擎，制造已知的写入，再核对记录。会写约 700 MB 临时文件，跑完删除。
#import "../Recorder/Recorder.h"
#import "../Monitor.h"
#import <AppKit/AppKit.h>
#include <fcntl.h>
#include <sys/resource.h>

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
static void run(NSString *script) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
    task.arguments = @[@"-c",script];
    [task launchAndReturnError:nil];
    [task waitUntilExit];
}
static double sum(NSArray *rows, NSString *name, NSString *key) {
    double n = 0;
    for (NSDictionary *row in rows) n += [row[@"apps"][name][key] doubleValue];
    return n;
}
static void near(const char *what, double got, double low, double high) {
    BOOL ok = got>=low && got<=high;
    printf("%s %s: %.0f MB（应在 %.0f 到 %.0f）\n",ok ? "ok  " : "FAIL",what,got/MB,low/MB,high/MB);
    static int failed;
    if (!ok) failed++;
    if (!what[0]) exit(failed>1);
}

int main(void) {
    @autoreleasepool {
        setvbuf(stdout,NULL,_IOLBF,0);
        NSString *home = NSHomeDirectory();
        NSString *work = [home stringByAppendingPathComponent:@"Library/Caches/RecorderLive"];
        NSString *records = [NSTemporaryDirectory() stringByAppendingPathComponent:@"RecorderLiveRecords"];
        NSFileManager *files = NSFileManager.defaultManager;
        for (NSString *path in @[work,records]) { [files removeItemAtPath:path error:nil]; [files createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]; }
        NSString *old = [work stringByAppendingPathComponent:@"library.json"], *temp = [work stringByAppendingPathComponent:@"library.tmp"];
        writeFile(old,40,NO);
        sleep(3);

        RecordStore *store = [[RecordStore alloc] initWithFolder:records];
        Engine *engine = [[Engine alloc] initWithStore:store salt:1 watching:@[home,@"/private/tmp"]];
        struct rusage before, after;
        getrusage(RUSAGE_SELF,&before);
        [engine start];
        printf("监听文件改动：%s\n",engine.filesWatched ? "是" : "否");
        sleep(7);

        // 一：dd 写 200 MB，写完停两秒再退出
        run([NSString stringWithFormat:@"dd if=/dev/urandom of='%@/kept' bs=1000000 count=200 2>/dev/null; sleep 2",work]);
        sleep(7);
        // 二：换掉同一个文件六次，每次 40 MB
        for (int i=0;i<6;i++) {
            writeFile(temp,40,NO);
            rename(temp.fileSystemRepresentation,old.fileSystemRepresentation);
            sleep(6);
        }
        // 三：python 写完就退出，两次采样之间结束
        run([NSString stringWithFormat:@"for i in 1 2 3; do head -c 60000000 /dev/urandom > '%@/short'$i; done",work]);
        sleep(8);
        [engine stop];
        getrusage(RUSAGE_SELF,&after);

        NSUInteger bad = 0;
        NSArray *rows = [store rowsSkippingBad:&bad];
        for (NSDictionary *row in rows) {
            NSData *json = [NSJSONSerialization dataWithJSONObject:row options:NSJSONWritingSortedKeys error:nil];
            printf("%.*s\n",(int)MIN(json.length,1500),(const char *)json.bytes);
        }
        printf("%s\n",reportText(rows,bad).UTF8String);
        double cpu = (after.ru_utime.tv_sec-before.ru_utime.tv_sec)+(after.ru_stime.tv_sec-before.ru_stime.tv_sec);
        printf("CPU 用了 %.1f 秒（含测试自己生成的数据），内存最高 %.0f MB\n",cpu,after.ru_maxrss/MB);
        double total = 0;
        for (NSDictionary *row in rows) total += [row[@"disk"] doubleValue];
        near("整盘写入",total,500*MB,20*GB);
        near("dd 写入",sum(rows,@"其他进程 · dd",@"w"),180*MB,230*MB);
        near("dd 文件净增",sum(rows,@"其他进程 · dd",@"grow"),150*MB,230*MB);
        NSString *me = @"其他进程 · RecorderLive";
        near("替换保存写入",sum(rows,me,@"w"),220*MB,300*MB);
        near("替换保存换掉旧内容",sum(rows,me,@"old"),150*MB,260*MB);
        near("替换保存净增",sum(rows,me,@"grow"),-5*MB,45*MB);
        near("短命进程写入（可能漏）",sum(rows,@"其他进程 · head",@"w"),0,190*MB);
        near("坏行",bad*MB,0,0);
        [files removeItemAtPath:work error:nil];
        near("",0,1,2);
    }
}
