#import "Recorder.h"

static BOOL under(NSString *path, NSString *folder) {
    return [path hasPrefix:folder] && (path.length==folder.length || [path characterAtIndex:folder.length]=='/');
}

NSString *placeForPath(NSString *path, NSString *home) {
    if (under(path,@"/private/var/vm")) return @"swap";
    if (under(path,@"/private/tmp") || under(path,@"/tmp") || under(path,@"/private/var/folders") || under(path,@"/private/var/tmp")) return @"temp";
    if (under(path,@"/Volumes")) return @"external";
    if (!under(path,home)) return under(path,@"/Library/Logs") || under(path,@"/private/var/log") ? @"logs" : @"system";
    NSArray<NSString *> *parts = [[path substringFromIndex:home.length] componentsSeparatedByString:@"/"];
    NSString *top = parts.count>1 ? parts[1] : @"", *next = parts.count>2 ? parts[2] : @"";
    if ([top isEqual:@"Library"]) {
        if ([next isEqual:@"Mobile Documents"] || [next isEqual:@"CloudStorage"]) return @"cloud";
        if ([next isEqual:@"Containers"] || [next isEqual:@"Group Containers"]) return @"container";
        if ([next isEqual:@"Caches"] || [next isEqual:@"HTTPStorages"]) return @"cache";
        if ([next isEqual:@"Logs"]) return @"logs";
        // 通讯录、通话记录、手机备份等也受隐私保护，不当普通数据目录
        NSSet *guarded = [NSSet setWithArray:@[@"AddressBook",@"CallHistoryDB",@"CallHistoryTransactions",@"com.apple.TCC",@"MobileSync",@"Knowledge",@"FileProvider"]];
        if ([next isEqual:@"Application Support"]) return parts.count>3 && [guarded containsObject:parts[3]] ? @"library" : @"support";
        if ([next isEqual:@"Developer"]) return @"build";
        return @"library";
    }
    NSDictionary *own = @{@"Downloads":@"downloads",@"Documents":@"documents",@"Desktop":@"desktop",
                          @"Movies":@"movies",@"Music":@"music",@"Pictures":@"pictures"};
    // 先认构建目录，免得把“文稿”里项目的编译产物当成用户的文件。
    static NSSet *build;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        build = [NSSet setWithArray:@[@"node_modules",@".build",@"DerivedData",@"build",@"target",@"dist",@".git",@"__pycache__",@".gradle",@".next",@".venv"]];
    });
    for (NSUInteger i=1;i+1<parts.count;i++) if ([build containsObject:parts[i]]) return own[top] ? @"ownbuild" : @"build";
    if (own[top]) return own[top];
    if ([top isEqual:@".Trash"]) return @"trash";
    if ([top hasPrefix:@"."]) return @"hidden";
    return @"home";
}

BOOL placeIsOwn(NSString *place) {
    return [@[@"downloads",@"documents",@"desktop",@"movies",@"music",@"pictures",@"cloud",@"external",@"home"] containsObject:place];
}
BOOL placeIsSafeToRead(NSString *place) {
    return [@[@"cache",@"logs",@"support",@"temp",@"build",@"hidden",@"home"] containsObject:place];
}

NSString *folderForPath(NSString *path, NSString *home) {
    NSString *library = [home stringByAppendingString:@"/Library/"];
    if ([path hasPrefix:library]) {
        // ~/Library/种类/App/… 取到 App 这一级
        NSArray *parts = [[path substringFromIndex:library.length] componentsSeparatedByString:@"/"];
        if (parts.count>2) return [library stringByAppendingFormat:@"%@/%@",parts[0],parts[1]];
    }
    return path.stringByDeletingLastPathComponent;
}

@implementation FileEffect
@end

@interface FileState : NSObject {
@public
    FileFact fact;
    FileOwner *file;
}
@end
@implementation FileOwner
@end
@implementation FileState
@end

@implementation FileLedger {
    FileProbe _probe;
    double _since;
    uint64_t _salt;
    NSString *_home;
    NSMutableDictionary<NSString *, FileState *> *_known;
    NSMutableDictionary<NSNumber *, NSString *> *_byInode;
}
- (instancetype)initWithTime:(double)time salt:(uint64_t)salt probe:(FileProbe)probe {
    if ((self = [super init])) {
        _probe = [probe copy];
        _since = time;
        _salt = salt;
        _capacity = 60000;
        _home = NSHomeDirectory();
        _known = [NSMutableDictionary dictionary];
        _byInode = [NSMutableDictionary dictionary];
        _lastPaths = @[];
    }
    return self;
}
- (NSUInteger)count { return _known.count; }

