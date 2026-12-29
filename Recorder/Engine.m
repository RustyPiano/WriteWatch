#import "Recorder.h"
#import "../Monitor.h"
#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hidsystem/IOHIDParameter.h>
#import <libproc.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <stdatomic.h>
#include <sys/mount.h>
#include <sys/stat.h>

enum { interval = 5, beatsPerSecond = 4, scanFrom = 256000, probesPerTick = 3000, waitingPaths = 30000, filesPerProcess = 4000, patience = 35, waitingEffects = 6000, pidLimit = 100000 };

static double seconds(clockid_t clock) { return clock_gettime_nsec_np(clock)/1e9; }

static NSString *cleanPath(NSString *path) {
    NSString *data = @"/System/Volumes/Data/";
    return [path hasPrefix:data] ? [path substringFromIndex:data.length-1] : path;
}
// 稀疏文件（如虚拟机磁盘）按实际占用算。其余按长度算，因为刚写入的文件可能还没分配空间。
static int64_t realSize(int64_t size, int64_t blocks) {
    return size>1000000000 && blocks*512<size/2 ? blocks*512 : size;
}
static BOOL readFile(NSString *path, FileFact *fact) {
    struct stat info;
    if (lstat(path.fileSystemRepresentation,&info) || !S_ISREG(info.st_mode)) return NO;
    *fact = (FileFact){(uint32_t)info.st_dev,info.st_ino,realSize(info.st_size,info.st_blocks),
        info.st_mtimespec.tv_sec+info.st_mtimespec.tv_nsec/1e9,info.st_birthtimespec.tv_sec+info.st_birthtimespec.tv_nsec/1e9};
    return YES;
}
static uint64_t swapWritten(void) {
    vm_statistics64_data_t stats;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    static mach_port_t host;
    if (!host) host = mach_host_self();
    if (host_statistics64(host,HOST_VM_INFO64,(host_info64_t)&stats,&count)) return 0;
    return stats.swapouts*vm_kernel_page_size;
}

// 距上次操作键盘或鼠标多久。只读系统的计时，不涉及输入内容，也不需要授权。
double idleSeconds(void) {
    io_registry_entry_t input = IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("IOHIDSystem"));
    if (!input) return INFINITY;
    NSNumber *idle = CFBridgingRelease(IORegistryEntryCreateCFProperty(input,CFSTR(kIOHIDIdleTimeKey),NULL,0));
    IOObjectRelease(input);
    return [idle isKindOfClass:NSNumber.class] ? idle.unsignedLongLongValue/1e9 : INFINITY;
}

@interface Engine ()
@property BOOL filesWatched;
@property double todayBytes, ownBytes;
- (void)changed:(NSArray<NSString *> *)paths flags:(const FSEventStreamEventFlags *)flags;
@end

static void eventsArrived(ConstFSEventStreamRef stream, void *info, size_t count, void *paths,
                          const FSEventStreamEventFlags *flags, const FSEventStreamEventId *ids) {
    [(__bridge Engine *)info changed:(__bridge NSArray *)paths flags:flags];
}

