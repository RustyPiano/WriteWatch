#import <Cocoa/Cocoa.h>
#import <UserNotifications/UserNotifications.h>
#import "Monitor.h"

static NSString *const speedPreference = @"ShowSpeed";
static NSString *const sitePreference = @"CheckFeishuFiles";
enum { maxRows = 6 };

static NSString *clockText(NSDate *date) {
    static NSDateFormatter *formatter;
    if (!formatter) {
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"MM/dd HH:mm";
    }
    return [formatter stringFromDate:date];
}

static NSTextField *label(NSView *view, NSString *text, NSRect rect, NSFont *font) {
    NSTextField *field = [NSTextField labelWithString:text];
    field.frame = rect;
    field.font = font;
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    [view addSubview:field];
    return field;
}

@interface Dashboard : NSView
- (void)update:(Monitor *)monitor;
@end

@implementation Dashboard {
    NSTextField *_speed, *_recent, *_total, *_swap, *_heading;
    NSTextField *_names[maxRows], *_sizes[maxRows];
    NSImageView *_icons[maxRows];
    NSString *_sources[maxRows];
}
- (instancetype)init {
    self = [super initWithFrame:NSMakeRect(0,0,370,312)];
    if (!self) return nil;
    NSFont *small = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    NSFont *big = [NSFont monospacedDigitSystemFontOfSize:21 weight:NSFontWeightSemibold];
    NSFont *normal = [NSFont systemFontOfSize:13];
    NSFont *number = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
    label(self,@"内置 SSD 写入速度",NSMakeRect(16,282,163,18),small).textColor = NSColor.secondaryLabelColor;
    label(self,@"内置 SSD · 近 5 分钟",NSMakeRect(193,282,165,18),small).textColor = NSColor.secondaryLabelColor;
    _speed = label(self,@"",NSMakeRect(16,247,167,31),big);
    _recent = label(self,@"",NSMakeRect(193,247,167,31),big);
    _total = label(self,@"",NSMakeRect(16,218,169,21),small);
    _swap = label(self,@"",NSMakeRect(193,218,169,21),small);
    NSBox *divider = [[NSBox alloc] initWithFrame:NSMakeRect(16,208,338,1)];
    divider.boxType = NSBoxSeparator;
    [self addSubview:divider];
    _heading = label(self,@"",NSMakeRect(16,177,338,21),small);
    _heading.textColor = NSColor.secondaryLabelColor;
    for (int i=0; i<maxRows; i++) {
        CGFloat y = 147-i*28;
        _icons[i] = [[NSImageView alloc] initWithFrame:NSMakeRect(15,y+1,21,21)];
        _icons[i].accessibilityElement = NO;
        [self addSubview:_icons[i]];
        _names[i] = label(self,@"",NSMakeRect(44,y,206,20),normal);
        _sizes[i] = label(self,@"",NSMakeRect(253,y,100,20),number);
        _sizes[i].alignment = NSTextAlignmentRight;
        _sizes[i].accessibilityElement = NO;
    }
    return self;
}
- (void)update:(Monitor *)monitor {
    Sample *sample = monitor.latest;
    _speed.stringValue = monitor.rate ? [sizeText(monitor.rate.doubleValue) stringByAppendingString:@"/s"]
        : (sample && !sample.disks ? @"无法读取" : @"采样中…");
    _recent.stringValue = monitor.rate ? sizeText([monitor.five[diskKey] doubleValue]) : @"—";
    NSString *total = monitor.session || monitor.rate ? sizeText(monitor.session) : @"—";
    _total.stringValue = [@"本次累计  " stringByAppendingString:total];
    _swap.stringValue = [@"交换空间  " stringByAppendingString:sample.swap ? sizeText(sample.swap.doubleValue) : @"—"];
    NSArray *apps = rankedApps(monitor.five);
    _heading.stringValue = monitor.settling ? @"近 5 分钟写入量 · 唤醒后暂缓常规提醒" :
        [NSString stringWithFormat:@"近 5 分钟写入量 · 可读取 %lu 个进程",(unsigned long)sample.readableProcesses];
    for (int i=0; i<maxRows; i++) {
        BOOL occupied = (NSUInteger)i<apps.count;
        _icons[i].hidden = !occupied;
        _sizes[i].hidden = !occupied;
        _names[i].hidden = !occupied && i>0;
        if (!occupied) {
            _names[i].stringValue = sample && !sample.readableProcesses ? @"无法读取进程计数" : @"等待进程写入…";
            _names[i].toolTip = nil;
            _names[i].accessibilityLabel = _names[i].stringValue;
            continue;
        }
        NSString *source = apps[i];
        if (![_sources[i] isEqual:source]) {
            _sources[i] = source;
            _icons[i].image = [source hasSuffix:@".app"] ? [NSWorkspace.sharedWorkspace iconForFile:source]
                : [NSImage imageWithSystemSymbolName:@"terminal" accessibilityDescription:nil];
        }
        NSString *name = displayName(source);
        NSString *amount = sizeText([monitor.five[source] doubleValue]);
        _names[i].stringValue = name;
        _names[i].toolTip = source.stringByAbbreviatingWithTildeInPath;
        _names[i].accessibilityLabel = [NSString stringWithFormat:@"%@，写入 %@",name,amount];
        _sizes[i].stringValue = amount;
    }
}
@end

