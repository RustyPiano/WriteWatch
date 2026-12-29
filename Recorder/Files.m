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
        if ([next isEqual:@"Application Support"]) return @"support";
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
}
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
- (void)forget:(NSString *)path {
    FileState *state = _known[path];
    if (!state) return;
    NSNumber *inode = @(state->fact.inode);
    if ([_byInode[inode] isEqual:path]) [_byInode removeObjectForKey:inode];
    [_known removeObjectForKey:path];
}
- (void)remember:(NSString *)path fact:(FileFact)fact {
    [self forget:path];
    FileState *state = [FileState new];
    state->fact = fact;
    _known[path] = state;
    _byInode[@(fact.inode)] = path;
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
- (BOOL)stillAt:(NSString *)path inode:(ino_t)inode {
    FileFact fact;
    // 受隐私保护的位置不去读，只能当作已经移走。
    return placeIsSafeToRead(placeForPath(path,_home)) && _probe(path,&fact) && fact.inode==inode;
}
- (FileEffect *)apply:(FileFact)now to:(NSString *)path renamed:(BOOL)renamed {
    FileEffect *effect = [self effect:path];
    effect.size = now.size;
    FileState *state = _known[path];
    if (state) {
        FileFact old = state->fact;
        if (old.inode==now.inode) {
            if (old.modified==now.modified && old.size==now.size) return nil;
            effect.growth = now.size-old.size;
            effect.again = effect.growth<=now.size/20;
            [self remember:path fact:now];
            return effect;
        }
        // 保存时常见的做法：另写一个新文件，再换掉旧的。
        effect.growth = now.size-old.size;
        effect.replaced = MIN(now.size,old.size);
        effect.again = effect.growth<=now.size/20;
    }
    NSString *from = _byInode[@(now.inode)];
    if (from && ![from isEqual:path]) {
        FileState *moved = _known[from];
        if (moved && ![self stillAt:from inode:now.inode]) {
            // 临时文件改名而来。它的内容在写入时已经算过，这里只减去被换掉的旧文件。
            effect.growth -= moved->fact.size;
            [self forget:from];
            if (!state) effect.unsure = now.size;
        } else if (moved) {
            effect.growth = effect.replaced = 0;      // 同一个文件的另一个名字
            effect.again = NO;
            [self remember:path fact:now];
            return effect;
        }
        if (!state) effect.growth += now.size;
    } else if (!state) {
        BOOL fresh = now.born>=_since;
        if (!fresh) {
            [self remember:path fact:now];
            return effect;                            // 早就有的文件，先取基线
        }
        effect.growth = now.size;
        if (renamed) effect.unsure = now.size;
    }
    [self remember:path fact:now];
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