@implementation Engine {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    FSEventStreamRef _stream;
    RecordStore *_store;
    uint64_t _salt;
    NSArray<NSString *> *_folders;
    NSString *_home;
    id<NSObject> _activity;

    CounterBook *_counters;
    MinuteBook *_minutes;
    FileLedger *_files;
    double _wall, _raw, _awake, _saved, _day;
    DiskCounters _disks;
    uint64_t _swap;
    int _pid;

    NSMutableDictionary<NSNumber *, dispatch_source_t> *_exits;      // 写得多的进程，退出时补最后一次读数
    NSMutableDictionary<NSNumber *, NSArray *> *_names;              // 进程编号 → 启动时间、来源、上级 App
    NSMutableDictionary<NSString *, NSNumber *> *_lastWrites;        // 退出进程的最后一段
    NSMutableDictionary<NSString *, NSString *> *_lastVia;
    NSMutableDictionary<NSString *, NSNumber *> *_paths;             // 等待处理的改动：路径 → 是否改名
    NSUInteger _dropped, _faults, _beat;
    uint64_t _swept;
    uint8_t _seen[pidLimit];                                         // 上次细看时已经在的进程编号
    NSMutableDictionary<NSNumber *, NSNumber *> *_hot;               // 刚启动或正在大量写入的进程 → 盯到第几拍
    NSMutableDictionary<NSNumber *, NSNumber *> *_scanned;           // 进程编号 → 上次查看打开文件的时间
    NSMutableDictionary<NSNumber *, NSNumber *> *_unscanned;         // 进程编号 → 上次查看之后又写了多少
    NSMutableArray<FileEffect *> *_effects;
    NSMutableDictionary<NSString *, NSString *> *_folderOwner;
    NSMutableDictionary<NSString *, NSString *> *_appByWord;         // 应用标识或名字 → 来源
    NSMutableArray<NSMutableDictionary *> *_recent;                  // 最近几次采样里还没对上文件的写入
    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *_debts;  // 文件已经看到、计数还没涨上来的部分，和记下的时间
    NSMutableDictionary<NSString *, NSNumber *> *_able;              // 各来源还没对上文件的写入
    double _unspent;
    NSArray<NSArray *> *_pending;                                    // 还没认出是谁写的：效果、路径、发现时间
    NSMutableDictionary<NSString *, NSNumber *> *_arrived;           // 改动通知到达的时间
    NSArray<NSDictionary *> *_ready;                                 // 已满一分钟、还没落盘
}
- (instancetype)initWithStore:(RecordStore *)store salt:(uint64_t)salt watching:(NSArray<NSString *> *)folders {
    if ((self = [super init])) {
        _store = store;
        _salt = salt;
        _folders = folders;
        _home = NSHomeDirectory();
        _pid = getpid();
        _queue = dispatch_queue_create("local.mac.WriteWatch.Recorder",dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_UTILITY,0));
    }
    return self;
}

- (void)start {
    dispatch_sync(_queue,^{
        if (self->_timer) return;
        double now = NSDate.date.timeIntervalSince1970;
        self->_counters = [CounterBook new];
        self->_minutes = [MinuteBook new];
        self->_files = [[FileLedger alloc] initWithTime:now salt:self->_salt probe:^BOOL(NSString *path, FileFact *fact) { return readFile(path,fact); }];
        self->_exits = [NSMutableDictionary dictionary];
        self->_names = [NSMutableDictionary dictionary];
        self->_lastWrites = [NSMutableDictionary dictionary];
        self->_lastVia = [NSMutableDictionary dictionary];
        self->_paths = [NSMutableDictionary dictionary];
        self->_scanned = [NSMutableDictionary dictionary];
        self->_effects = [NSMutableArray array];
        self->_unscanned = [NSMutableDictionary dictionary];
        self->_hot = [NSMutableDictionary dictionary];
        self->_swept = self->_beat = 0;
        self->_folderOwner = [NSMutableDictionary dictionary];
        self->_appByWord = [NSMutableDictionary dictionary];
        self->_recent = [NSMutableArray array];
        self->_debts = [NSMutableDictionary dictionary];
        self->_pending = @[];
        self->_able = [NSMutableDictionary dictionary];
        self->_arrived = [NSMutableDictionary dictionary];
        self->_disks = nil;
        self->_raw = 0;
        self->_saved = seconds(CLOCK_MONOTONIC_RAW);
        // 只防止系统把后台计时器压得太稀，不妨碍休眠。
        self->_activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep reason:@"记录磁盘写入"];
        NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
        [self->_store append:@[@{@"t":@(now),@"start":@1,@"format":@1,
            @"macos":[NSString stringWithFormat:@"%ld.%ld",(long)os.majorVersion,(long)os.minorVersion]}]];
        [self watchFiles];
        [self tick];
        self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,self->_queue);
        dispatch_source_set_timer(self->_timer,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC),NSEC_PER_SEC/beatsPerSecond,50*NSEC_PER_MSEC);
        __weak Engine *weak = self;
        dispatch_source_set_event_handler(self->_timer,^{ @autoreleasepool { [weak beat]; } });
        dispatch_resume(self->_timer);
    });
}
- (void)stop {
    dispatch_sync(_queue,^{
        if (!self->_timer) return;
        dispatch_source_cancel(self->_timer);
        self->_timer = nil;
        if (self->_stream) {
            FSEventStreamStop(self->_stream);
            FSEventStreamInvalidate(self->_stream);
            FSEventStreamRelease(self->_stream);
            self->_stream = NULL;
            self.filesWatched = NO;
        }
        [self tick];
        for (dispatch_source_t exit in self->_exits.allValues) dispatch_source_cancel(exit);
        [self->_exits removeAllObjects];
        if (self->_pending.count) {
            Tick *rest = [Tick new];
            rest.wall = NSDate.date.timeIntervalSince1970;
            NSMutableArray *files = [NSMutableArray array];
            for (NSArray *one in self->_pending) [files addObject:one[0]];
            rest.files = files;
            NSArray *rows = [self->_minutes add:rest];
            self->_ready = [self->_ready ?: @[] arrayByAddingObjectsFromArray:rows];
            self->_pending = @[];
        }
        [self saveNow];
        [NSProcessInfo.processInfo endActivity:self->_activity];
        self->_activity = nil;
    });
}
- (void)save {
    dispatch_sync(_queue,^{ if (self->_timer) [self saveNow]; });
}
- (void)saveNow {
    [_store append:[_ready ?: @[] arrayByAddingObjectsFromArray:[_minutes flush]]];
    _ready = nil;
    _saved = seconds(CLOCK_MONOTONIC_RAW);
}

