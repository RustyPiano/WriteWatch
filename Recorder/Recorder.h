#import <Foundation/Foundation.h>
#include <sys/types.h>

// 记录版只采样和记账，不提醒。纯逻辑（计数、文件、分钟、小结）与系统读取分开，便于测试。

#pragma mark 进程计数

typedef struct { int pid; uint64_t start, bytes; } ProcessCounter;

// 由累计计数得出每个进程的增量，处理进程退出、编号复用和新启动的进程。
@interface CounterBook : NSObject
- (NSDictionary<NSNumber *, NSNumber *> *)update:(const ProcessCounter *)list count:(NSUInteger)count tick:(uint64_t)tick;
// 两次 update 之间单独读了一个进程，或进程退出时补上最后一段，返回增量。
- (uint64_t)peek:(ProcessCounter)now;
@end

#pragma mark 文件

typedef struct {
    uint32_t device;
    ino_t inode;
    int64_t size;
    double modified, born;
} FileFact;

// 写到了哪一类位置。只分类，不保留路径。
NSString *placeForPath(NSString *path, NSString *home);
BOOL placeIsOwn(NSString *place);
// 读取文件属性会不会触发系统的隐私询问。会的话只记有改动，不去读。
BOOL placeIsSafeToRead(NSString *place);
// 同一个 App 的文件通常共用的上级目录，用来推断文件归属。
NSString *folderForPath(NSString *path, NSString *home);

// 一个文件是谁写的。改名后仍是同一个对象。
@interface FileOwner : NSObject
@property NSString *writer;
@end

@interface FileEffect : NSObject
@property NSString *place, *source, *mark;
@property unichar how;        // o 打开的文件，f 这个文件之前就是它写的，d 同目录，n 目录名对应，s 当时唯一的大写入者，? 未知
@property int64_t growth;     // 占用变化，可为负
@property int64_t replaced;   // 整个换掉的旧内容
@property int64_t unsure;     // 算进了 growth，但可能只是替换了没见过的旧文件
@property int64_t size;
@property int64_t written;    // 看得见的写入量。原地改写看不出写了多少，记 0
@property FileOwner *file;
@property BOOL settled;       // 只是改名或删除，没有新写入，直接沿用原来的来源
@property BOOL again;         // 整个换掉，或改了内容但没有变大
@end

typedef BOOL (^FileProbe)(NSString *path, FileFact *fact);

@interface FileLedger : NSObject
- (instancetype)initWithTime:(double)time salt:(uint64_t)salt probe:(FileProbe)probe;
// 收到改动通知的文件，由 probe 读取现状。
- (NSArray<FileEffect *> *)changed:(NSDictionary<NSString *, NSNumber *> *)renamedByPath time:(double)time;
// 扫描到正被打开写入的文件，属性随扫描结果而来。
- (FileEffect *)open:(NSString *)path fact:(FileFact)fact time:(double)time;
- (void)writer:(NSString *)source of:(NSString *)path;
@property (readonly) NSUInteger count;
@property NSUInteger capacity;
// changed: 返回的效果按路径对应，供调用方补上归属。
@property (readonly) NSArray<NSString *> *lastPaths;
@end

#pragma mark 分钟

@interface Tick : NSObject
@property double wall, elapsed, awake;             // 墙上时间；本次间隔；其中没有休眠的部分
@property BOOL first;
@property NSDictionary<NSString *, NSNumber *> *writes;
@property NSDictionary<NSString *, NSString *> *via;
@property NSNumber *disk, *swapOut, *freeSpace;
@property NSString *front;                          // 前台 App
@property BOOL active;                              // 最近两分钟有键盘或鼠标操作
@property NSArray<FileEffect *> *files;
@property NSUInteger faults;                        // 记录过程自己出错的次数
@property NSUInteger skipped;                       // 文件太多，来不及看的数量
@end

@interface MinuteBook : NSObject
- (NSArray<NSDictionary *> *)add:(Tick *)tick;
- (NSArray<NSDictionary *> *)flush;
@end

#pragma mark 存储

@interface RecordStore : NSObject
- (instancetype)initWithFolder:(NSString *)folder;
@property (readonly) NSString *folder;
@property (readonly) NSString *problem;             // 最近一次写入失败的原因
@property NSUInteger keepDays;
- (BOOL)append:(NSArray<NSDictionary *> *)rows;
- (NSArray<NSDictionary *> *)rowsSkippingBad:(NSUInteger *)bad;
@end

#pragma mark 小结

NSString *reportText(NSArray<NSDictionary *> *rows, NSUInteger badLines);
// 供测试直接核对。mask：1 正在用，2 自己的文件夹，4 以前也这样。
NSUInteger askCount(NSArray<NSDictionary *> *rows, int windowMinutes, double limit, int mask);

#pragma mark 运行

@interface Engine : NSObject
- (instancetype)initWithStore:(RecordStore *)store salt:(uint64_t)salt watching:(NSArray<NSString *> *)folders;
- (void)start;
- (void)stop;                                       // 同步写完再返回
- (void)save;
@property (copy) NSString *front;                   // 由主线程更新
@property (readonly) double todayBytes, ownBytes;
@property (readonly) BOOL filesWatched;
@end
double idleSeconds(void);
