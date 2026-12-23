//
//  AM27LiquidGlassMiniPlayer.xm
//  Objective-C (Logos / Theos) 调用示例：把 Liquid Glass 悬浮底栏挂到 Music App
//
//  挂载目标：MusicApplication.MiniPlayerViewController 的 view。
//  Apple Music 底部悬浮播放栏由该 VC 的 view 承载，hook 它的 viewDidLoad /
//  viewDidLayoutSubviews 后调用 AM27LiquidBarApply(self.view) 即可（可重复调用）。
//  主工程 Tweak.m 已内置相同挂载逻辑；本文件是独立调用示例，不编入 deb。
//
//  编译：加入主工程 Makefile 的 _FILES，依赖 AM27LiquidGlassBar.h；
//  framework: UIKit MediaPlayer AVKit；链接 substrate。
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <substrate.h>
#import "AM27LiquidGlassBar.h"

static void (*orig_MiniPlayer_viewDidLoad)(UIViewController *self, SEL _cmd);
static void (*orig_MiniPlayer_viewDidLayoutSubviews)(UIViewController *self, SEL _cmd);

static void am27_mini_viewDidLoad(UIViewController *self, SEL _cmd) {
    orig_MiniPlayer_viewDidLoad(self, _cmd);
    // viewDidLoad 时 window 可能还没就绪；AM27LiquidGlassBar 会挂到 host 上，
    // 等 tick 检测到 host.window 后自动迁移到 window 底部居中悬浮。
    AM27LiquidBarApply(self.view);
}

static void am27_mini_viewDidLayoutSubviews(UIViewController *self, SEL _cmd) {
    orig_MiniPlayer_viewDidLayoutSubviews(self, _cmd);
    // 横竖屏、Stage Manager 缩放、底部 safeArea 变化后重新贴合。
    AM27LiquidBarApply(self.view);
}

%ctor {
    Class cls = objc_getClass("MusicApplication.MiniPlayerViewController");
    if (!cls) cls = objc_getClass("MiniPlayerViewController");
    if (!cls) return;
    MSHookMessageEx(cls, @selector(viewDidLoad), (IMP)am27_mini_viewDidLoad, (IMP *)&orig_MiniPlayer_viewDidLoad);
    MSHookMessageEx(cls, @selector(viewDidLayoutSubviews), (IMP)am27_mini_viewDidLayoutSubviews, (IMP *)&orig_MiniPlayer_viewDidLayoutSubviews);
}

/*
 SwiftUI 版接入（可选，对应 Examples/LiquidGlassBarSwiftUI.swift 的 LiquidGlassBarHostController）：

 UIViewController *host = [[NSClassFromString(@"LiquidGlassBarHostController") alloc] init];
 host.view.translatesAutoresizingMaskIntoConstraints = NO;
 host.view.backgroundColor = UIColor.clearColor;
 UIWindow *win = [UIApplication sharedApplication].keyWindow;
 [win addSubview:host.view];
 [NSLayoutConstraint activateConstraints:@[
     [host.view.leadingAnchor constraintEqualToAnchor:win.leadingAnchor],
     [host.view.trailingAnchor constraintEqualToAnchor:win.trailingAnchor],
     [host.view.topAnchor constraintEqualToAnchor:win.topAnchor],
     [host.view.bottomAnchor constraintEqualToAnchor:win.bottomAnchor],
 ]];

 若走集成版 ObjC UIKit 实现（推荐，已镜像原生按钮点击/进度拖动/歌词/待播）则只需上面的
 AM27LiquidBarApply(self.view)，无需再创建 SwiftUI Host。
 */