#pragma mark 来源

- (NSString *)shortName:(int)pid {
    struct proc_bsdshortinfo info;
    if (proc_pidinfo(pid,PROC_PIDT_SHORTBSDINFO,1,&info,sizeof info)!=sizeof info) return @"";
    info.pbsi_comm[MAXCOMLEN-1] = 0;
    return [NSString stringWithUTF8String:info.pbsi_comm] ?: @"";
}
- (NSString *)sourceName:(int)pid {
    NSString *source = processSource(pid);
    // 读不到路径时原函数会带上进程编号，去掉它才能归到一起。
    NSRange tail = [source rangeOfString:@" \\([0-9]+\\)$" options:NSRegularExpressionSearch];
    if (tail.location!=NSNotFound) source = [source substringToIndex:tail.location];
    if ([source hasPrefix:@"进程 "]) {
        // 已经退出、还没被回收的进程只剩一个短名字
        source = [self shortName:pid];
        if (!source.length) source = @"已退出的进程";
    }
    NSString *name = displayName(source);
    if ([source hasSuffix:@".app"]) {
        _appByWord[source.lastPathComponent.stringByDeletingPathExtension.lowercaseString] = name;
        // 放在“下载”、“文稿”或移动硬盘里的 App 不去读，否则系统会弹授权询问
        NSString *place = placeForPath(source,_home);
        if (![place isEqual:@"system"] && !placeIsSafeToRead(place)) return name;
        NSString *identifier = [NSBundle bundleWithPath:source].bundleIdentifier.lowercaseString;
        if (identifier) _appByWord[identifier] = name;
    }
    return name;
}
// 沿父进程往上找启动它的 App，例如终端里跑的编译。
- (NSString *)appAbove:(int)pid {
    for (int depth=0;depth<16;depth++) {
        struct proc_bsdshortinfo info;
        if (proc_pidinfo(pid,PROC_PIDT_SHORTBSDINFO,0,&info,sizeof info)!=sizeof info) return nil;
        pid = info.pbsi_ppid;
        if (pid<=1) return nil;
        NSString *source = processSource(pid);
        if ([source hasSuffix:@".app"]) return displayName(source);
    }
    return nil;
}
- (NSArray *)identity:(ProcessCounter)process {
    NSArray *known = _names[@(process.pid)];
    // 已经退出，或程序文件被更新换掉了，这时读不到路径，沿用之前认出的名字
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (known && [known[0] unsignedLongLongValue]==process.start && proc_pidpath(process.pid,path,sizeof path)<=0) return known;
    NSString *name = [self sourceName:process.pid];
    // 同一个进程可能中途换成别的程序，名字变了就重新认。
    if (known && [known[0] unsignedLongLongValue]==process.start && [known[1] isEqual:name]) return known;
    NSString *above = [name hasPrefix:@"应用 · "] ? nil : [self appAbove:process.pid];
    return _names[@(process.pid)] = above ? @[@(process.start),name,above] : @[@(process.start),name];
}
- (void)watchExit:(ProcessCounter)process {
    NSNumber *key = @(process.pid);
    if (_exits[key] || _exits.count>=600) return;
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC,process.pid,DISPATCH_PROC_EXIT,_queue);
    if (!source) return;
    __weak Engine *weak = self;
    uint64_t start = process.start;
    dispatch_source_set_event_handler(source,^{ [weak exited:key start:start]; });
    _exits[key] = source;
    dispatch_resume(source);
}
// 刚启动时可能还挂着上级（如 zsh）的名字，来不及再认一次就退出了。系统还留着它最后的短名字。
- (NSArray *)lastNameOf:(int)pid start:(uint64_t)start known:(NSArray *)who {
    static mach_timebase_info_data_t base;
    if (!base.denom) mach_timebase_info(&base);
    double age = (double)(mach_absolute_time()-start)*base.numer/base.denom/1e9;
    if (age>3 || [who[1] hasPrefix:@"应用 · "]) return who;
    NSString *name = [self shortName:pid], *known = [who[1] componentsSeparatedByString:@" · "].lastObject;
    if (!name.length || [known hasPrefix:name]) return who;
    NSMutableArray *fixed = [who mutableCopy];
    fixed[1] = displayName(name);
    return fixed;
}
- (void)exited:(NSNumber *)key start:(uint64_t)start {
    struct rusage_info_v2 usage = {0};
    // 退出后到父进程回收之前，系统仍保留最终计数。回收得早就读不到，那一段会漏掉。
    if (!proc_pid_rusage(key.intValue,RUSAGE_INFO_V2,(rusage_info_t *)&usage) && usage.ri_proc_start_abstime==start) {
        uint64_t rest = [_counters peek:(ProcessCounter){key.intValue,start,usage.ri_diskio_byteswritten}];
        NSArray *who = _names[key];
        if (rest && who && [who[0] unsignedLongLongValue]==start) [self count:rest by:[self lastNameOf:key.intValue start:start known:who]];
    }
    dispatch_source_t source = _exits[key];
    if (source) dispatch_source_cancel(source);
    [_exits removeObjectForKey:key];
    [_names removeObjectForKey:key];
}