@interface Entry : NSObject
@property NSString *identifier;
@property NSDate *date;
@property NSArray<Alert *> *alerts;
@end

@implementation Entry
- (NSString *)title {
    Alert *first = _alerts.firstObject;
    NSString *name = displayName(first.source);
    BOOL multiple = _alerts.count>2 || (_alerts.count==2 && ![_alerts.lastObject.source isEqual:diskKey]);
    NSString *suffix = multiple ? @" 等" : @"";
    return [NSString stringWithFormat:@"%@%@%@  %@", first.muted ? @"静音 · " : @"", name, suffix, first.detail];
}
- (NSString *)details {
    NSMutableArray *lines = [NSMutableArray array];
    for (Alert *alert in _alerts) {
        NSString *line = [NSString stringWithFormat:@"%@　%@",displayName(alert.source),alert.detail];
        if (alert.hint.length) line = [line stringByAppendingFormat:@"\n%@",alert.hint];
        if ([alert.source isEqual:diskKey])
            line = [line stringByAppendingString:@"\n整盘单独统计。进程计数可能包含外置盘，部分内核写入不可见。"];
        [lines addObject:line];
    }
    return [lines componentsJoinedByString:@"\n\n"];
}
@end

@interface Watch : NSObject <NSApplicationDelegate,NSMenuDelegate,UNUserNotificationCenterDelegate>
@property NSStatusItem *status;
@property Sampler *sampler;
@property Monitor *monitor;
@property Dashboard *dashboard;
@property NSMutableArray<Entry *> *history;
@property BOOL busy;
@property BOOL afterWake;
@property BOOL unread;
@property BOOL menuOpen;
@property NSWindow *details;
@property NSTextView *detailText;
@property NSMenuItem *permissionRow;
@property NSString *permissionIssue;
@property NSString *deliveryError;
@end

