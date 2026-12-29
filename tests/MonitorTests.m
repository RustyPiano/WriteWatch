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
        WriteAmounts apps = i<=40 ? @{@"Early":@(2*MB)} : @{@"Later":@(1*MB)};
        events = [monitor record:sample(i*5,i*5*MB,round(i*GB/60),apps) afterWake:NO];
        if (i<60) assert(!events.count);
    }
    assert(events.count==2);
    assert([events.firstObject.source isEqual:swapKey]);
    assert([events.lastObject.hint containsString:@"Early"]);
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
        testMuteAndCooldown();
        testBurstAndExpiry();
        puts("Monitor tests passed");
    }
    return 0;
}