#pragma mark 文件

- (void)watchFiles {
    if (!_folders.count) return;
    FSEventStreamContext context = {0,(__bridge void *)self,NULL,NULL,NULL};
    _stream = FSEventStreamCreate(NULL,eventsArrived,&context,(__bridge CFArrayRef)_folders,kFSEventStreamEventIdSinceNow,2,
        kFSEventStreamCreateFlagFileEvents|kFSEventStreamCreateFlagUseCFTypes|kFSEventStreamCreateFlagIgnoreSelf);
    if (!_stream) return;
    FSEventStreamSetDispatchQueue(_stream,_queue);
    if (FSEventStreamStart(_stream)) { self.filesWatched = YES; return; }
    FSEventStreamInvalidate(_stream);
    FSEventStreamRelease(_stream);
    _stream = NULL;
}
- (void)changed:(NSArray<NSString *> *)paths flags:(const FSEventStreamEventFlags *)flags {
    NSUInteger i = 0;
    double raw = seconds(CLOCK_MONOTONIC_RAW);
    for (NSString *reported in paths) {
        FSEventStreamEventFlags flag = flags[i++];
        if (flag & (kFSEventStreamEventFlagMustScanSubDirs|kFSEventStreamEventFlagUserDropped|kFSEventStreamEventFlagKernelDropped)) { _dropped++; continue; }
        if (!(flag & kFSEventStreamEventFlagItemIsFile)) continue;
        if (!(flag & (kFSEventStreamEventFlagItemCreated|kFSEventStreamEventFlagItemRemoved|kFSEventStreamEventFlagItemRenamed|kFSEventStreamEventFlagItemModified))) continue;
        NSString *path = cleanPath(reported);
        if (!_paths[path] && _paths.count>=waitingPaths) { _dropped++; continue; }
        BOOL renamed = (flag & kFSEventStreamEventFlagItemRenamed)!=0;
        _paths[path] = @(renamed || _paths[path].boolValue);
        _arrived[path] = @(raw);
    }
}
- (void)scanFilesOf:(int)pid source:(NSString *)source into:(NSMutableArray<FileEffect *> *)effects time:(double)time {
    int size = proc_pidinfo(pid,PROC_PIDLISTFDS,0,NULL,0);
    if (size<=0) return;
    NSMutableData *buffer = [NSMutableData dataWithLength:size+32*sizeof(struct proc_fdinfo)];
    size = proc_pidinfo(pid,PROC_PIDLISTFDS,0,buffer.mutableBytes,(int)buffer.length);
    if (size<=0) return;
    struct proc_fdinfo *list = buffer.mutableBytes;
    int count = MIN(size/(int)sizeof *list,filesPerProcess);
    NSMutableSet *seen = [NSMutableSet set];
    for (int i=0;i<count;i++) {
        if (list[i].proc_fdtype!=PROX_FDTYPE_VNODE) continue;
        struct vnode_fdinfowithpath info;
        if (proc_pidfdinfo(pid,list[i].proc_fd,PROC_PIDFDVNODEPATHINFO,&info,sizeof info)!=sizeof info) continue;
        struct vinfo_stat *file = &info.pvip.vip_vi.vi_stat;
        if (!(info.pfi.fi_openflags & FWRITE) || !S_ISREG(file->vst_mode)) continue;
        info.pvip.vip_path[MAXPATHLEN-1] = 0;
        NSString *path = [NSString stringWithUTF8String:info.pvip.vip_path];
        if (!path.length) continue;
        path = cleanPath(path);
        if ([seen containsObject:path]) continue;
        [seen addObject:path];
        FileFact fact = {file->vst_dev,file->vst_ino,realSize(file->vst_size,file->vst_blocks),
            file->vst_mtime+file->vst_mtimensec/1e9,file->vst_birthtime+file->vst_birthtimensec/1e9};
        FileEffect *effect = [_files open:path fact:fact time:time];
        [self own:folderForPath(path,_home) by:source];
        [_paths removeObjectForKey:path];
        [_arrived removeObjectForKey:path];
        if (!effect) continue;
        effect.source = source;
        effect.how = 'o';
        [_files writer:source of:path];
        [effects addObject:effect];
    }
}
- (void)own:(NSString *)folder by:(NSString *)source {
    if (_folderOwner.count>5000) [_folderOwner removeAllObjects];
    _folderOwner[folder] = source;
}
// 这些写入已经知道去了哪个文件，不再拿去对别的文件。先用掉较早的；不够的部分记账，从它接下来的写入里扣。
- (void)spend:(double)bytes of:(NSString *)source {
    if (bytes<=0) return;
    for (NSMutableDictionary<NSString *, NSNumber *> *writes in _recent) {
        double left = writes[source].doubleValue, used = MIN(bytes,left);
        if (used<=0) continue;
        writes[source] = @(left-used);
        _able[source] = @(_able[source].doubleValue-used);
        _unspent -= used;
        bytes -= used;
    }
    if (bytes>0) _debts[source] = @[@([_debts[source].firstObject doubleValue]+bytes),@(_raw)];
}
- (void)startMatching:(NSDictionary<NSString *, NSNumber *> *)writes {
    NSMutableDictionary<NSString *, NSNumber *> *fresh = [writes mutableCopy];
    for (NSString *name in _debts.allKeys) {
        double debt = [_debts[name][0] doubleValue], paid = MIN(debt,fresh[name].doubleValue);
        if (paid>0) fresh[name] = @(fresh[name].doubleValue-paid);
        if (debt-paid<=0 || _raw-[_debts[name][1] doubleValue]>patience) [_debts removeObjectForKey:name];
        else if (paid>0) _debts[name] = @[@(debt-paid),_debts[name][1]];
    }
    [_recent addObject:fresh];
    if (_recent.count>3) [_recent removeObjectAtIndex:0];
    [_able removeAllObjects];
    _unspent = 0;
    for (NSDictionary<NSString *, NSNumber *> *some in _recent) for (NSString *name in some) {
        _able[name] = @(_able[name].doubleValue+some[name].doubleValue);
        _unspent += some[name].doubleValue;
    }
}
- (BOOL)giveOwner:(FileEffect *)effect path:(NSString *)path {
    NSString *folder = folderForPath(path,_home), *owner = nil, *writer = effect.file.writer;
    // 目录名就是应用标识或名字时最可靠
    if ([folder hasPrefix:[_home stringByAppendingString:@"/Library/"]]) owner = _appByWord[folder.lastPathComponent.lowercaseString];
    effect.how = 'n';
    if (!owner && effect.settled) {
        owner = writer;
        effect.how = 'f';
    } else if (!owner) {
        // 写量不够的来源不可能写出这个文件。先看之前写这个文件的和同目录的老主顾，再看是否只剩一个候选。
        NSString *regular = _folderOwner[folder];
        double bytes = effect.written, least = MAX(1,bytes*0.9);
        if (_able[writer ?: @""].doubleValue>=least) { owner = writer; effect.how = 'f'; }
        else if (_able[regular ?: @""].doubleValue>=least) { owner = regular; effect.how = 'd'; }
        else if (bytes>0) {
            NSUInteger able = 0;
            for (NSString *name in _able) {
                double wrote = _able[name].doubleValue;
                if (wrote<least || (bytes<MB && wrote<_unspent*0.8)) continue;
                owner = name;
                able++;
            }
            if (able!=1) owner = nil;
            effect.how = 's';
        }
    }
    if (!owner) { effect.how = '?'; return NO; }
    effect.source = effect.file.writer = owner;
    if (!effect.settled) [self spend:effect.written of:owner];
    return YES;
}
// 文件长度马上就变，进程的写入计数要等系统真正写盘才涨，最多晚半分钟。认不出来的先等一等再对。
- (void)match:(NSArray<FileEffect *> *)changed paths:(NSArray<NSString *> *)paths arrived:(NSDictionary<NSString *, NSNumber *> *)arrived
          now:(double)raw into:(NSMutableArray<FileEffect *> *)effects {
    NSMutableArray<NSArray *> *still = [NSMutableArray array];
    for (NSArray *one in _pending) {
        if ([self giveOwner:one[0] path:one[1]] || raw-[one[2] doubleValue]>patience) [effects addObject:one[0]];
        else [still addObject:one];
    }
    for (NSUInteger i=0;i<changed.count;i++) {
        double since = arrived[paths[i]].doubleValue;
        // 排队太久的，当时谁在写已经查不到了
        if ([self giveOwner:changed[i] path:paths[i]] || raw-since>patience || still.count>=waitingEffects) [effects addObject:changed[i]];
        else [still addObject:@[changed[i],paths[i],@(since)]];
    }
    _pending = still;
}

