#import "Monitor.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/storage/IOBlockStorageDriver.h>
#import <IOKit/storage/IOStorageDeviceCharacteristics.h>
#import <IOKit/storage/IOStorageProtocolCharacteristics.h>
#import <libproc.h>
#import <mach/mach_time.h>
#import <sys/sysctl.h>

static NSDictionary *property(io_registry_entry_t entry, CFStringRef key) {
    return CFBridgingRelease(IORegistryEntryCreateCFProperty(entry, key, NULL, 0));
}

static BOOL isInternalSSD(io_registry_entry_t driver) {
    io_registry_entry_t device;
    if (IORegistryEntryGetParentEntry(driver, kIOServicePlane, &device) != KERN_SUCCESS) return NO;
    NSDictionary *protocol = property(device, CFSTR(kIOPropertyProtocolCharacteristicsKey));
    NSDictionary *characteristics = property(device, CFSTR(kIOPropertyDeviceCharacteristicsKey));
    IOObjectRelease(device);
    return [protocol[@kIOPropertyPhysicalInterconnectLocationKey] isEqual:@kIOPropertyInternalKey]
        && [characteristics[@kIOPropertyMediumTypeKey] isEqual:@kIOPropertyMediumTypeSolidStateKey];
}

static DiskCounters diskTotals(void) {
    io_iterator_t devices;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOBlockStorageDriverClass),
                                     &devices) != KERN_SUCCESS) return nil;
    NSMutableDictionary *totals = [NSMutableDictionary dictionary];
    io_registry_entry_t driver;
    while ((driver = IOIteratorNext(devices))) {
        uint64_t identifier;
        if (isInternalSSD(driver) && IORegistryEntryGetRegistryEntryID(driver, &identifier) == KERN_SUCCESS) {
            NSDictionary *stats = property(driver, CFSTR(kIOBlockStorageDriverStatisticsKey));
            totals[@(identifier)] = stats[@kIOBlockStorageDriverStatisticsBytesWrittenKey];
        }
        IOObjectRelease(driver);
    }
    IOObjectRelease(devices);
    return totals.count ? totals : nil;
}

static NSNumber *swapUsed(void) {
    struct xsw_usage usage = {0};
    size_t length = sizeof usage;
    if (sysctlbyname("vm.swapusage", &usage, &length, NULL, 0)) return nil;
    return @(usage.xsu_used);
}

static NSString *processSource(int pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, path, sizeof path) > 0) {
        NSString *full = [NSString stringWithUTF8String:path];
        NSRange app = [full rangeOfString:@".app/Contents/"];
        if (full && app.location != NSNotFound)
            return [full substringToIndex:app.location+4];
        if (full.length) return full;
    }
    if (proc_name(pid, path, sizeof path)>0) {
        NSString *name = [NSString stringWithUTF8String:path];
        if (name.length) return [NSString stringWithFormat:@"%@ (%d)",name,pid];
    }
    return [NSString stringWithFormat:@"进程 %d",pid];
}

typedef struct { uint64_t start, bytes; } Counter;
@interface Sampler ()
@property NSDictionary<NSNumber *,NSData *> *previous;
@property uint64_t lastTick;
@end

@implementation Sampler
- (Sample *)sample {
    Sample *sample = [Sample new];
    sample.time = currentTime();
    sample.awakeTime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    sample.disks = diskTotals();
    sample.swap = swapUsed();
    NSMutableDictionary *changes = [NSMutableDictionary dictionary];
    NSMutableDictionary *current = [NSMutableDictionary dictionary];
    uint64_t tick = mach_absolute_time();
    int capacity = proc_listallpids(NULL,0) + 256;
    NSMutableData *buffer = [NSMutableData dataWithLength:capacity * sizeof(int)];
    int count = proc_listallpids(buffer.mutableBytes,(int)buffer.length);
    int *pids = buffer.mutableBytes;
    for (int i=0;i<MIN(count,capacity);i++) {
        int pid = pids[i];
        struct rusage_info_v2 usage = {0};
        if (pid<=0 || proc_pid_rusage(pid,RUSAGE_INFO_V2,(rusage_info_t *)&usage)) continue;
        Counter next = {usage.ri_proc_start_abstime,usage.ri_diskio_byteswritten};
        NSNumber *key = @(pid);
        current[key] = [NSData dataWithBytes:&next length:sizeof next];
        if (!_lastTick || !next.bytes) continue;
        Counter old = {0};
        [_previous[key] getBytes:&old length:sizeof old];
        if (!_previous[key] || old.start!=next.start) {
            // 只对本次间隔内启动的进程从零开始计数，避免把恢复可读的旧进程算成突发写入。
            if (!next.start || next.start<_lastTick) continue;
            old.bytes = 0;
        }
        if (next.bytes<=old.bytes) continue;
        NSString *source = processSource(pid);
        changes[source] = @([changes[source] unsignedLongLongValue]+(next.bytes-old.bytes));
    }
    self.previous = current;
    self.lastTick = tick;
    sample.changes = changes;
    sample.readableProcesses = current.count;
    return sample;
}
@end

BOOL recentFeishuFiles(void) {
    NSURL *root = [NSFileManager.defaultManager.homeDirectoryForCurrentUser
        URLByAppendingPathComponent:@"Library/Application Support/Google/Chrome/Default/IndexedDB"];
    NSArray *keys = @[NSURLContentModificationDateKey, NSURLFileSizeKey, NSURLIsRegularFileKey, NSURLIsDirectoryKey];
    NSDirectoryEnumerator *items = [NSFileManager.defaultManager enumeratorAtURL:root
        includingPropertiesForKeys:keys options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
    NSUInteger inspected = 0;
    for (NSURL *entry in items) {
        if (++inspected>500) break;
        if (items.level==1) {
            NSString *name = entry.lastPathComponent;
            if (![name hasPrefix:@"https_"] || ![name hasSuffix:@".feishu.cn_0.indexeddb.blob"]) {
                [items skipDescendants];
            }
            continue;
        }
        NSDictionary *info = [entry resourceValuesForKeys:keys error:nil];
        NSDate *date = info[NSURLContentModificationDateKey];
        if (![info[NSURLIsRegularFileKey] boolValue] || [info[NSURLFileSizeKey] doubleValue]<MB
            || ![date isKindOfClass:NSDate.class]) continue;
        double age = -date.timeIntervalSinceNow;
        if (age>=0 && age<=60) return YES;
    }
    return NO;
}
