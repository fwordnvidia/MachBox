#ifndef MC_I18N_H
#define MC_I18N_H

#import <Foundation/Foundation.h>

static NSString *const kMCAppLanguageKey = @"MCAppLanguage";
static NSString *const MCAppLanguageDidChangeNotification = @"MCAppLanguageDidChangeNotification";

static inline NSString *MCAppLanguageMode(void) {
    NSString *raw = [[NSUserDefaults standardUserDefaults] stringForKey:kMCAppLanguageKey];
    NSString *lower = raw.lowercaseString;
    if ([lower isEqualToString:@"zh"] || [lower isEqualToString:@"en"]) {
        return lower;
    }
    return @"auto";
}

static inline BOOL MCIsChineseUI(void) {
    NSString *mode = MCAppLanguageMode();
    if ([mode isEqualToString:@"zh"]) return YES;
    if ([mode isEqualToString:@"en"]) return NO;
    NSString *pref = [NSLocale preferredLanguages].firstObject.lowercaseString ?: @"en";
    return [pref hasPrefix:@"zh"];
}

static inline NSString *MCLoc(NSString *zh, NSString *en) {
    return MCIsChineseUI() ? zh : en;
}

static inline void MCSetAppLanguageMode(NSString *mode) {
    NSString *lower = mode.lowercaseString;
    NSString *norm = ([lower isEqualToString:@"zh"] || [lower isEqualToString:@"en"]) ? lower : @"auto";
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:norm forKey:kMCAppLanguageKey];
    [ud synchronize];
    [NSNotificationCenter.defaultCenter postNotificationName:MCAppLanguageDidChangeNotification object:norm];
}

#endif
