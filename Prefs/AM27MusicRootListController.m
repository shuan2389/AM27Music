#import "AM27MusicRootListController.h"
#import <Preferences/PSSpecifier.h>
#import <notify.h>

// AM27 Music M8 preference bundle.
// Reads/writes the same plist files the Music tweak reads, bypassing cfprefsd cache
// differences between rootless /var/jb and /var/mobile paths. After every change it
// posts a Darwin notification so a running Music app reloads and re-applies live.

static NSString * const kAM27PrefsDomain = @"com.am27.music";
static NSString * const kAM27PrefsChangedNote = @"com.am27.music.prefsChanged";

static NSArray<NSString *> *AM27PrefsCandidatePaths(void) {
    return @[
        @"/var/mobile/Library/Preferences/com.am27.music.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.am27.music.plist",
    ];
}

static NSDictionary *AM27PrefsDefaults(void) {
    return @{
        @"Enabled": @YES,
        @"SafeMode": @NO,
        @"AccentBlue": @YES,
        @"AppearanceEnabled": @YES,
        @"AppearanceStyle": @"glass",
        @"CoverBackground": @YES,
        @"PinnedEnabled": @YES,
        @"ArtistPageEnabled": @YES,
        @"LyricsLandscapeEnabled": @YES,
        @"LiquidBarEnabled": @NO, // v0.9.20: native frosted-glass bottom bar restored
    };
}

static NSMutableDictionary *AM27PrefsRead(void) {
    NSMutableDictionary *result = [AM27PrefsDefaults() mutableCopy];
    NSString *bestPath = nil;
    NSDictionary *bestDict = nil;
    NSDate *bestDate = nil;
    for (NSString *path in AM27PrefsCandidatePaths()) {
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        if (!attrs) continue;
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        NSDate *m = attrs[NSFileModificationDate] ?: [NSDate distantPast];
        if (!bestDict || [m compare:bestDate] == NSOrderedDescending) {
            bestDict = d;
            bestPath = path;
            bestDate = m;
        }
    }
    (void)bestPath;
    if (bestDict) [result addEntriesFromDictionary:bestDict];
    // v0.9.20: floating Liquid Glass bar removed; always persist NO so stale YES is cleared.
    result[@"LiquidBarEnabled"] = @NO;
    // Normalize the style value to the string used by the list specifier.
    id style = result[@"AppearanceStyle"];
    if ([style isKindOfClass:[NSNumber class]]) {
        result[@"AppearanceStyle"] = [style integerValue] == 1 ? @"tint" : @"glass";
    } else if (![style isKindOfClass:[NSString class]]) {
        result[@"AppearanceStyle"] = @"glass";
    }
    return result;
}

static BOOL AM27PrefsWrite(NSDictionary *prefs) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    if (!data) return NO;
    BOOL wroteAny = NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in AM27PrefsCandidatePaths()) {
        NSString *dir = [path stringByDeletingLastPathComponent];
        // Prefer existing directories; only create the rootless canonical directory if needed.
        if (![fm fileExistsAtPath:dir]) {
            if (![path containsString:@"/var/jb/"]) continue;
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        }
        if (![fm isWritableFileAtPath:dir]) continue;
        if ([data writeToFile:path atomically:YES]) {
            [fm setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:path error:nil];
            wroteAny = YES;
        }
    }
    return wroteAny;
}

static void AM27PrefsNotifyChanged(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFNotificationName)kAM27PrefsChangedNote,
                                         NULL, NULL, YES);
}

@implementation AM27MusicRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return [specifier propertyForKey:@"default"];
    NSDictionary *prefs = AM27PrefsRead();
    id value = prefs[key];
    if (value == nil) value = [specifier propertyForKey:@"default"];
    return value;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return;
    NSMutableDictionary *prefs = AM27PrefsRead();
    if (value != nil) prefs[key] = value;
    else [prefs removeObjectForKey:key];
    AM27PrefsWrite(prefs);
    NSLog(@"[AM27Prefs] set %@=%@", key, value);
    AM27PrefsNotifyChanged();
}

- (void)resetSettings {
    [self resetSettings:nil];
}

- (void)resetSettings:(id)sender {
    AM27PrefsWrite(AM27PrefsDefaults());
    NSLog(@"[AM27Prefs] reset to defaults");
    [self reloadSpecifiers];
    AM27PrefsNotifyChanged();
}

@end
