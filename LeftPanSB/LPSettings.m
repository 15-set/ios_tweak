#import "LPSettings.h"

NSString * const kLPPreferencesDomain = @"com.25mao.leftpan.sb";
NSString * const kLPReloadNotification = @"com.25mao.leftpan.sb/ReloadPrefs";

@interface LPSettings ()
@property (nonatomic, assign, readwrite) BOOL enabled;
@property (nonatomic, assign, readwrite) CGFloat edgeWidth;
@property (nonatomic, assign, readwrite) CGFloat threshold;
@property (nonatomic, assign, readwrite) CGFloat flickVelocity;
@property (nonatomic, assign, readwrite) CGFloat directionRatio;
@property (nonatomic, assign, readwrite) NSInteger actionPriority;
@property (nonatomic, assign, readwrite) NSInteger popMethod;
@property (nonatomic, assign, readwrite) NSInteger dismissMethod;
@property (nonatomic, assign, readwrite) BOOL hapticEnabled;
@property (nonatomic, assign, readwrite) NSInteger hapticStrength;
@property (nonatomic, strong, readwrite) NSSet<NSString *> *excludedApps;
@property (nonatomic, strong, readwrite) NSDictionary<NSString *, NSNumber *> *appOverrides;
@property (nonatomic, strong) NSUserDefaults *defaults;
@end

@implementation LPSettings

+ (instancetype)shared {
    static LPSettings *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _defaults = [[NSUserDefaults alloc] initWithSuiteName:kLPPreferencesDomain];
        [self reload];
    }
    return self;
}

static CGFloat LPFloat(id object, CGFloat fallback) {
    if ([object isKindOfClass:[NSNumber class]]) return (CGFloat)[object doubleValue];
    if ([object isKindOfClass:[NSString class]] && [object length]) return (CGFloat)[object doubleValue];
    return fallback;
}

static NSInteger LPInt(id object, NSInteger fallback) {
    if ([object isKindOfClass:[NSNumber class]]) return [object integerValue];
    if ([object isKindOfClass:[NSString class]] && [object length]) return [object integerValue];
    return fallback;
}

static BOOL LPBool(id object, BOOL fallback) {
    if ([object isKindOfClass:[NSNumber class]]) return [object boolValue];
    return fallback;
}

static NSArray<NSString *> *LPSplit(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *piece in [raw componentsSeparatedByString:@","]) {
        NSString *trimmed = [piece stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length) [out addObject:trimmed];
    }
    return out;
}

- (void)reload {
    NSUserDefaults *d = self.defaults;
    self.enabled         = LPBool([d objectForKey:@"enabled"], YES);
    self.edgeWidth       = MIN(MAX(LPFloat([d objectForKey:@"edgeWidth"], 28.0), 8.0), 120.0);
    self.threshold       = MIN(MAX(LPFloat([d objectForKey:@"threshold"], 70.0), 10.0), 400.0);
    self.flickVelocity   = MIN(MAX(LPFloat([d objectForKey:@"flickVelocity"], 500.0), 100.0), 4000.0);
    // Stored as an integer x10 so PSSliderCell can stay integral.
    self.directionRatio  = MIN(MAX(LPFloat([d objectForKey:@"directionRatioX10"], 15.0) / 10.0, 1.0), 4.0);
    self.actionPriority  = LPInt([d objectForKey:@"actionPriority"], 0) == 1 ? 1 : 0;
    self.popMethod       = LPInt([d objectForKey:@"popMethod"], 0) == 1 ? 1 : 0;
    self.dismissMethod   = LPInt([d objectForKey:@"dismissMethod"], 0) == 1 ? 1 : 0;
    self.hapticEnabled   = LPBool([d objectForKey:@"hapticEnabled"], NO);
    self.hapticStrength  = MIN(MAX(LPInt([d objectForKey:@"hapticStrength"], 0), 0), 2);

    NSMutableSet *excluded = [NSMutableSet set];
    NSArray *excludedRaw = [d objectForKey:@"excludedApps"];
    if ([excludedRaw isKindOfClass:[NSArray class]]) {
        [excluded addObjectsFromArray:excludedRaw];
    } else {
        [excluded addObjectsFromArray:LPSplit([d objectForKey:@"excludedApps"])];
    }
    self.excludedApps = [excluded copy];

    NSMutableDictionary *overrides = [NSMutableDictionary dictionary];
    for (NSString *entry in LPSplit([d objectForKey:@"appOverrides"])) {
        NSArray *kv = [entry componentsSeparatedByString:@"="];
        if (kv.count == 2) {
            NSString *bundle = [kv[0] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSInteger value = [kv[1] integerValue];
            if (bundle.length) overrides[bundle] = @(value == 1 ? 1 : 0);
        }
    }
    self.appOverrides = [overrides copy];
}

- (LPBackKind)backKindForBundleID:(NSString *)bundleID {
    if (bundleID.length) {
        NSNumber *override = self.appOverrides[bundleID];
        if (override) return (LPBackKind)override.integerValue;
    }
    return (LPBackKind)self.actionPriority;
}

- (BOOL)isExcluded:(NSString *)bundleID {
    if (!bundleID.length) return NO;
    for (NSString *candidate in self.excludedApps) {
        if ([bundleID caseInsensitiveCompare:candidate] == NSOrderedSame) return YES;
    }
    return NO;
}

@end