@implementation Watch
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [NSUserDefaults.standardUserDefaults registerDefaults:@{sitePreference:@YES}];
    self.sampler = [Sampler new];
    self.monitor = [Monitor new];
    self.history = [NSMutableArray array];
    self.dashboard = [Dashboard new];
    self.status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.status.menu = [NSMenu new];
    self.status.menu.delegate = self;
    self.status.button.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    self.status.button.imagePosition = NSImageLeft;
    [self authorize];
    [[NSWorkspace sharedWorkspace].notificationCenter addObserver:self selector:@selector(woke:)
        name:NSWorkspaceDidWakeNotification object:nil];
    [self updateStatus];
    [self sample];
    NSTimer *timer = [NSTimer timerWithTimeInterval:5 repeats:YES block:^(NSTimer *timer){
        [self sample];
    }];
    timer.tolerance = 0.4;
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}
- (void)woke:(NSNotification *)note {
    self.afterWake = YES;
    [self sample];
}
- (void)sample {
    if (_busy) return;
    self.busy = YES;
    BOOL wake = _afterWake;
    self.afterWake = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        Sample *sample = [self.sampler sample];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            NSArray *events = [self.monitor record:sample afterWake:wake || self.afterWake];
            if (events.count) [self receive:events];
            [self updateStatus];
            if (self.afterWake) [self sample];
        });
    });
}
- (void)updateStatus {
    NSStatusBarButton *button = _status.button;
    BOOL unavailable = _monitor.latest && !_monitor.latest.disks;
    BOOL muted = _monitor.mutedUntil>currentTime();
    NSString *symbol = @"internaldrive";
    if (muted) symbol = @"bell.slash";
    if (unavailable) symbol = @"questionmark.diamond";
    if (_unread) symbol = @"exclamationmark.triangle.fill";
    button.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:@"写入提醒"];
    button.contentTintColor = _unread ? NSColor.systemOrangeColor : nil;
    NSString *rate = _monitor.rate ? [sizeText(_monitor.rate.doubleValue) stringByAppendingString:@"/s"] : @"—";
    button.title = [NSUserDefaults.standardUserDefaults boolForKey:speedPreference] ? [@" " stringByAppendingString:rate] : @"";
    NSString *summary = unavailable ? @"无法读取内置 SSD，仍在监控可见进程" :
        [NSString stringWithFormat:@"写入 %@，近 5 分钟 %@",rate,_monitor.rate ? sizeText([_monitor.five[diskKey] doubleValue]) : @"—"];
    if (muted) summary = [@"提醒已静音，" stringByAppendingString:summary];
    if (_unread) summary = [@"有新提醒，" stringByAppendingString:summary];
    button.toolTip = summary;
    button.accessibilityLabel = @"写入提醒";
    button.accessibilityValue = summary;
    if (_menuOpen) [_dashboard update:_monitor];
}

- (void)receive:(NSArray<Alert *> *)events {
    Entry *entry = [Entry new];
    entry.identifier = NSUUID.UUID.UUIDString;
    entry.date = NSDate.date;
    entry.alerts = events;
    [_history insertObject:entry atIndex:0];
    if (_history.count>8) [_history removeLastObject];

    if (!entry.alerts.firstObject.muted) self.unread = YES;
    if ([NSUserDefaults.standardUserDefaults boolForKey:sitePreference]) {
        for (Alert *alert in events) {
            if (![alert.source.lastPathComponent isEqual:@"Google Chrome.app"]) continue;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
                BOOL active = recentFeishuFiles();
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (active && [NSUserDefaults.standardUserDefaults boolForKey:sitePreference]) {
                        alert.hint = @"飞书网页版最近也更新了本地大文件，可检查该标签页。";
                    }
                    [self notifyEntry:entry];
                });
            });
            return;
        }
    }
    [self notifyEntry:entry];
}

- (void)notifyEntry:(Entry *)entry {
    Alert *first = entry.alerts.firstObject;
    if (first.muted || _monitor.mutedUntil>currentTime()) return;
    NSString *title;
    if ([first.source isEqual:swapKey]) title = @"系统 · 交换空间增长较快";
    else if ([first.source isEqual:diskKey]) title = @"内置 SSD 整盘写入较多";
    else title = [displayName(first.source) stringByAppendingString:@" 写入较多"];
    NSMutableArray *lines = [NSMutableArray arrayWithObject:first.detail];
    for (Alert *alert in entry.alerts) {
        if (alert!=first) [lines addObject:[NSString stringWithFormat:@"%@ %@",displayName(alert.source),alert.detail]];
        if ([alert.source isEqual:diskKey] && alert.hint) [lines addObject:alert.hint];
        if ([alert.source.lastPathComponent isEqual:@"Google Chrome.app"] && alert.hint)
            [lines insertObject:@"发现同期活跃的网页，点击查看详情。" atIndex:1];
    }
    [self send:title body:[lines componentsJoinedByString:@"\n"] identifier:entry.identifier];
}

- (void)refreshPermissions {
    [UNUserNotificationCenter.currentNotificationCenter getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        NSString *issue = nil;
        if (settings.authorizationStatus==UNAuthorizationStatusDenied)
            issue = @"通知未开启，请前往系统设置 › 通知";
        else if (settings.authorizationStatus==UNAuthorizationStatusNotDetermined)
            issue = @"正在等待通知权限";
        else if (settings.alertSetting==UNNotificationSettingDisabled || settings.alertStyle==UNAlertStyleNone)
            issue = @"系统横幅未开启，提醒可在菜单中查看";
        dispatch_async(dispatch_get_main_queue(), ^{
            self.permissionIssue = issue;
            [self updatePermissionRow];
        });
    }];
}

