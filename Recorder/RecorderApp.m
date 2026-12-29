#import "Recorder.h"
#import "../Monitor.h"
#import <Cocoa/Cocoa.h>
#import <ServiceManagement/ServiceManagement.h>

static NSString *const pausedKey = @"Paused", *const saltKey = @"Salt";

@interface Recorder : NSObject <NSApplicationDelegate,NSMenuDelegate>
@end

@implementation Recorder {
    NSStatusItem *_status;
    RecordStore *_store;
    Engine *_engine;
    NSDate *_started;
    BOOL _reporting;
    dispatch_source_t _terminate;
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,NSUserDomainMask,YES).firstObject;
    _store = [[RecordStore alloc] initWithFolder:[support stringByAppendingPathComponent:@"WriteWatch Recorder"]];
    _status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    _status.menu = [NSMenu new];
    _status.menu.delegate = self;
    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    [center addObserver:self selector:@selector(frontChanged:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    for (NSString *name in @[NSWorkspaceWillSleepNotification,NSWorkspaceSessionDidResignActiveNotification,NSWorkspaceWillPowerOffNotification])
        [center addObserver:self selector:@selector(save:) name:name object:nil];
    // 被 kill 时也先把手上的记录写完
    signal(SIGTERM,SIG_IGN);
    _terminate = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL,SIGTERM,0,dispatch_get_main_queue());
    dispatch_source_set_event_handler(_terminate,^{ [NSApp terminate:nil]; });
    dispatch_resume(_terminate);
    if (![NSUserDefaults.standardUserDefaults boolForKey:pausedKey]) [self begin];
    [self showState];
}
- (void)begin {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (![defaults objectForKey:saltKey]) {
        uint64_t salt;
        arc4random_buf(&salt,sizeof salt);
        [defaults setObject:@(salt).stringValue forKey:saltKey];
    }
    uint64_t salt = strtoull([defaults stringForKey:saltKey].UTF8String,NULL,10);
    _engine = [[Engine alloc] initWithStore:_store salt:salt watching:@[NSHomeDirectory(),@"/private/tmp",@"/private/var/folders"]];
    _engine.front = [self nameOf:NSWorkspace.sharedWorkspace.frontmostApplication];
    [_engine start];
    _started = NSDate.date;
}
- (NSString *)nameOf:(NSRunningApplication *)app {
    NSString *path = app.bundleURL.path;
    NSRange outer = [path ?: @"" rangeOfString:@".app/"];
    if (outer.location!=NSNotFound) path = [path substringToIndex:outer.location+4];
    return path ? displayName(path) : nil;
}
- (void)frontChanged:(NSNotification *)note {
    _engine.front = [self nameOf:note.userInfo[NSWorkspaceApplicationKey]];
}
- (void)save:(NSNotification *)note { [_engine save]; }
- (void)applicationWillTerminate:(NSNotification *)notification { [_engine stop]; }

