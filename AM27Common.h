//
//  AM27Common.h
//  AM27 Music (M8 v0.9.35) - shared settings / logging / colour helpers.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, AM27AppearanceStyle) {
    AM27AppearanceStyleGlass = 0, // 半透明（UIBlurEffect / 系统材质）
    AM27AppearanceStyleTint  = 1, // 着色（不透明蓝调底色）
};

#define AM27_VERSION_STRING "0.9.35"

/// Settings are read from a plist; every M1 feature has its own switch.
/// Keys: Enabled, SafeMode, AccentBlue, AppearanceEnabled, AppearanceStyle, CoverBackground, PinnedEnabled, ArtistPageEnabled, LyricsLandscapeEnabled, LiquidBarEnabled.
/// M8: the same plist is edited by the AM27 Music PreferenceBundle in Settings and reloaded live via Darwin notification.
@interface AM27Settings : NSObject
@property (nonatomic, assign) BOOL enabled;            // master switch (default YES)
@property (nonatomic, assign) BOOL safeMode;           // safe mode: install no hooks (default NO)
@property (nonatomic, assign) BOOL accentBlue;         // feature: blue accent colour (default YES)
@property (nonatomic, assign) BOOL appearanceEnabled;  // feature: glass / tinted surfaces (default YES)
@property (nonatomic, assign) BOOL coverBackground;     // feature (M2): full-page cover-colour backdrop (default YES)
@property (nonatomic, assign) BOOL pinnedEnabled;       // feature (M3): pin button + pinned shelf (default YES)
@property (nonatomic, assign) BOOL artistPageEnabled;   // feature (M4): artist name wordmark in native page header (default YES)
@property (nonatomic, assign) BOOL lyricsLandscapeEnabled; // feature (M5): landscape artwork blends into lyrics panel (default YES)
@property (nonatomic, assign) BOOL liquidBarEnabled; // DEPRECATED v0.9.23: floating bar removed; native frosted-glass mini player restored (always NO)
@property (nonatomic, assign) AM27AppearanceStyle appearanceStyle; // glass (default) or tint
@property (nonatomic, copy, readonly) NSString *sourcePath;        // which plist was loaded

+ (instancetype)shared;
- (void)reload;
- (NSString *)summary;
@end

/// Logging: os_log subsystem "com.am27.music" + append to am27_music.log.
void AM27Log(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
void AM27LogException(NSString *site, NSException *_Nullable e);

/// Colours (dynamic light/dark).
UIColor *AM27AccentBlueColor(void);
UIColor *AM27TintSurfaceColor(void);

/// Implemented in Tweak.m: re-apply / restore accent, surfaces and nav bars for current settings.
void AM27RefreshAll(void);

NS_ASSUME_NONNULL_END