- (void)updatePermissionRow {
    _permissionRow.title = _permissionIssue ?: @"";
    _permissionRow.hidden = !_permissionIssue.length;
}

- (void)authorize {
    UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
    center.delegate = self;
    [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert completionHandler:^(BOOL granted,NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.deliveryError = error.localizedDescription;
            [self refreshPermissions];
        });
    }];
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done {
    done(UNNotificationPresentationOptionBanner|UNNotificationPresentationOptionList);
}
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
 didReceiveNotificationResponse:(UNNotificationResponse *)response
          withCompletionHandler:(void (^)(void))done {
    if ([response.actionIdentifier isEqual:UNNotificationDefaultActionIdentifier]) {
        UNNotificationRequest *request = response.notification.request;
        dispatch_async(dispatch_get_main_queue(), ^{
            for (Entry *entry in self.history) {
                if ([entry.identifier isEqual:request.identifier]) {
                    [self showEntry:entry];
                    return;
                }
            }
            if ([request.identifier isEqual:@"test"]) [self.status.button performClick:nil];
            else [self showTitle:request.content.title text:request.content.body];
        });
    }
    done();
}
- (void)send:(NSString *)title body:(NSString *)body identifier:(NSString *)identifier {
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = title;
    content.body = body;
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:identifier content:content trigger:nil];
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request withCompletionHandler:^(NSError *error){
        dispatch_async(dispatch_get_main_queue(), ^{
            self.deliveryError = error.localizedDescription;
            [self refreshPermissions];
        });
    }];
}
- (void)testNotice:(id)sender {
    [self send:@"测试通知" body:@"点击此通知查看最近的磁盘写入。" identifier:@"test"];
}

- (void)showTitle:(NSString *)title text:(NSString *)text {
    if (!_details) {
        self.details = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,450,236)
            styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskResizable
            backing:NSBackingStoreBuffered defer:NO];
        _details.releasedWhenClosed = NO;
        _details.contentMinSize = NSMakeSize(360,186);
        [_details center];
        NSButton *activity = [NSButton buttonWithTitle:@"打开活动监视器" target:self action:@selector(activity:)];
        [activity sizeToFit];
        activity.frameOrigin = NSMakePoint(430-activity.frame.size.width,14);
        activity.autoresizingMask = NSViewMinXMargin|NSViewMaxYMargin;
        [_details.contentView addSubview:activity];
        NSScrollView *scroll = [NSTextView scrollableTextView];
        scroll.frame = NSMakeRect(20,60,410,156);
        scroll.autoresizingMask = NSViewWidthSizable|NSViewHeightSizable;
        scroll.drawsBackground = NO;
        scroll.borderType = NSNoBorder;
        NSTextView *body = scroll.documentView;
        body.drawsBackground = NO;
        body.editable = NO;
        body.font = [NSFont systemFontOfSize:14];
        body.textColor = NSColor.labelColor;
        [_details.contentView addSubview:scroll];
        self.detailText = body;
    }
    _details.title = title;
    _detailText.string = text;
    [_detailText scrollRangeToVisible:NSMakeRange(0,0)];
    if (@available(macOS 14.0,*)) [NSApp activate];
    else [NSApp activateIgnoringOtherApps:YES];
    [_details makeKeyAndOrderFront:nil];
}
- (void)showEntry:(Entry *)entry {
    if (_history.firstObject==entry) {
        self.unread = NO;
        [self updateStatus];
    }
    [self showTitle:[@"写入提醒 · " stringByAppendingString:clockText(entry.date)] text:entry.details];
}
- (void)historyItem:(NSMenuItem *)sender {
    [self showEntry:sender.representedObject];
}

