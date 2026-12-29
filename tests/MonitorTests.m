#import "Monitor.h"
#include <assert.h>

static Sample *sample(double time, double disk, double swap, WriteAmounts changes) {
    Sample *s = [Sample new];
    s.time = time;
    s.disks = @{@1:@(disk)};
    s.swap = @(swap);
    s.changes = changes;
    return s;
}

static void testRepeatedWrites(void) {
    Monitor *monitor = [Monitor new];
    [monitor record:sample(0,0,0,@{}) afterWake:NO];
    for (int i=1; i<=12; i++) {
        double amount = 26.3*MB;
        WriteAmounts changes = i%2 ? @{} : @{@"Browser":@(amount)};
        NSArray<Alert *> *events = [monitor record:sample(i*5,(i/2)*amount,0,changes) afterWake:NO];
        if (i==10) {
            assert(events.count==2);
            assert([events.firstObject.source isEqual:@"Browser"]);
            assert([events.lastObject.source isEqual:diskKey]);
        } else assert(!events.count);
    }
    assert(monitor.session==6*26.3*MB);
}

static void testWindows(void) {
    Monitor *monitor = [Monitor new];
    [monitor record:sample(0,0,0,@{}) afterWake:NO];
    NSArray<Alert *> *events;
    for (int i=1;i<=60;i++) {
        WriteAmounts apps = i<=40 ? @{@"/Applications/Early.app":@(2*MB)} : @{@"/usr/libexec/late":@(1*MB)};
        events = [monitor record:sample(i*5,i*5*MB,round(i*GB/60),apps) afterWake:NO];
        if (i<60) assert(!events.count);
    }
    assert(events.count==2);
    assert([events.firstObject.source isEqual:swapKey]);
    assert([events.lastObject.hint containsString:@"可见应用 80.0 MB"]);
    assert([events.lastObject.hint containsString:@"可见系统进程 20.0 MB"]);
    assert([monitor.five[diskKey] doubleValue]==300*MB);
    [monitor record:sample(305,300*MB,GB,@{}) afterWake:NO];
    assert([monitor.five[diskKey] doubleValue]==295*MB);
}

static void testWakeAndDevices(void) {
    Monitor *monitor = [Monitor new];
    [monitor record:sample(0,20*GB,0,@{}) afterWake:NO];
    assert(!monitor.rate && monitor.session==0);
    NSArray *events = [monitor record:sample(300,22*GB,2*GB,@{}) afterWake:YES];
    assert(!events.count && !monitor.rate && monitor.session==2*GB);
    [monitor record:sample(360,25*GB,2*GB,@{}) afterWake:NO];
    assert(!monitor.rate && monitor.session==5*GB);
    [monitor record:sample(365,0,2*GB,@{}) afterWake:NO];
    assert(!monitor.rate && monitor.session==5*GB);
    Sample *newDisk = sample(370,0,2*GB,@{});
    newDisk.disks = @{@2:@(900*GB)};
    assert(![monitor record:newDisk afterWake:NO].count);
    assert(!monitor.rate && monitor.session==5*GB);
    Sample *next = sample(375,0,2*GB,@{});
    next.disks = @{@2:@(900*GB+5*MB)};
    [monitor record:next afterWake:NO];
    assert(monitor.rate.doubleValue==MB && monitor.session==5*GB+5*MB);
    Sample *missing = sample(380,0,2*GB,@{});
    missing.disks = nil;
    [monitor record:missing afterWake:NO];
    Sample *returned = sample(385,0,2*GB,@{});
    returned.disks = @{@2:@(902*GB+5*MB)};
    assert(![monitor record:returned afterWake:NO].count);
    assert(!monitor.rate && monitor.session==7*GB+5*MB);
}

static void testWakeGrace(void) {
    Monitor *monitor = [Monitor new];
    [monitor record:sample(0,0,0,@{}) afterWake:YES];
    double disk = 0;
    for (int i=1;i<=18;i++) {
        disk += i<=7 ? 20*MB : (i==8 ? 0.5*MB : 21*MB);
        WriteAmounts apps = i==2 ? @{@"/Applications/ChatGPT.app":@(8.2*MB)} : @{};
        assert(![monitor record:sample(i*5,disk,0,apps) afterWake:NO].count);
        if (i==8) assert(monitor.session==140.5*MB && monitor.settling);
    }
    assert(!monitor.settling);
    assert(monitor.session==disk && monitor.five[diskKey].doubleValue==disk);
    for (int i=1;i<=12;i++) {
        disk += 5*MB;
        assert(![monitor record:sample(90+i*5,disk,0,@{}) afterWake:NO].count);
    }
    // 唤醒时的 350 MB 不应在观察期结束后补报，也不能占用后续的冷却时间。
    NSArray<Alert *> *events;
    for (int i=1;i<=4;i++) {
        disk += 20*MB;
        events = [monitor record:sample(150+i*5,disk,0,@{}) afterWake:NO];
    }
    assert(events.count==1 && [events.firstObject.source isEqual:diskKey]);
}

