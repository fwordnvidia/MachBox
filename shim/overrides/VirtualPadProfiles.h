#import <Foundation/Foundation.h>
#include <math.h>

static NSString *const kShimPadLayoutKey = @"MCVirtualPadLayout";
static NSString *const kShimPadCustomLayoutKey = @"MCVirtualPadCustomLayoutV1";
static NSString *const kShimPadPerGameProfilesKey = @"MCVirtualPadPerGameProfilesV1";

static inline NSString *ShimVPadCanonicalStyle(NSString *raw) {
    NSString *s = [raw isKindOfClass:NSString.class] ? raw.lowercaseString : @"";
    if ([s isEqualToString:@"ps"] || [s isEqualToString:@"playstation"] || [s isEqualToString:@"dualsense"]) {
        return @"ps";
    }
    if ([s isEqualToString:@"ns"] || [s isEqualToString:@"switch"] || [s isEqualToString:@"nintendo"]) {
        return @"ns";
    }
    return @"xbox";
}

static inline NSDictionary *ShimVPadNormalizedGeometry(NSDictionary *raw) {
    double gs = 1.0;
    double pa = 1.0;
    NSMutableDictionary *ctrls = [NSMutableDictionary new];
    if ([raw isKindOfClass:NSDictionary.class]) {
        NSNumber *gNum = raw[@"globalScale"];
        if ([gNum isKindOfClass:NSNumber.class]) {
            gs = fmin(1.35, fmax(0.75, gNum.doubleValue));
        }
        NSNumber *aNum = raw[@"padAlpha"];
        if ([aNum isKindOfClass:NSNumber.class]) {
            pa = fmin(1.0, fmax(0.35, aNum.doubleValue));
        }
        NSDictionary *cMap = raw[@"controls"];
        if ([cMap isKindOfClass:NSDictionary.class]) {
            [cMap enumerateKeysAndObjectsUsingBlock:^(id k, id obj, __unused BOOL *stop) {
                if ([k isKindOfClass:NSString.class] && [obj isKindOfClass:NSDictionary.class]) {
                    ctrls[(NSString *)k] = [obj copy];
                }
            }];
        }
    }
    return @{
        @"globalScale": @(gs),
        @"padAlpha": @(pa),
        @"controls": [ctrls copy],
    };
}

static inline NSDictionary *ShimVPadAllGameOverrides(NSUserDefaults *ud) {
    if (!ud) return @{};
    NSDictionary *raw = [ud dictionaryForKey:kShimPadPerGameProfilesKey];
    return [raw isKindOfClass:NSDictionary.class] ? raw : @{};
}

static inline BOOL ShimVPadHasGameOverride(NSUserDefaults *ud, NSString *gameId) {
    if (!ud || ![gameId isKindOfClass:NSString.class] || !gameId.length) return NO;
    id entry = ShimVPadAllGameOverrides(ud)[gameId];
    return [entry isKindOfClass:NSDictionary.class];
}

static inline NSString *ShimVPadGetGlobalStyle(NSUserDefaults *ud) {
    NSString *saved = ud ? [ud stringForKey:kShimPadLayoutKey] : nil;
    return ShimVPadCanonicalStyle(saved.length ? saved : @"xbox");
}

static inline NSDictionary *ShimVPadGetGlobalGeometry(NSUserDefaults *ud) {
    NSDictionary *saved = ud ? [ud dictionaryForKey:kShimPadCustomLayoutKey] : nil;
    return ShimVPadNormalizedGeometry(saved);
}

