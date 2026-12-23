//
//  AM27LiquidGlassBar.h
//  AM27 Music — iPadOS 26-style Liquid Glass floating mini-player (UIKit simulation)
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface AM27LiquidGlassBar : UIView

/// Native MusicApplication.MiniPlayerViewController.view currently mirrored by this bar.
@property (nonatomic, weak, nullable) UIView *hostView;
@property (nonatomic, assign, getter=isMinimized) BOOL minimized;

- (instancetype)initWithHostView:(UIView *)hostView;
- (void)attachToHostWindow;
- (void)refreshFromHost;
- (void)setMinimized:(BOOL)minimized animated:(BOOL)animated;
- (void)stop;

@end

/// Called from every MiniPlayerViewController hook / refresh walk. Safe to call repeatedly.
void AM27LiquidBarApply(UIView *miniPlayerView);

/// Lightweight layout-time reassert (no BFS / metadata refresh). Safe inside -viewDidLayoutSubviews.
void AM27LiquidBarReassert(UIView *miniPlayerView);

/// Ask the tweak's palette handler to clear/restore the native full-width bottom bar mask
/// behind the floating bar. Safe to call from any main-thread bar update.
void AM27LiquidBarUpdateBottomBackdrop(UIView *hostView, BOOL active);

NS_ASSUME_NONNULL_END