static void testWakeCriticalAndClockGap(void) {
    Monitor *monitor = [Monitor new];
    Sample *first = sample(200,0,0,@{});
    first.awakeTime = 190;
    [monitor record:first afterWake:NO];
    assert(!monitor.settling);
    Sample *next = sample(700,0,0,@{});
    next.awakeTime = 195;
    [monitor record:next afterWake:NO];
    assert(monitor.settling);
    NSArray<Alert *> *events = [monitor record:sample(705,GB,GB,@{@"/Applications/A.app":@(GB)}) afterWake:NO];
    assert(events.count==3 && monitor.settling);
    assert([events[0].source isEqual:@"/Applications/A.app"]);
    assert([events[1].source isEqual:swapKey] && [events[2].source isEqual:diskKey]);
}

static void testWakeBoundaryJitter(void) {
    Monitor *monitor = [Monitor new];
    [monitor record:sample(0,0,0,@{}) afterWake:YES];
    for (int i=1;i<=17;i++) [monitor record:sample(i*5,0,0,@{}) afterWake:NO];
    for (int i=0;i<=8;i++) {
        Sample *s = sample(90.3+i*5,(118+i)*MB,0,@{});
        assert(![monitor record:s afterWake:NO].count);
    }
    assert(monitor.session==126*MB);
}

static void testAttribution(void) {
    assert([displayName(@"/System/Applications/Mail.app") isEqual:@"应用 · Mail"]);
    assert([displayName(@"/usr/libexec/helper") isEqual:@"系统进程 · helper"]);
    assert([displayName(@"/System/Library/CoreServices/Finder.app") isEqual:@"系统进程 · Finder"]);
    assert([displayName(@"/opt/homebrew/bin/node") isEqual:@"其他进程 · node"]);
    Monitor *monitor = [Monitor new];
    [monitor record:sample(0,0,0,@{}) afterWake:NO];
    WriteAmounts amounts = @{@"/Applications/ChatGPT.app":@(8.2*MB), @"/usr/libexec/agent":@(3*MB),
                             @"/opt/homebrew/bin/node":@(2*MB)};
    NSArray<Alert *> *events = [monitor record:sample(5,GB,0,amounts) afterWake:NO];
    assert(events.count==1 && [events.firstObject.source isEqual:diskKey]);
    NSString *hint = events.firstObject.hint;
    assert([hint containsString:@"可见应用 8.2 MB"] && [hint containsString:@"可见系统进程 3.0 MB"]);
    assert([hint containsString:@"其他进程 2.0 MB"] && ![hint containsString:@"ChatGPT"]);
}

static void testMuteAndCooldown(void) {
    Monitor *monitor = [Monitor new];
    [monitor record:sample(0,0,0,@{}) afterWake:NO];
    NSArray<Alert *> *events = [monitor record:sample(5,0,GB,@{@"A":@(GB)}) afterWake:NO];
    assert(events.count==2 && !events.firstObject.muted);
    monitor.mutedUntil = 15;
    events = [monitor record:sample(10,0,GB,@{@"B":@(GB)}) afterWake:NO];
    assert(events.count==1 && events.firstObject.muted);
    assert(![monitor record:sample(15,0,GB,@{}) afterWake:NO].count);
    events = [monitor record:sample(18,0,GB,@{@"B":@(10*MB)}) afterWake:NO];
    assert(events.count==1 && !events.firstObject.muted && [events.firstObject.source isEqual:@"B"]);
    monitor.mutedUntil = 500;
    monitor.mutedUntil = 0;
    events = [monitor record:sample(20,GB,GB,@{}) afterWake:NO];
    assert(events.count==1 && [events.firstObject.source isEqual:diskKey]);
    [monitor record:sample(2000,GB,0,@{}) afterWake:YES];
    events = [monitor record:sample(2005,GB,0,@{@"A":@(GB)}) afterWake:NO];
    assert(events.count==1 && [events.firstObject.source isEqual:@"A"]);
}

static void testBurstAndExpiry(void) {
    Monitor *monitor = [Monitor new];
    [monitor record:sample(0,0,0,@{}) afterWake:NO];
    for (int i=1; i<=13; i++) {
        WriteAmounts apps = i==1 || i==13 ? @{@"Copy":@(600*MB)} : @{};
        assert(![monitor record:sample(i*5,0,0,apps) afterWake:NO].count);
    }
}

int main(void) {
    @autoreleasepool {
        testRepeatedWrites();
        testWindows();
        testWakeAndDevices();
        testWakeGrace();
        testWakeCriticalAndClockGap();
        testWakeBoundaryJitter();
        testAttribution();
        testMuteAndCooldown();
        testBurstAndExpiry();
        puts("Monitor tests passed");
    }
    return 0;
}