- (void)showState {
    NSStatusBarButton *button = _status.button;
    button.image = [NSImage imageWithSystemSymbolName:_engine ? @"record.circle" : @"pause.circle" accessibilityDescription:@"写入记录"];
    button.toolTip = _engine ? @"写入记录：正在记录，不会弹窗" : @"写入记录：已暂停";
}
- (NSMenuItem *)line:(NSString *)title action:(SEL)action {
    NSMenuItem *item = [_status.menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    return item;
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    if (_engine) {
        long minutes = lround(-_started.timeIntervalSinceNow/60);
        NSString *time = minutes<60 ? [NSString stringWithFormat:@"%ld 分钟",minutes] : [NSString stringWithFormat:@"%ld 小时 %ld 分钟",minutes/60,minutes%60];
        [self line:[@"正在记录 · 本次 " stringByAppendingString:time] action:nil];
        [self line:[NSString stringWithFormat:@"开始后今天写入 %@ · 记录自己写了 %@",sizeText(_engine.todayBytes),sizeText(_engine.ownBytes)] action:nil];
        if (!_engine.filesWatched) [self line:@"看不到文件改动，只记录写入量" action:nil];
    } else [self line:@"已暂停" action:nil];
    if (_store.problem) [self line:[@"写不进记录：" stringByAppendingString:_store.problem] action:nil];
    [menu addItem:NSMenuItem.separatorItem];
    [self line:_reporting ? @"正在生成小结…" : @"拷贝小结" action:_reporting ? nil : @selector(copyReport:)].toolTip = @"生成小结并放进剪贴板，粘贴给 Claude 就行。里面有 App 名称和写入量，没有文件名。";
    [self line:@"打开记录文件夹" action:@selector(openFolder:)];
    [menu addItem:NSMenuItem.separatorItem];
    [self line:_engine ? @"暂停记录" : @"继续记录" action:@selector(togglePause:)];
    [self line:@"登录时自动打开" action:@selector(toggleLogin:)].state =
        SMAppService.mainAppService.status==SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    [self line:@"删除所有记录…" action:_reporting ? nil : @selector(deleteAll:)];
    [menu addItem:NSMenuItem.separatorItem];
    [self line:@"退出写入记录" action:@selector(quit:)].keyEquivalent = @"q";
}
- (void)front {
    if (@available(macOS 14.0,*)) [NSApp activate];
    else [NSApp activateIgnoringOtherApps:YES];
}
- (void)say:(NSString *)title detail:(NSString *)detail {
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = detail;
    [self front];
    [alert runModal];
}
- (void)copyReport:(id)sender {
    if (_reporting) return;
    _reporting = YES;
    [_engine save];
    RecordStore *store = _store;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        NSUInteger bad = 0;
        NSArray *rows = [store rowsSkippingBad:&bad];
        NSString *text = reportText(rows,bad);
        NSString *path = [store.folder stringByAppendingPathComponent:@"小结.txt"];
        BOOL saved = [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        dispatch_async(dispatch_get_main_queue(),^{
            self->_reporting = NO;
            [NSPasteboard.generalPasteboard clearContents];
            BOOL copied = [NSPasteboard.generalPasteboard setString:text forType:NSPasteboardTypeString];
            [self say:copied ? @"小结已拷贝" : @"没能拷贝小结"
               detail:saved ? @"直接粘贴给 Claude 就行。记录文件夹里也存了一份“小结.txt”，发送前可以先看看。" : @"记录文件夹里没能存下副本。"];
        });
    });
}
- (void)openFolder:(id)sender {
    [_engine save];
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:_store.folder isDirectory:YES]];
}
- (void)togglePause:(id)sender {
    if (_engine) { [_engine stop]; _engine = nil; }
    else [self begin];
    [NSUserDefaults.standardUserDefaults setBool:!_engine forKey:pausedKey];
    [self showState];
}
- (void)toggleLogin:(id)sender {
    SMAppService *service = SMAppService.mainAppService;
    NSError *error = nil;
    BOOL on = service.status==SMAppServiceStatusEnabled;
    BOOL ok = on ? [service unregisterAndReturnError:&error] : [service registerAndReturnError:&error];
    if (!on && service.status==SMAppServiceStatusRequiresApproval) {
        [self say:@"还要你点一下头" detail:@"请在系统设置 › 通用 › 登录项里允许“写入记录”。"];
        [SMAppService openSystemSettingsLoginItems];
    } else if (!ok) [self say:@"没能改动登录项" detail:error.localizedDescription ?: @""];
}
- (void)deleteAll:(id)sender {
    if (_reporting) return;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"把所有记录移到废纸篓？";
    alert.informativeText = _engine ? @"移过去之后会从头开始记录。" : @"记录现在是暂停的，移走后不会再写新的。";
    [alert addButtonWithTitle:@"移到废纸篓"];
    [alert addButtonWithTitle:@"取消"];
    [self front];
    if ([alert runModal]!=NSAlertFirstButtonReturn) return;
    BOOL running = _engine!=nil;
    if (running) { [_engine stop]; _engine = nil; }
    NSError *error = nil;
    NSURL *folder = [NSURL fileURLWithPath:_store.folder isDirectory:YES];
    if ([NSFileManager.defaultManager fileExistsAtPath:_store.folder] && ![NSFileManager.defaultManager trashItemAtURL:folder resultingItemURL:nil error:&error])
        [self say:@"没能移动记录" detail:error.localizedDescription ?: @""];
    _store = [[RecordStore alloc] initWithFolder:_store.folder];
    // 下次换一个新的随机数，新旧记录里的代号就对不上了
    [NSUserDefaults.standardUserDefaults removeObjectForKey:saltKey];
    if (running) [self begin];
    [self showState];
}
- (void)quit:(id)sender { [NSApp terminate:nil]; }
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        NSString *identifier = NSBundle.mainBundle.bundleIdentifier;
        if (identifier && [NSRunningApplication runningApplicationsWithBundleIdentifier:identifier].count>1) return 0;
        __attribute__((objc_precise_lifetime)) Recorder *delegate = [Recorder new];
        app.delegate = delegate;
        [app run];
        return 0;
    }
}