#pragma mark 采样

// 每秒看一遍进程计数，尽量赶在短命进程退出前认出它们。
- (void)sweep:(double)wall {
    double raw = seconds(CLOCK_MONOTONIC_RAW);
    uint64_t start = mach_absolute_time();
    int capacity = proc_listallpids(NULL,0)+256;
    NSMutableData *buffer = [NSMutableData dataWithLength:capacity*sizeof(int)];
    int count = MIN(proc_listallpids(buffer.mutableBytes,(int)buffer.length),capacity);
    int *pids = buffer.mutableBytes;
    NSMutableData *readings = [NSMutableData dataWithCapacity:MAX(0,count)*sizeof(ProcessCounter)];
    for (int i=0;i<count;i++) {
        struct rusage_info_v2 usage = {0};
        if (pids[i]<=0 || proc_pid_rusage(pids[i],RUSAGE_INFO_V2,(rusage_info_t *)&usage)) continue;
        ProcessCounter one = {pids[i],usage.ri_proc_start_abstime,usage.ri_diskio_byteswritten};
        [readings appendBytes:&one length:sizeof one];
    }
    memset(_seen,0,sizeof _seen);
    for (int i=0;i<count;i++) if (pids[i]>0 && pids[i]<pidLimit) _seen[pids[i]] = 1;     // 连读不到的也记下，不必反复去试
    const ProcessCounter *list = readings.bytes;
    NSUInteger readable = readings.length/sizeof *list;
    NSDictionary<NSNumber *, NSNumber *> *deltas = [_counters update:list count:readable tick:start];
    NSMutableSet *alive = [NSMutableSet setWithCapacity:readable];
    for (NSUInteger i=0;i<readable;i++) {
        NSNumber *key = @(list[i].pid), *delta = deltas[key];
        [alive addObject:key];
        // 刚启动的进程先盯住，退出时还能补上最后一次读数
        if (_swept && list[i].start>=_swept && !_exits[key]) {
            [self identity:list[i]];
            [self watchExit:list[i]];
            _hot[key] = @(_beat+2*beatsPerSecond);
        }
        if (delta) [self wrote:delta.unsignedLongLongValue process:list[i]];
        // 攒够一定写入量才去看它打开了哪些文件，最多每 5 秒一次
        if (_unscanned[key].unsignedLongLongValue<scanFrom || (_scanned[key] && raw-_scanned[key].doubleValue<interval-0.5)) continue;
        _scanned[key] = @(raw);
        [_unscanned removeObjectForKey:key];
        [self scanFilesOf:list[i].pid source:[self identity:list[i]][1] into:_effects time:wall];
    }
    for (NSNumber *key in _names.allKeys) if (![alive containsObject:key] && !_exits[key]) [_names removeObjectForKey:key];
    for (NSNumber *key in _hot.allKeys) if (_hot[key].unsignedIntegerValue<_beat) [_hot removeObjectForKey:key];
    for (NSMutableDictionary *book in @[_scanned,_unscanned]) for (NSNumber *key in book.allKeys) if (![alive containsObject:key]) [book removeObjectForKey:key];
    _swept = start;
}
- (void)wrote:(uint64_t)bytes process:(ProcessCounter)process {
    NSNumber *key = @(process.pid);
    [self count:bytes by:[self identity:process]];
    if (process.pid==_pid) self.ownBytes += bytes;
    _unscanned[key] = @(_unscanned[key].unsignedLongLongValue+bytes);
    if (bytes<scanFrom) return;
    _hot[key] = @(_beat+2*beatsPerSecond);
    [self watchExit:process];
}
- (void)count:(double)bytes by:(NSArray *)who {
    _lastWrites[who[1]] = @(_lastWrites[who[1]].doubleValue+bytes);
    if (who.count>2) _lastVia[who[1]] = who[2];
}