- (NSMenuItem *)line:(NSString *)title action:(SEL)action {
    NSMenuItem *item = [_status.menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    return item;
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    [_dashboard update:_monitor];
    NSMenuItem *item = [NSMenuItem new];
    item.view = _dashboard;
    [menu addItem:item];
    [menu addItem:NSMenuItem.separatorItem];
    if (_history.count) {
        NSMenu *history = [NSMenu new];
        for (Entry *entry in _history) {
            NSString *title = [NSString stringWithFormat:@"%@   %@",clockText(entry.date),entry.title];
            NSMenuItem *row = [history addItemWithTitle:title action:@selector(historyItem:) keyEquivalent:@""];
            row.target = self;
            row.representedObject = entry;
            row.toolTip = entry.details;
        }
        [self line:@"最近提醒" action:nil].submenu = history;
    }
    [self line:@"打开活动监视器" action:@selector(activity:)];
    BOOL muted = _monitor.mutedUntil>currentTime();
    NSString *mute = @"静音 30 分钟";
    if (muted) {
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:_monitor.mutedUntil-currentTime()];
        mute = [NSString stringWithFormat:@"恢复提醒（静音至 %@）",clockText(end)];
    }
    [self line:mute action:muted ? @selector(resume:) : @selector(mute:)];
    self.permissionRow = [self line:@"" action:nil];
    [self updatePermissionRow];
    if (_deliveryError.length) [self line:@"通知发送失败" action:nil].toolTip = _deliveryError;
    [menu addItem:NSMenuItem.separatorItem];
    NSMenu *settings = [NSMenu new];
    [self line:@"设置" action:nil].submenu = settings;
    for (NSString *key in @[speedPreference,sitePreference]) {
        NSString *title = [key isEqual:speedPreference] ? @"在菜单栏显示写入速度" : @"检查 Chrome 中的飞书写入线索";
        NSMenuItem *option = [settings addItemWithTitle:title action:@selector(toggle:) keyEquivalent:@""];
        option.target = self;
        option.representedObject = key;
        option.state = [NSUserDefaults.standardUserDefaults boolForKey:key] ? NSControlStateValueOn : NSControlStateValueOff;
        if ([key isEqual:sitePreference]) option.toolTip = @"仅 Chrome 触发时检查默认配置中飞书文件的大小和更新时间。";
    }
    [settings addItem:NSMenuItem.separatorItem];
    [settings addItemWithTitle:@"发送测试通知" action:@selector(testNotice:) keyEquivalent:@""].target = self;
    NSMenu *rules = [NSMenu new];
    [self line:@"提醒条件" action:nil].submenu = rules;
    NSString *wakeRule = [NSString stringWithFormat:@"唤醒后 %d 秒内仅提醒 1 GB 突发和交换增长",wakeGraceSeconds];
    for (NSString *rule in @[wakeRule, @"1 分钟内写入 ≥ 1 GB",
                              @"1 分钟累计 ≥ 120 MB，其中至少 4 段活跃",
                              @"5 分钟累计 ≥ 300 MB，其中至少 12 段活跃",
                              @"每段 10 秒，写入 ≥ 1 MB 算活跃",
                              @"5 分钟内交换空间增长 ≥ 1 GB",
                              @"同一来源 30 分钟内只提醒一次"]) {
        [rules addItemWithTitle:rule action:nil keyEquivalent:@""];
    }
    [menu addItem:NSMenuItem.separatorItem];
    [self line:@"退出写入提醒" action:@selector(quit:)].keyEquivalent = @"q";
}
- (void)menuWillOpen:(NSMenu *)menu {
    self.menuOpen = YES;
    self.unread = NO;
    [self updateStatus];
    [self refreshPermissions];
}
- (void)menuDidClose:(NSMenu *)menu {
    self.menuOpen = NO;
}
- (void)activity:(id)sender {
    NSURL *app = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.ActivityMonitor"];
    if (app) [NSWorkspace.sharedWorkspace openURL:app];
    else NSBeep();
}
- (void)toggle:(NSMenuItem *)sender {
    NSString *key = sender.representedObject;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:![defaults boolForKey:key] forKey:key];
    [self updateStatus];
}
- (void)mute:(id)sender {
    _monitor.mutedUntil = currentTime()+cooldown;
    [self updateStatus];
}
- (void)resume:(id)sender {
    _monitor.mutedUntil = 0;
    [self updateStatus];
}
- (void)quit:(id)sender {
    [NSApp terminate:nil];
}
@end

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        NSString *identifier = NSBundle.mainBundle.bundleIdentifier;
        if (identifier && [NSRunningApplication runningApplicationsWithBundleIdentifier:identifier].count>1)
            return 0;
        __attribute__((objc_precise_lifetime)) Watch *delegate = [Watch new];
        app.delegate = delegate;
        [app run];
        return 0;
    }
}
