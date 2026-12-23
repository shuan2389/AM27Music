//
//  AM27Common.m
//  AM27 Music (M1 v0.1.0) - settings / logging / colour helpers.
//

#import "AM27Common.h"
#import <os/log.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <time.h>

#pragma mark - Logging

static os_log_t gAM27OSLog = NULL;
static dispatch_queue_t gAM27LogQueue = NULL;
static NSString *gAM27LogPath = nil;

static void AM27LogSetupOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gAM27OSLog = os_log_create("com.am27.music", "tweak");
        gAM27LogQueue = dispatch_queue_create("com.am27.music.log", DISPATCH_QUEUE_SERIAL);
        NSArray<NSString *> *cands = @[
            [NSHomeDirectory() stringByAppendingPathComponent:@"am27_music.log"],
            [NSTemporaryDirectory() stringByAppendingPathComponent:@"am27_music.log"],
        ];
        for (NSString *p in cands) {
            if (!p) continue;
            if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
                [[NSFileManager defaultManager] createFileAtPath:p contents:nil attributes:nil];
            }
            if ([[NSFileManager defaultManager] isWritableFileAtPath:p]) {
                gAM27LogPath = p;
                break;
            }
        }
    });
}

static NSString *AM27LogPath(void) {
    AM27LogSetupOnce();
    return gAM27LogPath;
}

void AM27Log(NSString *fmt, ...) {
    @try {
        va_list ap;
        va_start(ap, fmt);
        NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        if (!msg) return;
        AM27LogSetupOnce();
        if (gAM27OSLog) {
            os_log_with_type(gAM27OSLog, OS_LOG_TYPE_DEFAULT, "[AM27] %{public}@", msg);
        }
        NSString *path = gAM27LogPath;
        if (path) {
            // M8 performance: avoid allocating an NSDateFormatter for every log line.
            struct timeval tv;
            gettimeofday(&tv, NULL);
            struct tm tmv;
            localtime_r(&tv.tv_sec, &tmv);
            char ts[24];
            snprintf(ts, sizeof(ts), "%02d:%02d:%02d.%03d",
                     tmv.tm_hour, tmv.tm_min, tmv.tm_sec, (int)(tv.tv_usec / 1000));
            NSString *line = [NSString stringWithFormat:@"[%s] %@\n", ts, msg];
            dispatch_async(gAM27LogQueue, ^{
                @try {
                    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
                    unsigned long long size = [attrs fileSize];
                    // 1 MB cap: truncate and keep writing so new diagnostic lines are never lost.
                    int flags = O_WRONLY | O_APPEND | O_CREAT;
                    if (size > 1024 * 1024) flags = O_WRONLY | O_TRUNC | O_CREAT;
                    int fd = open(path.UTF8String, flags, 0644);
                    if (fd >= 0) {
                        NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
                        if (d.length > 0) {
                            ssize_t ignored = write(fd, d.bytes, d.length);
                            (void)ignored;
                        }
                        close(fd);
                    }
                } @catch (NSException *e) {
                    // never let logging crash Music
                }
            });
        }
    } @catch (NSException *e) {
        // never let logging crash Music
    }
}

void AM27LogException(NSString *site, NSException *e) {
    static NSMutableDictionary<NSString *, NSNumber *> *counts = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ counts = [NSMutableDictionary dictionary]; });
    @synchronized (counts) {
        NSInteger n = [counts[site] integerValue] + 1;
        counts[site] = @(n);
        if (n <= 5) {
            AM27Log(@"EXC %@: %@ reason=%@ (will silence repeats after 5)", site,
                    e.name ?: @"?", e.reason ?: @"?");
        }
    }
}

#pragma mark - Colours

UIColor *AM27AccentBlueColor(void) {
    // iOS system blue: #007AFF (light) / #0A84FF (dark)
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithRed:10.0 / 255.0 green:132.0 / 255.0 blue:255.0 / 255.0 alpha:1.0];
        }
        return [UIColor colorWithRed:0.0 green:122.0 / 255.0 blue:255.0 / 255.0 alpha:1.0];
    }];
}

UIColor *AM27TintSurfaceColor(void) {
    // "着色" style: opaque blue-leaning surface (approximation of the 27.x tinted look).
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithRed:15.0 / 255.0 green:33.0 / 255.0 blue:61.0 / 255.0 alpha:1.0]; // #0F213D
        }
        return [UIColor colorWithRed:230.0 / 255.0 green:240.0 / 255.0 blue:255.0 / 255.0 alpha:1.0]; // #E6F0FF
    }];
}

#pragma mark - Settings

@interface AM27Settings ()
@property (nonatomic, copy, readwrite) NSString *sourcePath;
@end

@implementation AM27Settings

+ (instancetype)shared {
    static AM27Settings *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[AM27Settings alloc] init];
        [s reload];
    });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _enabled = YES;
        _safeMode = NO;
        _accentBlue = YES;
        _appearanceEnabled = YES;
        _appearanceStyle = AM27AppearanceStyleGlass;
        _coverBackground = YES;
        _pinnedEnabled = YES;
        _artistPageEnabled = YES;
        _lyricsLandscapeEnabled = YES;
        _liquidBarEnabled = NO; // v0.9.20: native frosted-glass mini player is the default again
        _sourcePath = @"(defaults)";
    }
    return self;
}