// 两次细看之间，只读刚启动的和正在大量写入的进程，免得它们一退出就查不到了。
- (void)glance {
    int pids[4096];
    int count = MIN(proc_listallpids(pids,sizeof pids),4096);
    for (int i=0;i<count;i++) {
        if (pids[i]<=0 || pids[i]>=pidLimit) continue;
        BOOL fresh = !_seen[pids[i]];
        if (!fresh && (!_hot.count || _hot[@(pids[i])].unsignedIntegerValue<_beat)) continue;
        NSNumber *key = @(pids[i]);
        struct rusage_info_v2 usage = {0};
        if (proc_pid_rusage(pids[i],RUSAGE_INFO_V2,(rusage_info_t *)&usage)) continue;
        ProcessCounter now = {pids[i],usage.ri_proc_start_abstime,usage.ri_diskio_byteswritten};
        if (fresh) {
            _seen[pids[i]] = 1;
            if (now.start<_swept) continue;
            _hot[key] = @(_beat+2*beatsPerSecond);
            [self watchExit:now];
        }
        uint64_t bytes = [_counters peek:now];
        if (bytes) [self wrote:bytes process:now];
        else if (fresh) [self identity:now];
    }
}
- (void)beat {
    _beat++;
    // 要连跑几天，一次意外不该让记录停掉。次数会写进小结，不会悄悄过去。
    @try {
        if (_beat%(interval*beatsPerSecond)==0) [self tick];
        else if (_beat%beatsPerSecond==0) [self sweep:NSDate.date.timeIntervalSince1970];
        else [self glance];
    } @catch (NSException *problem) {
        _faults++;
        NSLog(@"写入记录内部出错：%@",problem.name);
    }
}
- (void)tick {
    Tick *tick = [Tick new];
    double raw = seconds(CLOCK_MONOTONIC_RAW), awake = seconds(CLOCK_UPTIME_RAW);
    tick.wall = NSDate.date.timeIntervalSince1970;
    tick.first = !_raw;
    tick.elapsed = _raw ? raw-_raw : 0;
    tick.awake = _raw ? awake-_awake : 0;
    _raw = raw;
    _awake = awake;

    [self sweep:tick.wall];
    NSDictionary<NSString *, NSNumber *> *writes = _lastWrites;
    NSDictionary<NSString *, NSString *> *via = _lastVia;
    NSMutableArray<FileEffect *> *effects = _effects;
    _lastWrites = [NSMutableDictionary dictionary];
    _lastVia = [NSMutableDictionary dictionary];
    _effects = [NSMutableArray array];

    [self startMatching:writes];
    for (FileEffect *effect in effects) if (!effect.settled) [self spend:effect.written of:effect.source];

    NSDictionary *batch = _paths;
    if (_paths.count>probesPerTick) {
        NSArray *some = [_paths.allKeys subarrayWithRange:NSMakeRange(0,probesPerTick)];
        batch = [NSDictionary dictionaryWithObjects:[_paths objectsForKeys:some notFoundMarker:@NO] forKeys:some];
        [_paths removeObjectsForKeys:some];
    } else _paths = [NSMutableDictionary dictionary];
    NSDictionary<NSString *, NSNumber *> *arrived = [_arrived copy];
    [_arrived removeObjectsForKeys:batch.allKeys];
    // 看文件时出了意外，也不能丢掉这几秒的写入量
    @try {
        NSArray<FileEffect *> *changed = [_files changed:batch time:tick.wall];
        NSArray<NSString *> *paths = _files.lastPaths;
        [self match:changed paths:paths arrived:arrived now:raw into:effects];
    } @catch (NSException *problem) { _faults++; }

    DiskCounters disks = diskTotals();
    if (_disks && disks.count==_disks.count) {
        double written = 0;
        BOOL comparable = YES;
        for (NSNumber *device in disks) {
            if (!_disks[device] || [disks[device] compare:_disks[device]]==NSOrderedAscending) comparable = NO;
            else written += disks[device].unsignedLongLongValue-_disks[device].unsignedLongLongValue;
        }
        if (comparable) {
            tick.disk = @(written);
            NSDateComponents *today = [NSCalendar.currentCalendar components:NSCalendarUnitDay fromDate:NSDate.date];
            if (today.day!=_day) { _day = today.day; self.todayBytes = 0; }
            self.todayBytes += written;
        }
    }
    if (disks) _disks = disks;
    uint64_t swap = swapWritten();
    if (!tick.first && swap>=_swap) tick.swapOut = @(swap-_swap);
    _swap = swap;
    struct statfs volume;
    if (!statfs(_home.fileSystemRepresentation,&volume)) tick.freeSpace = @((double)volume.f_bavail*volume.f_bsize);

    tick.writes = writes;
    tick.via = via;
    tick.files = effects;
    tick.skipped = _dropped;
    _dropped = 0;
    tick.faults = _faults;
    _faults = 0;
    tick.front = self.front;
    tick.active = idleSeconds()<120;

    NSArray *rows = [_minutes add:tick];
    if (rows.count) [self keep:rows now:raw];
}
// 每 5 分钟写一次盘，自己少写一点。
- (void)keep:(NSArray *)rows now:(double)raw {
    _ready = _ready ? [_ready arrayByAddingObjectsFromArray:rows] : rows;
    if (raw-_saved<295) return;
    [_store append:_ready];
    _ready = nil;
    _saved = raw;
}
@end