// 只用来认出“还是同一个文件”。带本机随机数，无法还原路径。
- (NSString *)mark:(NSString *)path {
    uint64_t h = 14695981039346656037ULL^_salt;
    for (const char *c = path.UTF8String; c && *c; c++) h = (h^(uint8_t)*c)*1099511628211ULL;
    return [NSString stringWithFormat:@"%08x",(uint32_t)(h^(h>>32))];
}
// 不同的盘会有相同的文件编号，要连盘一起认。
static BOOL same(FileFact a, FileFact b) { return a.inode==b.inode && a.device==b.device; }
static NSNumber *identity(FileFact fact) { return @(fact.inode^(uint64_t)fact.device*0x9E3779B97F4A7C15ULL); }
- (void)forget:(NSString *)path {
    FileState *state = _known[path];
    if (!state) return;
    NSNumber *key = identity(state->fact);
    if ([_byInode[key] isEqual:path]) [_byInode removeObjectForKey:key];
    [_known removeObjectForKey:path];
}
- (void)remember:(NSString *)path fact:(FileFact)fact file:(FileOwner *)file {
    [self forget:path];
    FileState *state = [FileState new];
    state->fact = fact;
    state->file = file;
    _known[path] = state;
    _byInode[identity(fact)] = path;
}
- (void)writer:(NSString *)source of:(NSString *)path {
    FileState *state = _known[path];
    if (state) state->file.writer = source;
}
- (FileEffect *)effect:(NSString *)path {
    FileEffect *effect = [FileEffect new];
    effect.place = placeForPath(path,_home);
    effect.how = '?';
    effect.mark = [self mark:path];
    return effect;
}
- (void)limit:(double)time {
    if (_known.count<_capacity) return;
    // 忘掉旧文件后，把起点移到现在，否则它们会被当成新文件重复计算。
    [_known removeAllObjects];
    [_byInode removeAllObjects];
    _since = time;
}
- (BOOL)stillAt:(NSString *)path fact:(FileFact)now {
    FileFact fact;
    // 受隐私保护的位置不去读，只能当作已经移走。
    return placeIsSafeToRead(placeForPath(path,_home)) && _probe(path,&fact) && same(fact,now);
}
- (FileEffect *)apply:(FileFact)now to:(NSString *)path renamed:(BOOL)renamed {
    FileEffect *effect = [self effect:path];
    effect.size = now.size;
    effect.file = [FileOwner new];
    FileState *state = _known[path];
    if (state) {
        FileFact old = state->fact;
        if (same(old,now)) {
            effect.file = state->file;
            if (old.modified==now.modified && old.size==now.size) return nil;
            effect.growth = now.size-old.size;
            effect.written = MAX(0,effect.growth);
            effect.again = effect.growth<=0;
            [self remember:path fact:now file:effect.file];
            return effect;
        }
        // 保存时常见的做法：另写一个新文件，再换掉旧的。多半还是原来那个来源写的。
        effect.file.writer = state->file.writer;
        effect.growth = now.size-old.size;
        effect.replaced = MIN(now.size,old.size);
        effect.written = now.size;
        effect.again = effect.replaced>=now.size/2;
    }
    NSString *from = _byInode[identity(now)];
    if (from && ![from isEqual:path]) {
        FileState *moved = _known[from];
        if (moved && ![self stillAt:from fact:now]) {
            // 临时文件改名而来。它的内容在写入时已经算过，这里只减去被换掉的旧文件。
            effect.growth -= moved->fact.size;
            effect.file = moved->file;
            effect.settled = now.size==moved->fact.size;
            // 从临时目录挪进来的，算作写到了这里
            effect.written = [placeForPath(from,_home) isEqual:effect.place] ? MAX(0,now.size-moved->fact.size) : now.size;
            [self forget:from];
            if (!state) effect.unsure = now.size;
        } else if (moved) {
            effect.growth = effect.replaced = effect.written = 0;      // 同一个文件的另一个名字
            effect.again = NO;
            [self remember:path fact:now file:effect.file];
            return effect;
        }
        if (!state) effect.growth += now.size;
    } else if (!state) {
        BOOL fresh = now.born>=_since;
        if (!fresh) {
            [self remember:path fact:now file:effect.file];
            return effect;                            // 早就有的文件，先取基线
        }
        effect.growth = effect.written = now.size;
        if (renamed) effect.unsure = now.size;
    }
    [self remember:path fact:now file:effect.file];
    return effect;
}
- (NSArray<FileEffect *> *)changed:(NSDictionary<NSString *, NSNumber *> *)renamedByPath time:(double)time {
    [self limit:time];
    NSMutableArray *effects = [NSMutableArray array], *paths = [NSMutableArray array], *gone = [NSMutableArray array];
    for (NSString *path in renamedByPath) {
        FileEffect *effect = nil;
        FileFact fact;
        if (!placeIsSafeToRead(placeForPath(path,_home))) effect = [self effect:path];
        else if (_probe(path,&fact)) effect = [self apply:fact to:path renamed:renamedByPath[path].boolValue];
        else { [gone addObject:path]; continue; }
        if (effect) { [effects addObject:effect]; [paths addObject:path]; }
    }
    // 改名的来源要等去处处理完，再判断是不是真的删了。
    for (NSString *path in gone) {
        FileState *state = _known[path];
        if (!state) continue;
        FileEffect *effect = [self effect:path];
        effect.growth = -state->fact.size;
        effect.file = state->file;
        effect.settled = YES;
        [self forget:path];
        [effects addObject:effect];
        [paths addObject:path];
    }
    _lastPaths = paths;
    return effects;
}
- (FileEffect *)open:(NSString *)path fact:(FileFact)fact time:(double)time {
    [self limit:time];
    return [self apply:fact to:path renamed:NO];
}
@end