static BOOL AM27BoolValue(NSDictionary *d, NSString *key, BOOL def) {
    id v = d[key];
    if (!v) return def;
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    if ([v isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)v lowercaseString];
        if ([s isEqualToString:@"1"] || [s isEqualToString:@"true"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"on"]) return YES;
        if ([s isEqualToString:@"0"] || [s isEqualToString:@"false"] || [s isEqualToString:@"no"] || [s isEqualToString:@"off"]) return NO;
    }
    return def;
}

- (void)reload {
    @try {
        // Reset to defaults first.
        self.enabled = YES;
        self.safeMode = NO;
        self.accentBlue = YES;
        self.appearanceEnabled = YES;
        self.appearanceStyle = AM27AppearanceStyleGlass;
        self.coverBackground = YES;
        self.pinnedEnabled = YES;
        self.artistPageEnabled = YES;
        self.lyricsLandscapeEnabled = YES;
        self.liquidBarEnabled = NO; // v0.9.20: force native frosted-glass bottom bar
        self.sourcePath = @"(defaults)";

        NSArray<NSString *> *cands = @[
            @"/var/mobile/Library/Preferences/com.am27.music.plist",
            @"/var/jb/var/mobile/Library/Preferences/com.am27.music.plist",
            [NSHomeDirectory() stringByAppendingPathComponent:@"AM27Music.plist"],
            [NSTemporaryDirectory() stringByAppendingPathComponent:@"AM27Music.plist"],
        ];
        // M8: settings can be edited in either /var/mobile or /var/jb by the
        // PreferenceBundle / Filza. Pick the most recently modified valid plist.
        NSDictionary *d = nil;
        NSString *used = nil;
        NSDate *newest = nil;
        for (NSString *p in cands) {
            if (!p) continue;
            if (![[NSFileManager defaultManager] fileExistsAtPath:p]) continue;
            NSDictionary *tmp = [NSDictionary dictionaryWithContentsOfFile:p];
            if (![tmp isKindOfClass:[NSDictionary class]]) {
                AM27Log(@"settings: %@ exists but is not a valid plist dictionary, ignored", p);
                continue;
            }
            NSDate *mod = [[[NSFileManager defaultManager] attributesOfItemAtPath:p error:nil] fileModificationDate];
            if (!mod) mod = [NSDate distantPast];
            if (!d || [mod compare:newest] == NSOrderedDescending) {
                d = tmp;
                used = p;
                newest = mod;
            }
        }
        if (!d) {
            self.sourcePath = @"(defaults)";
            return;
        }
        self.sourcePath = used ?: @"(plist)";
        self.enabled = AM27BoolValue(d, @"Enabled", YES);
        self.safeMode = AM27BoolValue(d, @"SafeMode", NO);
        self.accentBlue = AM27BoolValue(d, @"AccentBlue", YES);
        self.appearanceEnabled = AM27BoolValue(d, @"AppearanceEnabled", YES);
        self.coverBackground = AM27BoolValue(d, @"CoverBackground", YES);
        self.pinnedEnabled = AM27BoolValue(d, @"PinnedEnabled", YES);
        self.artistPageEnabled = AM27BoolValue(d, @"ArtistPageEnabled", YES);
        self.lyricsLandscapeEnabled = AM27BoolValue(d, @"LyricsLandscapeEnabled", YES);
        // v0.9.20: the custom floating Liquid Glass bar was rolled back per user request.
        // Ignore any stale LiquidBarEnabled=YES persisted by older versions so the native
        // Apple Music frosted-glass mini player is always restored untouched.
        BOOL staleLiquid = AM27BoolValue(d, @"LiquidBarEnabled", NO);
        self.liquidBarEnabled = NO;
        if (staleLiquid) {
            AM27Log(@"settings: stale LiquidBarEnabled=YES ignored (v0.9.20 rolled back to native frosted-glass bottom bar)");
        }

        id style = d[@"AppearanceStyle"];
        if ([style isKindOfClass:[NSString class]]) {
            NSString *s = [(NSString *)style lowercaseString];
            if ([s hasPrefix:@"tint"] || [s hasPrefix:@"color"] || [s containsString:@"着色"]) {
                self.appearanceStyle = AM27AppearanceStyleTint;
            } else {
                self.appearanceStyle = AM27AppearanceStyleGlass;
            }
        } else if ([style isKindOfClass:[NSNumber class]]) {
            self.appearanceStyle = [style integerValue] == 1 ? AM27AppearanceStyleTint : AM27AppearanceStyleGlass;
        }
    } @catch (NSException *e) {
        AM27LogException(@"Settings.reload", e);
    }
}

- (NSString *)summary {
    return [NSString stringWithFormat:@"version=%s enabled=%d safeMode=%d accentBlue=%d appearanceEnabled=%d appearanceStyle=%@ coverBackground=%d pinnedEnabled=%d artistPageEnabled=%d lyricsLandscapeEnabled=%d liquidBarEnabled=%d source=%@ log=%@",
            AM27_VERSION_STRING, self.enabled, self.safeMode, self.accentBlue,
            self.appearanceEnabled,
            self.appearanceStyle == AM27AppearanceStyleTint ? @"tint" : @"glass",
            self.coverBackground, self.pinnedEnabled, self.artistPageEnabled, self.lyricsLandscapeEnabled,
            self.liquidBarEnabled,
            self.sourcePath, AM27LogPath() ?: @"(none)"];
}

@end