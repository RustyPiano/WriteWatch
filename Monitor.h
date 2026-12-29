#import <Foundation/Foundation.h>

extern NSString *const diskKey;
extern NSString *const swapKey;
extern const double MB, GB, cooldown;

typedef NSDictionary<NSString *, NSNumber *> *WriteAmounts;
typedef NSDictionary<NSNumber *, NSNumber *> *DiskCounters;

double currentTime(void);
NSString *sizeText(double bytes);
NSString *displayName(NSString *source);
NSArray<NSString *> *rankedApps(WriteAmounts values);
BOOL recentFeishuFiles(void);

@interface Sample : NSObject
@property double time;
@property DiskCounters disks;
@property NSNumber *swap;
@property WriteAmounts changes;
@property NSUInteger readableProcesses;
@end

@interface Sampler : NSObject
- (Sample *)sample;
@end

@interface Alert : NSObject
@property NSString *source;
@property NSString *detail;
@property NSString *hint;
@property BOOL muted;
@end

@interface Monitor : NSObject
@property (readonly) double session;
@property (readonly) NSNumber *rate;
@property (readonly) WriteAmounts five;
@property (readonly) Sample *latest;
@property (nonatomic) double mutedUntil;
- (NSArray<Alert *> *)record:(Sample *)sample afterWake:(BOOL)wake;
@end