static inline BOOL ShimVPadHasGlobalCustomGeometry(NSUserDefaults *ud) {
    if (!ud) return NO;
    NSDictionary *saved = [ud dictionaryForKey:kShimPadCustomLayoutKey];
    if (![saved isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *norm = ShimVPadNormalizedGeometry(saved);
    NSDictionary *ctrls = norm[@"controls"];
    if (ctrls.count > 0) return YES;
    if (fabs([norm[@"globalScale"] doubleValue] - 1.0) > 1e-3) return YES;
    if (fabs([norm[@"padAlpha"] doubleValue] - 1.0) > 1e-3) return YES;
    return NO;
}

static inline NSString *ShimVPadResolveStyle(NSUserDefaults *ud, NSString *gameId) {
    if (ShimVPadHasGameOverride(ud, gameId)) {
        NSDictionary *entry = ShimVPadAllGameOverrides(ud)[gameId];
        NSString *st = entry[@"layoutStyle"];
        if ([st isKindOfClass:NSString.class] && st.length) {
            return ShimVPadCanonicalStyle(st);
        }
    }
    return ShimVPadGetGlobalStyle(ud);
}

static inline NSDictionary *ShimVPadResolveGeometry(NSUserDefaults *ud, NSString *gameId) {
    if (ShimVPadHasGameOverride(ud, gameId)) {
        NSDictionary *entry = ShimVPadAllGameOverrides(ud)[gameId];
        return ShimVPadNormalizedGeometry(entry);
    }
    return ShimVPadGetGlobalGeometry(ud);
}

static inline void ShimVPadSaveGlobalStyle(NSUserDefaults *ud, NSString *style) {
    if (!ud) return;
    [ud setObject:ShimVPadCanonicalStyle(style) forKey:kShimPadLayoutKey];
    [ud synchronize];
}

static inline void ShimVPadSaveGlobalGeometry(NSUserDefaults *ud, NSDictionary *geom) {
    if (!ud) return;
    [ud setObject:ShimVPadNormalizedGeometry(geom) forKey:kShimPadCustomLayoutKey];
    [ud synchronize];
}

static inline void ShimVPadClearGlobalGeometry(NSUserDefaults *ud) {
    if (!ud) return;
    [ud removeObjectForKey:kShimPadCustomLayoutKey];
    [ud synchronize];
}

static inline void ShimVPadSaveGameProfile(NSUserDefaults *ud,
                                           NSString *gameId,
                                           NSString *gameName,
                                           NSString *style,
                                           NSDictionary *geom) {
    if (!ud || ![gameId isKindOfClass:NSString.class] || !gameId.length) return;
    NSMutableDictionary *all = [ShimVPadAllGameOverrides(ud) mutableCopy];
    NSDictionary *existing = [all[gameId] isKindOfClass:NSDictionary.class] ? all[gameId] : nil;

    NSString *effStyle = (style != nil)
        ? ShimVPadCanonicalStyle(style)
        : (existing && [existing[@"layoutStyle"] isKindOfClass:NSString.class]
           ? ShimVPadCanonicalStyle(existing[@"layoutStyle"])
           : ShimVPadGetGlobalStyle(ud));

    NSDictionary *baseGeom = geom
        ? ShimVPadNormalizedGeometry(geom)
        : (existing ? ShimVPadNormalizedGeometry(existing) : ShimVPadGetGlobalGeometry(ud));

    NSString *effName = (gameName.length)
        ? gameName
        : ([existing[@"gameName"] isKindOfClass:NSString.class] && [existing[@"gameName"] length]
           ? existing[@"gameName"]
           : gameId);

    all[gameId] = @{
        @"gameName": effName,
        @"layoutStyle": effStyle,
        @"globalScale": baseGeom[@"globalScale"] ?: @(1.0),
        @"padAlpha": baseGeom[@"padAlpha"] ?: @(1.0),
        @"controls": baseGeom[@"controls"] ?: @{},
    };
    [ud setObject:[all copy] forKey:kShimPadPerGameProfilesKey];
    [ud synchronize];
}

static inline void ShimVPadClearGameOverride(NSUserDefaults *ud, NSString *gameId) {
    if (!ud || ![gameId isKindOfClass:NSString.class] || !gameId.length) return;
    NSMutableDictionary *all = [ShimVPadAllGameOverrides(ud) mutableCopy];
    if (all[gameId]) {
        [all removeObjectForKey:gameId];
        if (all.count > 0) {
            [ud setObject:[all copy] forKey:kShimPadPerGameProfilesKey];
        } else {
            [ud removeObjectForKey:kShimPadPerGameProfilesKey];
        }
        [ud synchronize];
    }
}

static inline void ShimVPadClearAllGameOverrides(NSUserDefaults *ud) {
    if (!ud) return;
    [ud removeObjectForKey:kShimPadPerGameProfilesKey];
    [ud synchronize];
}

static inline NSArray<NSDictionary *> *ShimVPadListGameOverrides(NSUserDefaults *ud) {
    NSDictionary *all = ShimVPadAllGameOverrides(ud);
    NSMutableArray<NSDictionary *> *list = [NSMutableArray arrayWithCapacity:all.count];
    [all enumerateKeysAndObjectsUsingBlock:^(id gid, id obj, __unused BOOL *stop) {
        if (![gid isKindOfClass:NSString.class] || ![obj isKindOfClass:NSDictionary.class]) return;
        NSDictionary *d = (NSDictionary *)obj;
        NSString *gName = ([d[@"gameName"] isKindOfClass:NSString.class] && [d[@"gameName"] length]) ? d[@"gameName"] : (NSString *)gid;
        NSString *st = ShimVPadCanonicalStyle(d[@"layoutStyle"]);
        NSDictionary *ctrls = [d[@"controls"] isKindOfClass:NSDictionary.class] ? d[@"controls"] : @{};
        [list addObject:@{
            @"gameId": gid,
            @"gameName": gName,
            @"layoutStyle": st,
            @"customCount": @(ctrls.count),
        }];
    }];
    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult r = [a[@"gameName"] localizedCaseInsensitiveCompare:b[@"gameName"]];
        return (r != NSOrderedSame) ? r : [a[@"gameId"] compare:b[@"gameId"]];
    }];
    return [list copy];
}
