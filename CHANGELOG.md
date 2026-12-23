# AM27 Music — v0.9.35（侧边栏收起/打开动效：补底色 + 重排软化 + render 顺序修正）

面向 iPad Pro 2021（M1 / arm64e）、iPadOS 16.4.1、Dopamine rootless 的 Apple Music 改造插件。
坚持「逐页 hook 增量外挂」：不替换系统 App、不删改原视图，用运行时 hook 在外层套主题与背景；每个改造点独立开关，失败回退原界面。

- 包名：`com.am27.music`
- 版本：`0.9.35`（v0.9.34 录屏逐帧取证：侧边栏展开（1389→1068.5）时内容宽度瞬间变为最终值、整列平滑右移，右侧露出白色窗口背景；滑动结束后停顿约 0.17s，在 +0.53s 出现第二次整体重排（hero 高度 +64pt、整页内容下移 64pt），观感“停顿一下再重排”。v0.9.35：① 展开期间把 `MusicApplication.SplitViewController.view` 背景临时设为页面基色并 0.8s 后还原，填补右侧白色空隙；② 展开动画稳定后（0.40s）截一张页面快照，在原生 completion 二次重排时刻（0.55s）以 0.22s 淡出揭开新布局，消除硬跳；③ `AM27PageApplyInner` 把宽度变化判定/`AM27NoteArtistPageResize` 提前到 `AM27ApplyArtistNavTransparency` 之前，首次 claim 即处于 resize hold 并继承遮罩状态（不再 keep=0）；④ 收起方向不启用快照/底色，保持原有平滑收起；⑤ v0.9.34 的 resize hold、滚动即时恢复、几何滞回、v0.9.33 宽屏 hero 0.92 上限、v0.9.32 栈顶 owner、v0.9.31 自愈接管、v0.9.30 下拉不断流、v0.9.29 动态封面 HLS、v0.9.21 底栏/页头、v0.9.20 原生毛玻璃底栏与 v0.9.17 防 0x8BADF00D 全部保留。）
- 首选设置入口：系统「设置 → AM27 Music」（PreferenceBundle，修改后回到音乐 App 即时生效）
- 设置文件：`/var/jb/var/mobile/Library/Preferences/com.am27.music.plist`（同时兼容 `/var/mobile/Library/Preferences/com.am27.music.plist`，重载时取最近修改的合法 plist）
- 置顶数据：`/var/jb/var/mobile/Library/Preferences/com.am27.music.pins.plist`（插件自己的文件，卸载由 postrm 清理）
- 页面封面基色缓存：`/var/jb/var/mobile/Library/Preferences/com.am27.music.covercolors.plist`（按 `类型|标题` 存最终基色，跨重启复用；不可写时回退沙盒 `Library/Preferences/` 或临时目录；卸载由 postrm 清理）
- 安装位置：
  - `/var/jb/Library/MobileSubstrate/DynamicLibraries/AM27Music.dylib` + `AM27Music.plist`
  - `/var/jb/Library/PreferenceBundles/AM27MusicPrefs.bundle`
  - `/var/jb/Library/PreferenceLoader/Preferences/AM27Music.plist`
- 过滤目标：仅 `com.apple.Music`（设置面板由 PreferenceLoader 在系统「设置」加载）
- 依赖框架：Foundation、UIKit、CoreImage、AVFoundation、MediaPlayer、AVKit；设置面板使用 Preferences.framework（PreferenceLoader）

---

## 1. 已实现（实现清单）

### M1（0.1.0，已在 0.2.0 保留）

| 改造点 | 开关（plist 键） | 默认 | 实现方式 |
|---|---|---|---|
| 骨架：运行时查类 + `MSHookMessageEx` + 延迟重试（最多 31 次 × 0.5s） | `Enabled` / `SafeMode` | 开 / 关 | 字符串类名查找，类或方法不存在就跳过并记日志（原界面不变） |
| 蓝强调色：#007AFF（浅）/ #0A84FF（深） | `AccentBlue` | 开 | `-[UIWindow setTintColor:]` 强制改蓝；`MusicApplication.Window -layoutSubviews`、`SidebarMenuViewController -viewDidLoad`、`MiniPlayerViewController -viewDidLoad`（含播放/切歌按钮）、`NowPlayingViewController` / `MusicNowPlayingControlsViewController -viewDidLoad`、`MusicApplication.NavigationBar -layoutSubviews` 补色 |
| 外观材质：半透明 / 着色 | `AppearanceEnabled` + `AppearanceStyle`（`glass` / `tint`） | 开 / `glass` | `PaletteContainerView -layoutSubviews` 插入底层材质层（glass=`UIBlurEffect` 深色毛玻璃；tint=蓝调不透明底色 #0F213D/#E6F0FF）并临时清空原 `backgroundView` 底色；`MiniPlayerViewController` 清自身底色让材质透出；`NavigationBar` 用 `UINavigationBarAppearance` 应用（v0.9.2 起顶栏/底栏恢复系统原生外观，不再覆盖背景色或材质） |
| 防御式 | — | — | 每个 hook 套 `@try/@catch`，异常直接调用原方法、5 次后静默；改前记原值、关开关可恢复 |
| 日志 | — | 开 | `os_log`（subsystem `com.am27.music`，category `tweak`，前缀 `[AM27]`）+ 文件 `am27_music.log`（Music 数据容器根目录 `NSHomeDirectory()`，上限 1MB；不可写退回临时目录）。启动日志首行打印 `source=`（生效设置路径）与 `log=`（日志路径） |

### M2（0.2.0 新增）

| 改造点 | 开关（plist 键） | 默认 | 实现方式 |
|---|---|---|---|
| 整页封面取色背景 | `CoverBackground` | 开 | 用 **CALayer**（`CAGradientLayer` 纵向 3 段渐变：封面主色 → 中间色 → 深色；其上叠 64px `CIGaussianBlur` 后的封面图层，opacity 0.40/浅色 0.22）插到页面根视图 `layer` 的最底层，**不往 `subviews` 里塞视图**（避免打乱容器 VC 的子视图顺序）。覆盖页面（v0.9.2 起）：<br>① **专辑 / 歌单详情**：扫描运行时类名前缀 `_TtGC16MusicApplication29ContainerDetailViewController`（2 个 Swift 泛型特化类：Album / Playlist），hook `viewDidLoad` + `viewDidLayoutSubviews`，按类保存各自原始 IMP；`viewDidLoad` 里的套背景延后到下一个主队列回合，避免在 VC 自身构建视图期间改动层级；<br>② **目录歌手页**：`MusicApplication.JSDrivenViewController` 且 `AM27JSDrivenIsArtistPage(vc)` 为真时应用；<br>现在听 / 浏览 / 搜索 / 资料库 / 最近添加不套背景，保持系统原生样式。<br>取色流程：只扫描**纯 `UIImageView` 且 `image != nil`** 的可见封面（≥64pt、位于页面顶部 75% 区域、跳过导航栏/迷你播放器/材质容器/Video 视图；**不再用 `CFGetTypeID` 探测 `layer.contents`**）→ 自绘 24×24 位图取色（v0.9.4 新版系统音乐风格：用全图平均亮度决定明暗，彩色封面取最强色相簇，灰阶/黑白封面保持低饱和中性灰；不再强制提亮/拉高饱和）→ 主线程同步算基色并立即套渐变，后台队列只生成模糊封面（不再改变颜色）；浅色模式顶部保留封面色调与暗度，中下部渐淡保证黑色文字可读。首次选中封面后锁定不再换图；前 18 次每 0.06s 快速重试（之后 0.20s，最多 48 次）；同页再次进入使用色缓存直接套色（v0.9.5：基色缓存落盘跨重启有效，并且优先读取原生 `MPArtworkCatalog` 预计算颜色 / `MPArtworkColorAnalyzer`，本地 24×24 主色簇作为校验与兜底；模型可用时还会从 catalog token 的模板 URL 拉取 160px 缩略图先算首帧色，日志 `source=native-thumb|local-thumb`，不必等 2000px 头图下载完）；`AM27PageApply` 带重入保护。终色就绪前不清 root/列表背景（避免透明根露出空白窗），确认基色后先套渐变再清底。 |
| 清底让背景透出 | 随 `CoverBackground` | — | 活动时递归遍历页面视图树（≤4000 个视图），把**可见、不透明（背景 alpha ≥ 0.6）、可见面积 ≥ 页面 0.3%、尺寸 ≥ 24×24pt** 的容器 / 单元格 / 内容视图 / 滚动视图 / UICollectionView 的 `backgroundColor` 临时清空（含 `UICollectionView`/cell 的 `backgroundView`），并清掉所有子 VC 的 view 及 `setViewBackgroundColor:`（清一次并记原值）；跳过图片/标签/控件/导航栏/材质视图/视频与封面占位类，避免误伤。新建/回收 cell 由 `setBackgroundConfiguration:` 在调用原实现前清除底色，并配合主队列异步的透明维护（页面初次布局、缩放停止、滚动节流；不在 layout/setter 回调中改层级）；关闭开关时按记录逐项恢复原背景色。v0.9.5 新增窄域 `UICollectionReusableView/UITableViewCell/UITableViewHeaderFooterView -didMoveToWindow`（仅在目标类自己实现该方法时安装，继承自 UIView 时记 `hook skipped ... global superclass hook avoided` 并安全跳过，避免全局父类 hook）在进入窗口时同步清该容器外壳 + 有界深子树（预算 240），`UIViewController -addChildViewController:` / `-viewWillAppear:` 在懒加载子 VC（About / JSBiography / JSLoading）显示前清其根背景并补扫；滚动快扫加深到可见 cell 子树，滚动中全量通道每 0.08s 周期触发（不防抖）+ 滚动停顿后 0.12/0.32/0.62/1.05s 补扫；**不恢复** v0.9.2 的全局 `UIView setBackgroundColor` / `CALayer setBackgroundColor` / 全局 `UIView didAddSubview`/`didMoveToWindow` / cell/list `layoutSubviews` 递归清底。 |

页面识别范围（M2，v0.9.2 收窄）：

- `_TtGC16MusicApplication29ContainerDetailViewController…`（专辑详情、歌单详情）
- `MusicApplication.AlbumDetailViewController`、`MusicApplication.PlaylistDetailViewController`（兜底类名）
- `MusicApplication.JSDrivenViewController` 且 `AM27JSDrivenIsArtistPage(vc)` 为真的**歌手页**
- 其余页面（现在就听、浏览、搜索、资料库、最近添加等）不套背景，保持系统原生样式。

### M3（0.3.0 新增）

| 改造点 | 开关（plist 键） | 默认 | 实现方式 |
|---|---|---|---|
| 置顶按钮（歌单 / 专辑 / 艺人） | `PinnedEnabled` | 开 | 在 `PlaylistDetailViewController`、`AlbumDetailViewController`、目录艺人页（`JSDrivenViewController` 且 `isArtistPromotionalLayoutStyle=YES` 或含 `PromotionalParallaxViewController` 子 VC）的外挂自绘圆形按钮（SF Symbol `pin` / `pin.fill`，与导航栏同高、位于原有分享/收藏/更多按钮左侧）；点一下置顶、再点取消。标题依次取：`-title` → `MPModelPlaylist.name` / `MPModelAlbum.title` / `MPModelArtist.name`（运行时按 ivar 类型读取）→ 页面顶部最大 `UILabel` / 头部 `accessibilityLabel` 兜底。 |
| 自己的存储 | 随 `PinnedEnabled` | — | 写入独立 plist `com.am27.music.pins.plist`（数组，每项 `{type: playlist/album/artist, title}`），优先 `/var/jb/var/mobile/Library/Preferences/`，不可写时回退 `/var/mobile/...` → 沙盒 `Library/Preferences/` → 临时目录；不动原 App 数据库，不写账号/DRM 相关。 |
| 自绘置顶栏（「现在就听」顶部） | 随 `PinnedEnabled` | — | 在 `JSListenNowTabViewController` 根视图顶部（导航栏下方）挂自绘横向滚动条：半透明毛玻璃底 + 每个置顶项一个胶囊（类型图标 + 标题 + `×`）；**点胶囊直接跳回原歌单/专辑/艺人页**（见 M3.1），点 `×` 直接取消置顶。无置顶项时整条隐藏；新增/取消后立即刷新按钮高亮与置顶栏。 |
| 持久化与卸载零残留 | — | — | 置顶记录独立 plist，强杀/重启后仍保留；`layout/DEBIAN/postrm` 在卸载/清除时删除该 plist；关闭开关或卸载后原 App 界面与资料库零改动。 |

### M3.1（0.3.4 新增）

| 改造点 | 开关（plist 键） | 默认 | 实现方式 |
|---|---|---|---|
| 置顶胶囊直达原页面 | 随 `PinnedEnabled` | — | 插件在当前 App 会话内**强引用保存**已置顶页面的原详情 VC（`PlaylistDetailViewController` / `AlbumDetailViewController` / 目录艺人 `JSDrivenViewController`，按 `type + title` 索引）。点置顶栏胶囊时：找到当前窗口可见的详情导航控制器（右栏面积最大的 `UINavigationController`），把原 VC 实例重新 `pushViewController` 回栈（若已在栈中则 `popToViewController`），走的还是原 App 页面与数据，不新建第二套页面/播放状态；push 后 0.15s 重新应用 M2 封面背景与 pin 定位。取消置顶时释放对应 VC 引用；关闭 `PinnedEnabled` 时释放全部引用，不残留。 |
| 重启后的回退 | 随 `PinnedEnabled` | — | 强杀/重启音乐后内存里的原 VC 实例不存在；此时点胶囊回退为原操作面板（「取消置顶 / 关闭」），面板文案提示「重启后需先进入该页面一次，之后即可点击直达」。重新进入一次原页面（置顶状态仍在）即可重新登记实例，本次会话内恢复直达。置顶 plist 格式未改动，旧置顶项升级后可直接复用。 |

说明：M3.1 先采用「同会话保留原 VC 实例」的零侵入方案，不调用签名未确认的 `MPModel*NavigationHandler` 私有 block，也不改原 App 数据库。跨重启持久直达（需要序列化模型/稳定路由）列为后续增强。

### M4（0.4.2 重做）

| 改造点 | 开关（plist 键） | 默认 | 实现方式 |
|---|---|---|---|
| 原生播放按钮 / Latest Release 恢复 | — | 原生 | v0.4.0–0.4.1 的自绘大播放按钮与「最新发行」胶囊全部移除，不再隐藏或替换原生 `MusicPageHeaderPlayButton`、原生 `Latest Release` 标题，完全使用 Apple Music 原界面。 |
| 歌手专属名字 Logo | `ArtistPageEnabled` | 开 | 接入原生 `MusicApplication.PageHeaderContentView` / `PageHeaderContentViewController`：读取原生歌手名，按歌手名哈希从系统已安装字体中稳定选取一款签名/展示字体，用 CoreText/UIKit 渲染透明底白色字标图片，再写回同一原生头部容器（临时清空原生纯文字 `title` 防重复，离开/关闭开关时恢复）。字标随原生头部视差、折叠与布局，不使用悬浮 overlay，不打包字体或版权资源。 |
| 独立开关与隔离 | `ArtistPageEnabled` | 开 | 在 `AM27PageApplyInner` 中与 M2/M3 开关并列判断，可与封面背景、置顶功能任意组合；关闭后 `AM27ArtistTeardown` 移除字标并恢复原生标题；失败或找不到原生头部时保持原界面并记 `artist logo miss`。 |
| 横屏无边框播放页（M5/M6） | `LyricsLandscapeEnabled` | 开 | 横屏正在播放页：复用原生 `MusicArtworkComponentImageView` / `ArtworkComponentVideoView`（动态封面保持原生播放），用 transform 放大到满屏左侧全出血、去圆角、右侧 54%→96% 羽化透明蒙版，并在右缘叠加实时 `UIVisualEffectView` 模糊带；底部铺全屏封面模糊环境层；歌词页仅透明化 `MusicNowPlayingLyricsViewController` 根背景/圆角/边框并隐藏独立的非视图背景层，不触碰任何歌词 UIView 层级，叠加很轻的右侧可读性渐变。竖屏/退出/关闭开关完整恢复 transform、蒙版、裁剪与隐藏状态。 |

### M8（0.9.0 收尾）

| 改造点 | 实现方式 |
|---|---|
| 设置面板 | 新增 `Prefs/` 子工程构建 `AM27MusicPrefs.bundle`，通过 PreferenceLoader 在系统「设置」增加「AM27 Music」入口；分组开关覆盖 `Enabled / SafeMode / AccentBlue / AppearanceEnabled / AppearanceStyle / CoverBackground / PinnedEnabled / ArtistPageEnabled / LyricsLandscapeEnabled`，并带「恢复默认设置」按钮与中文说明 footer。 |
| 即时生效 | 面板直接读写与 tweak 相同的 plist 文件（避免 rootless 下 cfprefsd 路径缓存差异），每次修改后发 Darwin 通知 `com.am27.music.prefsChanged`；Music 进程监听后立刻 `reload` + `AM27RefreshAll`，不用切后台/重开就应用或恢复。 |
| 路径一致性 | `AM27Settings reload` 从 `/var/mobile/...` 与 `/var/jb/...` 两个候选 plist 中取**最近修改**的合法字典，面板写入时同步写两份（存在可写目录时），Filza 手改任一文件也能生效。 |
| 性能优化 | `AM27Log` 时间戳由每次创建 `NSDateFormatter` 改为 `gettimeofday + localtime_r + snprintf`，降低高频日志路径的 Objective-C 对象分配；设置热重载走 Darwin 通知主队列异步刷新，不在布局热路径里反复读盘。 |
| 回归与文档 | 本 README 更新为 v0.9.0 定稿：安装/升级、卸载/回滚、紧急恢复、设置面板、性能说明、M8 全量回归清单与未实现清单统一收口。 |

### v0.9.1 热修（滚动卡顿 / 偶发闪退 / 顶栏底栏割裂）

| 问题 | 根因 | 修复 |
|---|---|---|
| 滑动页面掉帧明显 | 旧逻辑在 `UIScrollView setContentOffset:` 每帧调度整页 `AM27PageApply`，同时 0.25s 定时器持续整页巡检；`UICollectionView/UIScrollView layoutSubviews` 与 cell `layoutSubviews` 每次都做 4000 视图 DFS + `convertRect:`；`AM27ProbeDarkViews` 调试扫描也在主线程跑。 | 删除滚动 hook 与 0.25s 定时器；整页清底改为每页/每次尺寸变化只做一次深扫（`deepCleared + deepClearSize`）；滚动回收 cell 交给轻量 `AM27ClearCellLight`（深度 ≤3、预算 60 视图、无坐标转换）；列表布局只处理可见 cell；删除 darkprobe 扫描；封面查找与取色按状态节流（最多 12 次重试）。 |
| 偶发闪退 | 频繁触发的视图层级改动 + cell 背景写入叠加；后台线程使用 `UIGraphicsImageRenderer`/UIKit 绘图像素存在线程安全风险；动态色 `CGColor` 偶发为空时直接 `CGColorGetAlpha`。 | 去掉全局逐帧扫描与同步清底风暴；模糊图改为纯 `CGContext` + `CIImage/CIContext` 生成（后台队列不碰 UIKit 绘图）；新增 `AM27ColorAlpha` 安全判空；后台取色加 `@autoreleasepool` 并降到 utility QoS。 |
| 顶栏/底栏颜色与主界面割裂 | 顶栏仍用白色系统毛玻璃；底栏 `PaletteContainerView` 用深色 `UIBlurEffect`，和封面取色页面完全是两套颜色；`PaletteContainerView` 原生 `gradientLayer/destOverLayer` 还叠了一层灰雾。 | 页面取色完成后把三色渐变的首色传给 `MusicApplication.NavigationBar`（不透明、无缝、无分隔线），末色传给 `PaletteContainerView` 作为实色底；同时隐藏原生 palette 渐变层并在关闭开关/离开取色页面时恢复；缓存页面返回时会重新认领顶底栏颜色。 |
| 说明 | — | 上述性能/配色修复会随 `CoverBackground` 开关一起启用/恢复；关闭后顶底栏回到原系统外观。 |

### v0.9.2 热修（背景范围收窄 / 顶底栏恢复原生 / 专辑滚动闪退）

| 问题 | 根因 | 修复 |
|---|---|---|
| 顶栏/底栏仍有背景色，与原生割裂 | v0.9.1 把页面渐变色同步到了 `NavigationBar` 与 `PaletteContainerView`，并覆盖原生渐变层。 | 撤销顶栏/底栏的页面取色与材质覆盖：`NavigationBar` 恢复原始 `UINavigationBarAppearance`（保留蓝强调色按钮），`PaletteContainerView` 恢复原生背景与 `gradientLayer/destOverLayer`，`MiniPlayerViewController` 恢复原始背景；不再在页面取色后改顶底栏。 |
| 现在就听/浏览/搜索等页面也出现取色背景 | `AM27IsCoverPageVC` 把全部 `JSDrivenViewController` 子类以及 `LibraryViewController` / `LibraryRecentlyAddedViewController` 都当作取色页。 | `AM27IsCoverPageVC` 只保留专辑详情、歌单详情与满足 `AM27JSDrivenIsArtistPage` 的歌手页；`AM27PageApplyInner` 同步校验资格，其他页面恢复原生系统背景；`AM27WalkVC` 会清理不再符合资格页面残留的状态。 |
| 专辑界面滑动闪退 | v0.9.1 在 `UICollectionView/UITableView layoutSubviews` 与 cell `layoutSubviews` 中清底，并在 `AM27ClearLightRec` 中递归改 UIKit 内部/滚动视图背景；滚动布局期间改层级易触发 UIKit 内部异常。 | `UICollectionView/UITableView` 与 `UICollectionViewCell/UITableViewCell` 的 `layoutSubviews` 不再清底（只调用原实现）；删除递归 `AM27ClearLightRec`，改为只处理 cell / contentView / backgroundView 外壳的 `AM27ClearViewShell`（检查 window、hidden、alpha、尺寸，并复用完整跳过名单），回收 cell 由 `setBackgroundColor` / `CALayer` / `setBackgroundConfiguration` 轻量 hook 保持透明。 |

### v0.9.35 动效优化（侧边栏打开“停顿后二次重排”与右侧空白；收起保持顺滑）

> 依据：最新录屏 30fps 精确抽帧：Yichun 歌手页打开（3.167s 首帧）内容宽度立即 1389→1068，整列右移约 0.37s，随后静止约 0.17s，3.700s（+0.533s）整页二次跳变（hero 高度 +64pt、标题/列表/pin 下移 64pt）；第二次打开与 Post Malone 专辑页同样 +0.533s；收起方向无二次跳变。日志在首次宽度变化时 `cover nav claimed ... keep=0`，因 `AM27ApplyArtistNavTransparency` 早于 `sizeChanged` 的 resize 记录执行。

| 问题 | 根因 | v0.9.35 修复 |
|---|---|---|
| 侧边栏展开时右侧露出一条白色空白、界面像闪了一下 | `UISplitViewController` 在动画开始就把 detail 列目标宽度（1068.5）应用好，再整体右移；列右侧剩余空隙露出 split/window 的白色背景，页面自己的 backdrop 只跟随列宽。 | 识别页面父链上的 `UISplitViewController`（含 `MusicApplication.SplitViewController`），仅在展开方向把 `splitView.view` 背景临时设为当前页 `baseColor`（走 `AM27RememberAndSetBackground` 记录原值），0.8s 后或收起/页面恢复时还原；不改子视图顺序、不改 window 背景。 |
| 展开动画尾段“停顿一下再重排” | 原生 completion 在滑动稳定后约 0.15s 才把 hero/header 高度最终 +64pt，导致整页文字在静止后突然整体跳位。 | 展开时在 +0.40s（滑动平台期）用 `snapshotViewAfterScreenUpdates:NO` 覆盖页面根视图，在 +0.55s 用 0.22s ease-out 淡出揭开最终布局；`Reduce Motion` 开启或收起方向不启用；新 resize/页面恢复/关闭开关时立即清理快照。动态封面仍在下层播放，不暂停不重播。 |
| 首次宽度变化时顶栏遮罩状态 `keep=0` | `AM27PageApplyInner` 先调用 `AM27ApplyArtistNavTransparency`，后计算 `sizeChanged` 并 `AM27NoteArtistPageResize`，首次 claim 时 hold 尚未生效。 | 把尺寸变化判定与 `AM27NoteArtistPageResize` 前移至透明状态应用之前，并把 `resize detected ...` 写入日志；保持 v0.9.34 的 hold/滞回/滚动即时恢复逻辑不变。 |
| 回归保护 | — | 仅新增展示层快照/底色与调整调用顺序；未改 v0.9.34 遮罩状态机/几何阈值、v0.9.33 hero 0.92、v0.9.32 栈顶 owner、v0.9.31 自愈、v0.9.30 下拉不断流、动态封面 HLS、原生毛玻璃底栏、`PaletteContainerView` 稳定底色、`AM27ClearHeaderBackdropSubtree`、不触碰导航 appearance、无新增全局 setter/递归 hook/同步 MediaPlayer XPC。 |

### v0.9.34 热修（侧边栏切换时顶栏白条/内容空白闪烁；下滑封面消失后遮罩恢复延迟与闪跳）

> 依据：v0.9.33 日志 `14:05:54.624 navbar styled transparent=0` → `14:05:55.093 cover nav claimed ... coverVisible=1`、`55.556 restored` → `55.835 removed`、`56.359 styled transparent=0` → `56.710 claimed ... coverVisible=1`；录屏 8.1s 处封面已滚出顶栏但遮罩未出现、文字压在标题/按钮上，8.4s 才出现白色毛玻璃，且 14:03:47.485→47.738→47.837 出现 0.25s/0.1s 的 restored/removed 抖动。

| 问题 | 根因 | v0.9.34 修复 |
|---|---|---|
| 隐藏/打开侧边栏时顶栏白条闪烁、界面内容像空白闪一下 | 侧边栏宽度动画会经过多个中间布局（1068.5→1141→1389）；期间 hero 几何短暂失效或导航栏被重建，`AM27UpdateArtistNavCoverState` 0.22s 后确认恢复遮罩，随后宽度稳定又立刻去除；新栏在 owner 重认领前还会以 `transparent=0` 渲染约 0.3–0.5s。 | 页面宽度/导航栏宽度变化时启动 0.5s resize hold（每次变化刷新并安排稳定后复检）：hold 期间若之前是无遮罩状态，即使 hero 暂时不可见也保持透明并立即压制 Music 重新显示的原生毛玻璃；重建导航栏时优先沿用当前歌手页 owner 并将遮罩状态继承到新栏；窗口布局期间不因瞬时 navigator 状态释放 owner。 |
| 下滑到封面消失、遮罩出现时仍有问题 | 滚动路径与布局路径共用 0.22s 的恢复滞回和 0.16s 淡入，封面离开顶栏后文字会短暂压在标题和按钮上；同时阈值边界没有几何滞回，轻微回滚就会出现遮罩 restored/removed 抖动。 | 新增 `AM27UpdateArtistNavCoverStateFromScroll`：滚动更新用 0.03s 确认，封面离开时通过 one-shot immediate 立即恢复毛玻璃（不再等待 0.22s + 0.16s）；`AM27ArtistCoverUnderNav` 加入几何滞回（保持已去遮罩时要求 hero 更明确地离开，已恢复时要求更明确地重新进入；阈值 0.55/0.45、重叠 0.22/0.06、topSlack 260/320）。 |
| 回归保护 | — | 只扩展顶部导航遮罩状态机与 resize/滚动时序；未改 `standardAppearance/scrollEdgeAppearance/compactAppearance`、原生毛玻璃底栏与 `LiquidBarEnabled=NO`、`PaletteContainerView` 稳定底色、`AM27ClearHeaderBackdropSubtree` 深色页头清理、动态封面 HLS/下拉不断流、hero 高度上限 0.92、栈顶 owner 限制、自愈接管、防闪退与同步 MediaPlayer XPC 约束。 |

### v0.9.33 热修（隐藏侧边栏后歌手页顶栏遮罩仍残留）

> 依据：v0.9.32 日志 `14:00:49` 侧边栏展开（rootW=1068.5）时 `cover nav mask removed on JSDrivenViewController`；`14:00:51` 收起侧边栏（rootW=1389）后立即 `cover nav mask restored`，之后维护 tick 一直存在但不再 `removed`；新打开的 mgk / Post Malone 歌手页也始终 `coverVisible=0`。

| 问题 | 根因 | v0.9.33 修复 |
|---|---|---|
| 侧边栏隐藏后歌手页封面可见却不判定为 hero | `AM27ArtistHeroView` 用 `root.height * 0.74` 过滤“过大”的候选视图，目的是排除整页静态背景。但歌手页 hero 是全宽 16:9 图片：宽度 1389 时 backing 高度约 781pt，而窗口高度 970pt × 0.74 ≈ 718pt，hero 被误过滤，`hero=nil` → `coverVisible=NO` → 遮罩恢复。宽度 1068.5 时高度约 601pt < 718，所以展开侧边栏反而正常。 | 歌手页 hero 高度上限改为 `root.height * 0.92`（约 892pt），可容纳宽屏 16:9 hero 的 backing；专辑/歌单保持 0.74。整页静态背景（高度≈100% 窗口）仍会被排除；`AM27HeroViewIsDisplayable` 与缓存校验继续保留。并新增 `hero view picked on ... size=... rootW=...` 日志确认宽屏下命中的 hero。 |
| 回归保护 | — | 只调整候选 hero 尺寸过滤与一条诊断日志；未改顶栏背景隐藏/恢复逻辑、栈顶 owner 限制与滞回防抖（v0.9.32）、自愈接管（v0.9.31）、下拉不断流、原生动态封面 HLS、底栏毛玻璃/歌手 Logo 清理、防闪退与同步 MediaPlayer XPC 约束。 |

### v0.9.32 热修（侧边栏隐藏后遮罩仍残留；切换侧边栏时遮罩反复跳变）

> 依据：v0.9.31 日志中，打开/收起侧边栏时 `cover nav claimed` 在 `JSDrivenViewController`（当前歌手页）与 `AlbumDetailViewController`（导航栈底层不可见页面）之间以 10ms 间隔反复切换；每次切换后 `coverVisible=0`，顶栏遮罩随之恢复。随后隐藏侧边栏宽度变为 1389 后，`cover nav mask restored on JSDrivenViewController` 之后再无 `removed`，与截图一致。

| 问题 | 根因 | v0.9.32 修复 |
|---|---|---|
| 侧边栏隐藏后歌手封面可见但顶栏仍有遮罩 | `AM27ArtistHeroView` 缓存旧 hero 后只检查 `superview/bounds`，侧边栏重建 header 后旧 hero 仍在视图树但已 `hidden` 或 `alpha=0`；缓存校验通过，`AM27ArtistHeroVisibleFrameInWindow` 返回空，`coverVisible` 永远为 NO。 | 新增 `AM27HeroViewIsDisplayable`，缓存校验逐级检查自身及祖先的 `hidden/alpha`；旧 hero 不可见即丢弃并重新扫描当前歌手页真正显示的 hero。 |
| 点击展开/收起侧边栏顶栏遮罩闪动 | 导航栈底层 `AlbumDetailViewController` 仍满足 `isViewLoaded && view.window && baseColor`，未校验是否栈顶就调用 `AM27ApplyArtistNavTransparency`，把 owner 从当前歌手页抢走；两侧维护 tick 反复抢回，导致遮罩开/关/开/关。 | `AM27ApplyArtistNavTransparency` 的 `want` 条件加入 `AM27PageIsTopVisible(vc)`；`AM27TryAdoptCoverNavOwner` 仅在旧 owner 仍为栈顶可见页时提前返回，且接管候选本来就只选栈顶可见页。底层页面不再能抢 owner。 |
| 侧边栏动画过程中遮罩闪烁 | 页面 `PageApply` 直接写入 `gAM27ArtistNavCoverVisible = coverVisible` 并立即刷新；动画中间帧几何未稳定，导致 0→1→0 快速翻转。 | 同一 owner 的状态变化统一交给 `AM27UpdateArtistNavCoverState` 的防抖路径；增加滞回：NO→YES（去除遮罩）0.06s 确认，YES→NO（恢复遮罩）0.22s 确认。动画中的瞬时几何变化不会闪回毛玻璃，动画结束后再自然切换。 |
| 回归保护 | — | 仅修改封面页顶栏透明状态判定/去抖，不触碰 `standardAppearance/scrollEdgeAppearance/compactAppearance`、底栏毛玻璃与稳定色、歌手 Logo 清理、动态封面 HLS、下拉不断流、防闪退逻辑；未新增全局父类 hook、内存扫描或同步 MediaPlayer XPC。 |

### v0.9.31 热修（收起侧边栏后顶栏遮罩残留；专辑/歌手/歌单统一逻辑）

> 依据：用户截图显示收起侧边栏后 Ed Sheeran 歌手页 hero 封面已延伸到顶栏下方，但 `MusicApplication.NavigationBar` 仍显示原生浅色毛玻璃遮罩。排查发现顶栏透明依赖全局唯一 `gAM27ArtistNavOwner/gAM27ArtistNavBar`：① `viewWillAppear` 遇到 `SidebarMenuViewController` 会把详情页 owner 释放；② 侧边栏收起/展开导致详情栏尺寸或导航栏实例变化时，若没有新的页面布局回调，`AM27UpdateArtistNavCoverState` 因 `owner != vc` 直接返回，遮罩永久恢复；③ 歌手 hero、专辑方形封面、歌单封面在顶栏可见判定上 `topSlack` 不一致（80 vs 220）。

| 问题 | 根因 | v0.9.31 修复 |
|---|---|---|
| 收起侧边栏后歌手封面出现但顶栏有遮罩 | 侧边栏出现误释放 owner；导航栏重建/重布局后没有重新接管；`AM27ApplyNavigationBar` 只在 `gAM27ArtistNavBar == bar` 时透明。 | ① `SidebarMenuViewController` 不再计入“离开封面页”，不释放 owner；② 新增 `AM27TryAdoptCoverNavOwner`：`MusicApplication.NavigationBar` 布局、窗口布局（0.12s 节流扫描）以及透明维护 tick 时，若 owner 为空/失效/导航栏变化，自动从窗口 VC 树中找**当前可见且位于栈顶的专辑/歌手/歌单封面页**重新接管；③ 若同一页面迁到新建导航栏也自动切换；两个分栏同时有封面页时不互相抢占。 |
| 专辑/歌手/歌单各自一套判定 | 只有 scroll hook + PageApply；`topSlack` 歌手 80、专辑/歌单 220。 | 统一使用 `AM27ArtistCoverUnderNav` 几何判定：hero 可见区域与顶栏有重叠，或封面出现在顶栏下方 260pt 的头部区域即视为“封面出现”→ 去除遮罩；封面滚出/不可见 → 立即恢复原生毛玻璃遮罩。转场、侧边栏切换后由上述自愈入口立即重算。 |
| 回归保护 | — | 未修改顶栏毛玻璃外观 API（仍仅隐藏/恢复背景子视图，不写 appearance），未改 v0.9.20/v0.9.21 底栏与页头修复、v0.9.17 无同步 MediaPlayer XPC、v0.9.25+ 防闪退、v0.9.29 动态封面 HLS、v0.9.30 下拉不断流逻辑；未新增全局背景 setter 或递归 layout hook。 |

### v0.9.30 热修（下拉播放界面时动态封面暂停 / 松手后从头播放）

> 依据：v0.9.29 日志已出现 `M7 hls: motion cover started`，证明 HLS 动态封面已生效；但用户每次下拉播放页，日志就出现 `M7 animated cover: overlay removed` → 20ms 后 `overlay activated` → 再次 `M7 dynamic cover: catalog loop started / M7 hls: motion cover started`，说明播放器被销毁后重新创建。

| 问题 | 根因 | v0.9.30 修复 |
|---|---|---|
| 下拉拖动时封面暂停，松手后从头播放 | 交互式下拉一开始系统就调用 `MusicNowPlayingControlsViewController -viewWillDisappear:`；v0.9.23 起该回调直接 `AM27AnimatedCoverTeardown`，立刻停止 AVPlayer、移除舞台。下拉取消回弹时 `viewDidAppear:` 再次触发，重新创建舞台和 AVPlayer，只能从 0 秒开始播放。同时拖动过程中 `view.window` 会短暂为空，`AM27AnimatedCoverApply` 与 0.65s 定时器也会因此误拆舞台。 | ① `viewWillDisappear:` 不再销毁，只记录 `pendingDisappear`；新增 `viewDidDisappear:` hook，只有真正完成退出时才 `AM27AnimatedCoverTeardown`。② `AM27AnimatedCoverApply` 在 `view.window == nil` 时直接返回，保留现有舞台与播放器；若控件仍在，优先复用已记录的 `art`，不重新查找、不重置 `videoKey/videoSong/hlsActive`。③ 0.65s 定时器在窗口暂时为空时只等待，不再拆舞台。回弹后复用同一 `AVPlayer`，从当前时间继续播放。 |
| 回归保护 | — | 仅调整动态封面叠加层的生命周期判定，未改顶栏/底栏、页面背景、置顶、字体 Logo 等逻辑；未新增全局父类 hook、原始内存扫描或同步 MediaPlayer XPC；v0.9.21 底栏稳定色/深色歌手 Logo、v0.9.20 原生毛玻璃底栏、v0.9.17 无 0x8BADF00D、v0.9.25+ 不闪退全部保留。 |

### v0.9.29 热修（播放页动态封面：原生 Motion Artwork HLS 直取）

> 依据：v0.9.27 日志中 5 个图片 catalog 的 token 全部 `videoArtworkInfo=nil`、`requestVideo` 全 nil；同时公开资料确认 iPadOS 16 的 Now Playing 并不建立 `_internalVideoCatalog`，因此继续修 catalog 读取无法让播放页动起来。实测 Apple Music 公开专辑页（`music.apple.com/cn/album/<collectionId>`）的服务端 HTML 直接包含原生动态封面的 HLS 主播放列表：`<amp-ambient-video ... src="https://mvod.itunes.apple.com/.../P..._default.m3u8">`。The Weeknd《After Hours》实测可取得 360p–2160p 多档 HLS，1080x1080 AVC 约 20 秒无缝循环。

| 问题 | 根因 | v0.9.29 修复 |
|---|---|---|
| 播放页封面始终静态 | iOS 16.4.1 的 `NowPlayingContentView` / `Artwork.Component` 只有图片 catalog，没有可请求的视频 catalog；之前所有版本都卡在等待 `requestVideoWithCompletionHandler:` 返回素材。 | 新增 `AM27M7RequestHLSVideo`：在主线程安全读取当前 `MPModelSong` 的专辑 store ID / 歌曲 store ID / 标题 / 歌手，后台用 `NSURLSession` 查询 iTunes lookup（无专辑 ID 时）→ 请求 `music.apple.com/cn/album/<id>` → 解析 `<amp-ambient-video src>` → 下载主 m3u8 并选择 1080x1080 / 960x960 的 AVC 变体 → 交给现有透明舞台的静音 `AVPlayer` 循环播放。 |
| 不重复叠加、不干扰原生播放器 | — | HLS 仅在原生 `Artwork.Component` 视频未激活且当前没有视频 host 时启动；`hlsActive` 置位后旧 catalog 轮询（15 秒一次）直接让路，不再停掉正在播放的 HLS；切歌 / 换页 / 退出播放页时 `AM27M7StopVideo` 停止并移除 host。网络与解析全部在后台队列，失败只记日志并把该歌冷却 20 秒，下面仍显示原生静态封面。 |
| 缓存与兼容 | — | 成功解析出的变体 URL 按歌曲 key 存入 `NSCache`（64 条），同会话切回不再重复联网。竖屏/横屏原生播放页与 M7 全屏播放器两条路径都接入；没有动态封面的专辑解析结果为空，保持静态。 |

- 回归保护：不修改顶栏/底栏外观逻辑、不新增全局背景/层级 hook、不做原始内存扫描、不写 Swift 私有字段、不调用同步 MediaPlayer XPC；v0.9.21 底栏稳定色与深色歌手 Logo 清理、v0.9.20 原生毛玻璃底栏、v0.9.17 无 0x8BADF00D、v0.9.25+ 不闪退全部保留。

### v0.9.28 热修（nil KVC 早退导致 `artworkComponent` 永远读取失败）

> 依据：v0.9.27 日志显示 `M7 probe: artworkComponent off=424 raw=0x86ecd52e0 map=-1`，map=-1 已被允许，但仍然 `M7 comp: still unavailable`。逐行排查发现 v0.9.27 新增的 KVC 兜底存在 nil 消息陷阱。

| 问题 | 根因 | v0.9.28 修复 |
|---|---|---|
| KVC 返回 nil 时组件函数提前返回 nil | `NSString *vcn = v ? ... : nil;` 后执行 `[vcn rangeOfString:@"Artwork"].location != NSNotFound`；向 nil 发消息返回零初始化 `NSRange{0,0}`，`location=0` 不等于 `NSNotFound`，两个条件同时为真，直接 `return v`（nil），根本不会执行后面的 `AM27M7ObjectIvarByName`。 | 改为 `if (v && vcn.length && [vcn containsString:@"Artwork"] && [vcn containsString:@"Component"]) return v;`，KVC 无效时正确落到 runtime ivar 读取路径（`artworkComponent @424` → `Artwork.Component` → `_internalVideoCatalog`）。 |
| 日志可读性 | — | probe 日志在 `map=1` 或 `map=-1` 时都会解析并打印候选类名；成功时输出 `M7 comp: found _TtCV16MusicApplication7Artwork9Component catalogs=N [...]`。 |

- 回归保护：不做任意内存扫描、不写 Swift 私有字段、不新增全局背景/层级 hook；v0.9.27 的三重 VM 探测、v0.9.23 原生播放页叠加层、v0.9.21 底栏稳定色/深色歌手 Logo、v0.9.20 原生毛玻璃底栏、v0.9.17 无同步 `playbackState` XPC 全部保留。

### v0.9.27 热修（VM 查询误拒有效 Swift 对象指针）

> 依据：用户安装 v0.9.26 后反馈仍无效，附最新日志。日志关键行：`M7 probe: artworkComponent off=424 enc= raw=0x762a86cb0 map=0 class=nil size=480` —— 运行时布局已正确找到 `artworkComponent @424`，raw 指针非空且 16 字节对齐，但 `map=0` 表示可读性查询失败，随后组件被丢弃；说明问题不在 Swift 类名或 ivar 偏移，而在 v0.9.25 引入的 VM 可读性校验。

| 问题 | 根因 | v0.9.27 修复 |
|---|---|---|
| 有效 `artworkComponent` 指针被判不可读 | `AM27M7AddressIsReadable` 只调用 `vm_region_64(VM_REGION_BASIC_INFO_64)`；当前设备/越狱环境下该 flavor 查询失败（map=0），合法 Swift 对象指针被当作无效字段拒绝，组件始终取不到。 | 增加三重可读性探测：① 直接声明调用 `mach_vm_region`；② `vm_region_64` 改用 `VM_REGION_BASIC_INFO`（XNU 自动转 64 位）；③ `vm_region_recurse_64` 子映射查询。若任一 API 明确返回“未映射/不可读”才拒绝；若全部查询 API 均失败（部分越狱环境禁止自任务 VM 查询），对已知名称对象 ivar（`artworkComponent`、`_internalVideoCatalog` 等）在范围/对齐校验且非 nil 后直接信任。 |
| 组件/目录获取 | — | 保留 v0.9.26 的 runtime ivar 动态发现，并新增 `valueForKey:@"artworkComponent"` KVC 兜底；成功时日志 `M7 probe ... map=1/-1 class=_TtCV16MusicApplication7Artwork9Component`、`M7 comp: found ... catalogs=...`。 |

- 回归保护：不做任意字段内存扫描、不调用 `malloc_zone_from_ptr`、不写 Swift 私有字段、不新增全局背景/层级 hook；v0.9.23 原生播放页叠加层、v0.9.22 全屏播放器、v0.9.21 底栏稳定色与深色歌手 Logo 清理、v0.9.20 原生毛玻璃底栏回退、v0.9.17 无同步 `playbackState` XPC 全部保持。

### v0.9.26 热修（动态封面仍未生效：Swift 类被误拒）

> 依据：用户安装 v0.9.25 后不再闪退，但动态封面仍静态，附最新日志。日志显示 `M7 view ivars class=MusicApplication.NowPlayingContentView ivars=[..., artworkComponent@424:, ...]`，说明运行时 ivar 列表明确存在 `artworkComponent @424`（类型编码为空，Swift stored property），但随后仍然 `M7 comp: still unavailable`。

| 问题 | 根因 | v0.9.26 修复 |
|---|---|---|
| 找到了 `artworkComponent @424` 却仍被丢弃 | v0.9.25 为防崩溃加了两道过严校验：① `AM27M7ClassIsRegistered` 用 `objc_getClassList` 白名单验证对象类，而纯 Swift 类 `_TtCV16MusicApplication7Artwork9Component` 不在该白名单中；② `class_getInstanceSize` 对 Swift 类可能只返回 ObjC 部分大小（< 432），导致合法的 `@424` ivar 被边界检查提前拒绝。 | 移除 ObjC 类白名单校验，改为先验证类元数据指针可读再取 `class_getName`；移除 `class_getInstanceSize` 上界拒绝，改为信任 runtime `ivar_getOffset` 的真实布局偏移；指针仍经过范围/对齐检查 + `vm_region_64` 可读性验证后才桥接，保留不闪退约束。 |
| 便于后续定位 | — | 新增一次性 `M7 probe: artworkComponent off=424 enc=... raw=... mapped=... class=... size=...` 与 `M7 comp ivars ...` 日志；成功时输出 `M7 comp: found ... catalogs=N [MPArtworkCatalog,...]`，并优先尝试 token 带 `videoArtworkInfo` 的 catalog。 |

- 回归保护：仍不做任意内存扫描、不调用 `malloc_zone_from_ptr`、不写 Swift 私有字段、不新增全局背景/层级 hook；v0.9.23 原生播放页叠加层、v0.9.22 全屏播放器、v0.9.21 底栏稳定色与深色歌手 Logo 清理、v0.9.20 原生毛玻璃底栏回退、v0.9.17 无同步 `playbackState` XPC 全部保持。

### v0.9.25 热修（进入播放页闪退：移除不安全内存扫描）

> 依据：用户安装 v0.9.24 后反馈“点进播放页面直接闪退”。日志最后一行停在 `M7 animated cover: overlay activated ...`，随后没有 `M7 comp` / catalog 日志，确认闪退发生在 v0.9.24 新增的动态组件/内存扫描阶段。

| 问题 | 根因 | v0.9.25 修复 |
|---|---|---|
| 点进原生播放页立即闪退 | v0.9.24 为绕过固定偏移，对视图/组件做了无约束原始内存扫描，并调用私有 `malloc_zone_from_ptr` 验证任意字段；字段中的非对象标量可能被误当成指针，触发未映射地址访问导致 EXC_BAD_ACCESS（`@try/@catch` 无法捕获）。 | 删除原始内存扫描、`malloc_zone_from_ptr`/`dlsym` 与任意字段枚举。改为仅通过 ObjC runtime 的真实 ivar 元数据读取：偏移必须落在 `class_getInstanceSize` 范围内；`@` 类型用 `object_getIvar`；Swift 非 `@` 字段在桥接前用 `vm_region_64` 确认指针可读，再校验其类名是已注册的 `Artwork.Component` / `MPArtworkCatalog`。 |
| 动态封面仍需取到视频 catalog | 之前固定偏移失效，只拿到外层图片 catalog。 | 保留动态发现：`NowPlayingContentView` 的 `artworkComponent` ivar 以及 Artwork 相关子视图的 `artworkComponent` 都按运行时名称/偏移读取；组件内 `_internalVideoCatalog`/`_internalImageCatalog` 及名称含 `catalog` 的 ivar 逐个校验收集，token 中名称含 `video` 的 ivar 也安全探测 `videoArtworkInfo`。 |

- 回归保护：不写 Swift 私有字段、不做任意内存扫描、不新增全局背景 setter / `didAddSubview` / `didMoveToWindow` / cell layout hook；v0.9.23 原生播放页叠加层、v0.9.22 全屏播放器、v0.9.21 底栏稳定底色与深色歌手 Logo 清理、v0.9.20 原生毛玻璃底栏回退、v0.9.17 无同步 `playbackState` XPC 全部保持。
- 验证日志：`M7 view ivars class=MusicApplication.NowPlayingContentView ivars=[...]`、`M7 comp ivars class=...`、`M7 comp: found ... catalogs=...`；若仍找不到组件会输出 `M7 comp: still unavailable ...`，不会闪退。

### v0.9.24 热修（播放页动态封面仍静态：动态定位原生视频 catalog）

> 依据：用户安装 v0.9.23 后反馈原生播放页动态封面仍是静态，并附日志与截图。日志显示叠加层已激活，但 5 个候选 catalog 全是 `MPStoreArtworkRequestToken` / `MPMediaLibraryArtworkRequest`，token 的 `videoArtworkInfo` 全为 `nil`，`requestVideoWithCompletionHandler:` 全部立即返回 `nil`；同时 `M7 comp: still unavailable on MusicApplication.NowPlayingContentView` 表明固定 Swift 字段偏移（424 / 488）在当前系统已失效。

| 问题 | 根因 | v0.9.24 修复 |
|---|---|---|
| 找不到 `Artwork.Component`，所有候选 catalog 都没有视频信息 | `AM27M7NativeArtCatalogs` 只尝试 KVC `artworkComponent` 与固定偏移 424/488 读取 Swift 对象；系统版本变化后偏移失效，导致只拿到外层捕获的图片 catalog。 | 新增动态发现：先枚举 ObjC ivar（名称包含 `artworkComponent` / `artwork` / `component`），再对 `NowPlayingContentView`、`ArtworkComponentImage*` 等封面相关视图做有界内存扫描，定位任意 `Artwork.Component` 对象（按已注册 ObjC 类名校验，`malloc_zone_from_ptr` 验证指针），再从其 ivar 与内存中收集所有 `MPArtworkCatalog`，并把 token 带 `videoArtworkInfo` 的 catalog 排到最前。 |
| token 的 `videoArtworkInfo` 可能不是 KVC 可读属性 | 旧代码只读 `videoArtworkInfo` 选择器/KVC。 | 新增 token ivar 扫描，查找类名含 `Video`+`Artwork` 的对象作为 `videoArtworkInfo`，用于日志与视频 URL 兜底。 |
| `requestVideoWithCompletionHandler:` 返回空时仍无法播放 | 旧逻辑只接受 completion 返回的 `AVAsset`。 | 新增 `AM27M7ExtractVideoURLFromInfo`：从 `videoArtworkInfo` 对象/字典/私有 ivar 递归提取 `m3u8/mp4/mov` URL，构造 `AVURLAsset` 交给既有循环播放器；仍无资源才保持静态。 |

- 回归保护：动态扫描只读取封面相关视图与组件自身内存（按 `class_getInstanceSize` / `malloc_size` 封顶），不改写 Swift 私有字段；不新增全局背景 setter / `didAddSubview` / `didMoveToWindow` / cell layout hook；v0.9.23 原生播放页叠加层、v0.9.22 全屏播放器、v0.9.21 底栏稳定底色与深色歌手 Logo 清理、v0.9.20 原生毛玻璃底栏回退、v0.9.17 无同步 `playbackState` XPC 全部保持。
- 验证日志：`M7 comp: dynamic scan comps=N catalogs=M classes=...`、`M7 comp: ... -> MPArtworkCatalog`、`M7 catalog: try[i/N] ... vid=<ICStoreVideoArtworkInfo>`、`M7 catalog: fallback videoURL=...`、`M7 dynamic cover: catalog loop started ...`；无动态资源时仍输出 `no animated artwork in N catalogs, keeping static`。

### v0.9.23 热修（关闭「横屏播放页与歌词融合」时动态封面不生效）

> 依据：用户安装 v0.9.22 后反馈动态封面仍是静态，并附最新日志。日志显示启动参数 `lyricsLandscapeEnabled=0`，整份日志没有任何 `M7 ...` 播放器日志——v0.9.22 的动态封面逻辑全部写在 M7 横屏全屏播放器里，而该播放器入口在 `AM27M6ControlsApply` 中被 `s.lyricsLandscapeEnabled` 门控；用户关闭该开关后 M7 直接 `return`，所以动态封面逻辑从未执行。

| 问题 | 根因 | v0.9.23 修复 |
|---|---|---|
| 关闭「横屏播放页与歌词融合」后，原生播放页仍只有静态封面 | 动态封面舞台与 catalog 请求只在 M7 自定义横屏全屏播放器内执行；`lyricsLandscapeEnabled=0` 时 `AM27M6ControlsApply` 直接 teardown 返回，v0.9.22 代码完全不运行，日志也无 `M7 dynamic cover`。 | 新增独立的 `AM27AnimatedCoverApply()`（挂到已有的 `MusicNowPlayingControlsViewController` layout/appear 回调，并在 `viewWillDisappear` 清理）：不再依赖 `lyricsLandscapeEnabled`。在原生 Now Playing 页面找到当前封面容器，在其上叠一个透明 `stage`（匹配容器 frame 与原生圆角），原生 `Artwork.Component` 视频已在播放时直接保留；否则仍走原生 `MPArtworkCatalog requestVideoWithCompletionHandler:` 动态封面请求，在 `stage` 内静音自动循环播放。没有动态资源时 `stage` 保持透明，原生静态封面原样显示。 |
| 横屏自定义播放页与原生播放页避免双播放器 | — | 若 `kAM27M6StateKey` 存在（横屏全屏播放器已接管），独立叠加层自动移除，继续由 v0.9.22 的 `videoStage` 负责；两者互斥。切歌时重置旧播放器与重试冷却；轮换/页面变化每 0.65s 轻量同步一次舞台 frame。 |

- 日志定位：新版本会输出 `M7 animated cover: overlay activated on ...`、`M7 animated cover: native Artwork.Component video already active ...`、以及沿用 `M7 dynamic cover: catalog loop started ...` / `no animated artwork ... keeping static`。
- 回归保护：只在原生 Now Playing 的封面容器内新增透明子视图，不改原生控件/布局/背景/顶底栏；v0.9.21 底栏稳定底色、深色歌手 Logo、v0.9.20 原生毛玻璃底栏回退、v0.9.17 无同步 `playbackState` XPC 全部保持；新增 hook 只有 `MusicNowPlayingControlsViewController viewWillDisappear:` 清理路径。

### v0.9.22（播放器界面原生动态专辑封面自动循环）

> 需求：调取 Apple Music 原生动态专辑封面，在播放器界面自动循环播放；没有动态封面的歌曲保持静态封面。

| 问题 | 根因 | v0.9.22 修复 |
|---|---|---|
| 播放器界面只显示静态封面，动态封面不播放 | 横屏全屏播放器用自建 `extIV` / `coverIV` 静态图覆盖了原生 `MusicArtworkComponentImageView`，并把原生 `ArtworkComponentImage` 图层隐藏；原生 `ArtworkComponentVideoView` 被移到 `art` 后方，始终被上层静态 `cover` 挡住。catalog 兜底播放器则挂在全出血模式下被隐藏的 `square` 里，而且只要检测到原生 `videoView` 在窗口内就直接跳过请求。 | 新增独立透明 `videoStage` 舞台，始终位于静态封面之上、播控与底部渐变之下：全出血模式贴合 `cover.bounds`，歌词/待播展开时挂在 `square` 内复用羽化蒙版。原生 `Artwork.Component` 的视频视图和 `AVPlayerLayer` 会被移到舞台内并循环播放（静音、`resizeAspectFill`、自动 `play`）；舞台透明，没有视频时直接透出下方高清静态封面。 |
| 原生视频读不到 / 组件字段不可用时没有动态封面 | `MusicArtworkComponentImageView` 的 `artworkComponent` 在部分系统版本不是 KVC 可见属性，且原生组件可能尚未创建视频视图。 | 保留原生 `Artwork.Component` 优先；不可用时继续走 Apple 原生 `MPArtworkCatalog requestVideoWithCompletionHandler:`：候选来自组件 `_internalVideoCatalog/_internalImageCatalog`、当前 `MPModelSong.artworkCatalog`（含 `videoArtworkInfo`）、以及钩子捕获的原生图片 catalog。新增强递归 `AM27M7ExtractVideoAsset`（兼容 `MPArtworkRepresentation.video`、`AVAsset`、字典/数组/URL 与私有 ivar）。 |
| 动态封面循环不稳定 | 兜底 `AVPlayer` 只在播放结束通知里 seek，暂停/缓冲停滞时需要等下一轮；看门狗读取 `MPNowPlayingInfoCenter`。 | 静音 `AVPlayer` + 结束/失败通知归零重播 + 0.5s 看门狗（`rate<=0.001` 自动续播、接近片尾 seek 0→play）；不读取任何 Now Playing XPC。切歌时停止旧播放器并重置重试冷却；退出播放器恢复原生视频视图的原始父视图与 frame。 |

- 回归保护：仅改动 M7 横屏播放器内部的动态封面挂载；v0.9.21 的原生底栏稳定底色、深色歌手 Logo 背景清理、v0.9.20 原生毛玻璃底栏回退、v0.9.17 无同步 `playbackState` XPC、M1-M6 页面取色/顶栏毛玻璃/歌词/Artist Logo 全部不变；没有新增全局背景 setter、`didAddSubview`、`didMoveToWindow` 或 cell 布局 hook。
- 验证日志：`M7 dynamic cover: native Artwork.Component video looping ...`（原生视频接管）或 `M7 dynamic cover: catalog loop started ...`（catalog 兜底）或 `M7 dynamic cover: no animated artwork in N catalogs, keeping static`（无动态封面，保持静态）。

### v0.9.21 热修（深色歌手页 Logo 黑块 / 滑动时底栏背景色跳动）

> 依据：用户安装 v0.9.19（手动关闭 LiquidBarEnabled）后反馈的两条原生底栏路径问题，附件日志（19:27:55 启动，liquidBarEnabled=0）与 24 秒录屏。v0.9.20 的回退保持不变，本版只修复回退后暴露的两个问题。

| 问题 | 根因 | v0.9.21 修复 |
|---|---|---|
| 深色模式下部分歌手名字 Logo 背后出现黑色大色块（图一 Justin Bieber） | 歌手页透明化流程在 `PageHeaderContentView` / `PageHeaderContent*` 处直接 `continue` 跳过，保留了 Music 在深色模式下给页头容器画的系统背景（不透明黑色），Logo 叠加在它上面就形成全宽黑块；浅色模式是白色或本来就被背景覆盖，所以此前不明显。 | 新增 `AM27ClearHeaderBackdropSubtree()`：遇到 `PageHeaderContent*` 时只清理页头容器及其内部纯背景/容器/UIVisualEffectView 的背景色、layer 背景色和系统材质；明确跳过 `UIImageView` / `UILabel` / `UIControl` / `AM27ArtistLogoView` 及其子视图，不影响封面、文字、按钮和自绘 Logo。原背景保存到 `cover_header_bg` / `cover_layer_bg` / `cover_effect`，离开页面时由既有 `AM27RestoreCoverSlotsRecursive` 完整恢复。 |
| 滑动时底部原生毛玻璃栏背景色跳动（视频） | 回退原生底栏后，`PaletteContainerView` 的原生 `UIVisualEffectView` 会实时采样其后方滚动经过的专辑封面/文字，滚动过程中底栏颜色被内容带动跳变；同时原生 `gradientLayer`/`destOverLayer` 也在叠加变化色。 | 保留原生 `UIVisualEffectView` 材质与原生 MiniPlayer 全部控件，但在 `PaletteContainerView` 自身背景上绘制不透明的“当前页面底部等效色”：由当前页渐变末端色 + 模糊封面平均色按页面 artLayer 透明度（深 0.40 / 浅 0.22，日志与代码一致）混合，只在页面颜色/模糊图变化时更新，滚动期间不变；同时临时隐藏会动态变色的 `gradientLayer`/`destOverLayer`（保存原状态）。该背景色挡在滚动内容与原生模糊层之间，使原生毛玻璃只对稳定纯色做模糊，底栏颜色不再随滑动跳动、且与页面底部连续。离开页面/关闭封面背景时恢复 Palette 原始背景与图层 hidden 状态。 |

- v0.9.20 的 Liquid Glass 回退强制关闭逻辑保持不变：`LiquidBarEnabled` 仍恒为 `NO`，设置页无悬浮底栏开关，旧 plist 中的 `YES` 被忽略并由偏好默认值覆盖为 `NO`。
- 历史约束保持：不改 `standardAppearance/scrollEdgeAppearance/compactAppearance`，不新增全局背景 setter/didAddSubview/didMoveToWindow/cell-layout 递归 hook，底栏继续使用原生视图层级，自动路径不调用 `MPMusicPlayerController.playbackState`（0x8BADF00D 修复不变）。
- 风险与验证：`PaletteContainerView` 的 `gradientLayer`/`destOverLayer` 为私有 ivar，访问已用 `AM27Ivar` + `@try` 防御并在离开页面时恢复；若某页面进入后底部条明显偏暗/偏亮，请附新日志，我会按 `PaletteApply` 的实际类层级微调混合公式。

### v0.9.20（回退原生毛玻璃底栏）

> 用户反馈 v0.9.19 自绘液态玻璃效果仍不理想，要求回退原生毛玻璃底栏。本版彻底关闭自定义悬浮底栏，恢复 Apple Music 原生迷你播放器（原生毛玻璃材质 + 原生插图/标题/上一首/播放暂停/下一首/歌词/待播/AirPlay/进度条全部原样）。

- `AM27Settings.liquidBarEnabled` 强制为 `NO`，不再读取 plist 中的旧值；即使旧版本已写入 `LiquidBarEnabled=YES`，启动时也会忽略并在日志提示 `stale LiquidBarEnabled=YES ignored`。
- 设置页移除“液态玻璃悬浮底栏”分组与开关；偏好默认字典同步写入 `LiquidBarEnabled=NO`，用户下次修改任意开关时会把旧 YES 覆盖清理掉。
- `AM27LiquidBarApply` 在不激活时执行既有恢复分支：移除悬浮 bar、恢复原生 MiniPlayer 子视图显示、恢复宿主背景/layer/clips、恢复 `PaletteContainerView` 背景与 `UIVisualEffectView.effect`，原生底栏毛玻璃完整回归。
- 不触碰原生底栏的视图层级、`UIWindow`、顶栏毛玻璃、页面取色、蓝色 tint、置顶胶囊、艺人页 Logo、横屏歌词等既有修复；v0.9.17 的 `0x8BADF00D` 修复（自动路径不读取 `playbackState`）保持不变。
- 自绘液态玻璃代码（`AM27LiquidGlassBar.*`、`AM27LiquidGlassConfig.h`）保留但不再启用，便于以后需要时单独评估；本次不删除源码以减少回归风险。

### v0.9.19 热修（原生遮罩彻底清除 / 真液态玻璃 / 删右侧三按钮 / 小窗自适应）

> 依据：v0.9.18 日志显示祖先链为 `UIView(762x84) <- _TtCC...PaletteContainerView...ContainerView(762x84) <- _UIVisualEffectContentView <- UIVisualEffectView <- MusicApplication.PaletteContainerView(762x84)`。上一版 `containsString:@"PaletteContainer"` 误命中了嵌套的 `...ContainerView` 包装类，导致真正的 `PaletteContainerView` 与 `UIVisualEffectView` 从未被清理，原生毛玻璃条残留；同时 v0.9.18 在清底时若递归清理 UIVisualEffectView 还会误伤底栏自身模糊（v0.9.19 已跳过 `AM27LiquidGlassBar` 子树）。

| 问题 | 根因 | v0.9.19 修复 |
|---|---|---|
| 原生底栏全宽遮罩仍在（图一/图二黄圈） | 精确类名匹配失败 + 原生底栏宿主本身就是 `UIVisualEffectView` 的 `contentView`，只清背景/隐藏 backgroundView 无法去掉该效果视图的毛玻璃。 | 祖先匹配改为 `hasSuffix:@"PaletteContainerView"`；在 `AM27PaletteApply` 与底栏祖先清理中保存并把原生 `UIVisualEffectView.effect` 置 nil（视图保留以承载 MiniPlayer，不隐藏祖先容器），同时清空包装层背景、隐藏全宽背景兄弟视图；关闭液态栏时按保存的原值逐一恢复。 |
| 液态玻璃没有透明/折射/毛玻璃感 | 深色 tint 0.42 + 系统 ultraThin 材质叠加成近乎不透明深色板；未启用自定义模糊；只有顶高光+细描边，没有玻璃镜片边缘折射。 | 深度参考 iOS 26 `UIGlassEffect`（WWDC25 Session 284）以及开源 Liquid Glass 实现（Metal/WebGL 镜片折射 + 边缘高光 + rim specular 思路）：① 运行时若存在原生 `UIGlassEffect`（iOS/iPadOS 26+）直接使用并开启 interactive；② iPadOS 16.4.1 无该系统类，启用 `_UICustomBlurEffect`（`blurRadius=22`、`saturation=1.65`、`colorTintAlpha=0.03`）；③ 垂直 tint 降为浅色 0.16/深色 0.08 渐变，背景色彩可透出；④ 新增 2.5pt 左上强、右下弱的 `refractionRimLayer` 模拟玻璃倒角折射亮边，并加强顶部斜向高光、底部反光、1pt 渐变描边与投影；⑤ 日志新增 `liquid bar glass backend=native/custom/fallback`。 |
| 右侧三个播控按钮（AirPlay/歌词/待播） | 用户明确要求删除。 | 从底栏视图树中移除 AirPlay、歌词、待播三个控件，只保留封面 + 标题/副标题 + 上一首/播放暂停/下一首；右侧控件区不再预留 150pt。 |
| 小窗口底栏拥挤/错位（图三） | 固定 48pt 封面、40/44pt 热区 + 三枚次要按钮在窄窗口下挤压文字区，甚至超出可用宽度。 | 响应式三档 metrics：`W<420` 紧凑档（封面 40、热区 36/40、间距 2/2、边距 8），`W<320` 微型档（封面 32、热区 32/36）；文字区按剩余宽度动态计算，宽度不足时隐藏副标题/标题，绝不与控件重叠；进度条边距与垂直 padding 同步收紧。 |

> 兼容性说明：`UIGlassEffect` / `UIGlassContainerEffect` 是 iOS/iPadOS 26 才公开的原生 Liquid Glass API，iPadOS 16.4.1 不存在此类；本版会优先调用原生类，缺失时以 `_UICustomBlurEffect` + 自绘折射亮边/镜面高光合成，属于越狱自用可接受的私有实现，均用 `@try` 防御并带系统材质回退。

### v0.9.18 热修（原生底栏遮罩 / 封面 / 播控 / 歌词待播）

> 依据：v0.9.17 真机截图（底栏已出现，但底部仍有全宽原生毛玻璃遮罩；左侧显示巨大 ⏪ 图标而非专辑封面；副标题显示歌名重复；播放图标在播放中仍为 ▶；上下首/暂停/歌词/待播点击无反应）与 `am27_music.log`（`liquid bar attached host=UIView hostFrame={{0,0},{1068.5,84}}`、`liquid bar apply done ... nativeSubviews=5`，说明底栏本身已挂在 MiniPlayer 宿主内，问题在内容采集与底层背景）。

| 问题 | 根因 | v0.9.18 修复 |
|---|---|---|
| 原生底栏全宽毛玻璃遮罩还在，液态玻璃“没生效” | MiniPlayer 宿主本身透明了，但 Music 的 `MusicApplication.PaletteContainerView`（backgroundView + gradientLayer/destOverLayer）以及底部 84pt 包装视图/全宽背景兄弟视图仍绘制暗色毛玻璃条；v0.9.2 的 `AM27PaletteApply` 每次布局还在强制恢复原生背景。 | 液态玻璃开启时，`AM27PaletteApply` 保存并清空 PaletteContainer 的 background/gradient/destOverLayer/separator 与 backgroundView，并置为 clear；关闭时按原值完整恢复。新增 `AM27LiquidBarUpdateBottomBackdrop` 在底栏 attach/detach 时立即触发；`AM27LiquidGlassBar` 另行保存并清除底部包装视图与全宽背景兄弟视图，关闭开关/释放时恢复。只处理 MiniPlayer 祖先的底部栏，不碰 NavigationBar，保留 v0.9.2 顶栏原生毛玻璃与 v0.9.12 恢复逻辑。 |
| 专辑封面不显示，左侧变成巨大“上一首”图标 | `captureNativeControls` 用“最大 UIImageView 面积”猜封面，抓到原生 reverseButton 的 SF Symbol 图片；`refreshMetadata` 又把它当封面 `ScaleAspectFill` 铺满 48pt。 | 通过 `AM27MiniPlayerViewController` KVC 直接取 `artworkView`，依次读取 UIImageView.image / layer.contents / 子视图图片；不再从按钮图标猜图。仅在无封面时显示居中 `music.note` 占位，有封面用 0.25s 交叉淡入。 |
| 副标题重复歌名、播放图标不准确 | 标题/副标题从 BFS 猜测，可能拿到两个相同标签；播放状态在移除 `playbackState` 后仅靠不准确猜测，常显示 ▶。 | KVC 直接取 `nowPlayingItemTitleLabel` 与 `nowPlayingItemSecondaryLabel`；播放状态优先读 `MPNowPlayingInfoPropertyPlaybackRate`，缺失时读真实 `playPauseButton` 的 accessibilityLabel（区分“暂停/Pause”与“播放/Play”，双向歧义不误判）、selected 与图片描述；点击播放后 1.5s 内使用本地乐观状态避免闪回。日志增加 `native refs` 与 `playing=...`。 |
| 上一首/下一首/暂停无效 | 原生按钮引用抓错/为空，`sendActions` 对 Swift 配置按钮不生效；fallback 又依赖旧状态。 | 传输控制不再依赖反射按钮：点击后直接向专用后台串行队列发送 `MPMusicPlayerController skipToPreviousItem / skipToNextItem / play / pause`（主线程绝不等待 XPC，延续 v0.9.17 看门狗修复）；0.25–0.35s 后刷新图标/进度。 |
| 歌词/待播无反应 | 原生 MiniPlayer 根本没有歌词/待播按钮，旧代码 `sendNative:nil fallback:nil` 必然无效。 | 点击歌词/待播时先查当前窗口是否有匹配原生控件；没有则通过原生 `PalettePresentationInteraction`（或 `accessibilityActivate` 兜底）打开 Now Playing，再延迟 0.35/0.75/1.25s 按“歌词/lyrics”或“待播/队列/queue/up next”查找并触发原生控件；扫描全程跳过底栏自身子树。 |

### v0.9.17 热修（0x8BADF00D 主线程 XPC 死锁）

> 依据：`Music-2026-12-22-183637.ips` 崩溃报告。termination code 为 `FRONTBOARD 0x8BADF00D`，explantion 为 `scene-update watchdog transgression ... allowance of 10.00 seconds`；faulting thread 0（主线程）栈顶为 `mach_msg2_trap ← xpc_connection_send_message_with_reply_sync ← NSXPCConnection ... ← -[MPMusicPlayerController _validateServer] ← _establishConnectionIfNeeded ← _snapshot ← playbackState ← AM27Music.dylib refreshMetadata ← refreshFromHost ← AM27LiquidBarApply ← MusicApplication _addSubview → viewWillAppear`。

| 问题 | 根因 | v0.9.17 修复 |
|---|---|---|
| 打开后黑屏无响应，约 10 秒后被系统杀掉（调整窗口只是更容易触发） | `AM27LiquidGlassBar -refreshMetadata` 在每次刷新底栏时同步读取 `[MPMusicPlayerController systemMusicPlayer].playbackState`。这是同步 XPC 调用，要向 `mediaserverd` 等回复；而它又是在 Music 自己的 `viewWillAppear` / `addSubview` 回调里同步调用，主线程被挂住 10 秒，被前端 watchdog 以 `0x8BADF00D` 终止。v0.9.14 只是偶发漏挂载才没触发，一旦底栏创建就必然踩中。 | 删除自动路径里所有 `MPMusicPlayerController.playbackState` 读取；播放状态改由 `MPNowPlayingInfoPropertyPlaybackRate` 或原生播放按钮 `accessibilityLabel`（暂停/Pause）本地推断；上一首/下一首/播放暂停 fallback 也不再先查 `playbackState`，直接发送对应命令。 |
| 挂载与 Music 自身出现流程重入 | `am27_VC_viewWillAppear` / `am27_MiniPlayer_viewWillAppear` / `AM27RefreshAll` 同步进入 `AM27LiquidBarApply`，在 UIKit `addSubview → viewWillAppear` 尚未结束时修改视图层级并执行 BFS/元数据刷新。 | `AM27LiquidBarApply` 改为始终 `dispatch_async` 到主队列下一轮执行，并用宿主视图关联对象做每视图合并（同一轮重复调用只跑一次）；实际实现改名 `AM27LiquidBarApplyNow`。`AM27LiquidBarReassert` 在布局回调里仍只做轻量的隐藏/位置复assert，不添加视图、不 BFS、不触达窗口。 |
| 回归保护 | 保持 v0.9.16 的宿主内挂载、不隐藏宿主根视图、不操作 `UIWindow` 子视图顺序，也不恢复 v0.9.13 旧毛玻璃滑块。 | 只修改 `AM27LiquidGlassBar.m` 的刷新/挂载路径与版本号；顶栏毛玻璃、页面取色、清底、置顶、MiniPlayer lifecycle hook 全部保留。 |

### v0.9.16 热修（打开空白 / 调整窗口闪退）

> 依据：最新日志（18:28:17 / 18:28:45 / 18:29:01 三次 0.9.15 启动）显示每次都是 `liquid glass floating bar created for UIView` 后日志立即截止，之后没有任何 `liquid bar apply done` / 页面日志；且 v0.9.14 日志中凡是出现 `created` 的启动也在同一位置截止，只有 `18:15:10` 未创建底栏的那次正常运行到 18:15:34。说明问题不在编译环境，而在底栏创建后的挂载路径。

| 问题 | 根因 | v0.9.16 修复 |
|---|---|---|
| 打开后 Music 窗口空白、主线程卡住 | v0.9.15 将 `AM27LiquidGlassBar` 作为 `UIWindow` 的直接子视图，并保存/隐藏 `MiniPlayerViewController.view` 根视图本身，破坏了 Music 自己对窗口/容器的布局与显示状态；同时 `bringSubviewToFront` 与窗口重排互相触发，Stage Manager 小窗口下更明显。 | 删除全部 `UIWindow` 直接挂载逻辑与 owner 根视图隐藏逻辑；底栏只作为 `MiniPlayerViewController.view` 的内部子视图，`reassertNativeHidden` 仅隐藏宿主原有子控件、始终保留宿主根视图可见；`captureNativeControls` 明确跳过 `self` 子树，防止把底栏自己的控件当原生控件镜像；`viewDidLayoutSubviews` 中不再同步添加/提升任何视图，重挂载统一合并到下一 runloop。 |
| 调整窗口大小闪退 | 除窗口层级冲突外，仍存在宿主根视图隐藏后 UIKit 在缩放时对隐藏宿主/窗口重排不一致的问题；几何计算把 host 的 safeArea 从高度中扣除还会让小窗口下 64pt 被压成更小值。 | 宿主根视图不再 hidden；`updateFrameInWindow` 以宿主 bounds 为准，宽度 `min(width*0.92, 640)`，高度保持 64/72（仅钳制不超过宿主高度、最小 24），safeArea 只参与底部 y 偏移并 clamp 到 `[0, hostHeight-height]`；`layoutSubviews` 无任何层级修改，保持 v0.9.15 的无 `bringSubviewToFront` 实现。 |
| 编译环境核查 | 交叉编译链、linker、arm64e 产物与 Prefs bundle 均正常；只有 arm64e 链接 `libclang_rt.ios.a` 的常规警告，不存在缺少 Swift 运行时/编译环境导致的安装后崩溃。 | 本次仅修改 ObjC 源码并重新编译 Prefs + 主工程；产物仍为 `iphoneos-arm64`，不新增 Swift/私有框架依赖。 |

### v0.9.15 热修（底栏不生效 / 小窗口卡死闪退）

> 依据：用户 18:15 三张 Stage Manager 截图（底部仍为原生“未在播放”栏）与 `am27_music.log`。日志显示启动时没有任何 `liquid glass floating bar created`，说明 `AM27RefreshAll → AM27WalkVC` 一次性遍历在当前启动时序下没有找到 `MiniPlayerViewController`；此前只在 `MiniPlayer.viewDidLoad` / 刷新时尝试挂载，没有重试与生命周期兜底。

| 问题 | 根因 | v0.9.15 修复 |
|---|---|---|
| 液态玻璃底栏不生效 | ① 启动时 `AM27WalkVC` 未遍历到 MiniPlayer VC，底栏从未创建；② `MiniPlayerViewController.viewDidLoad` hook 安装时机晚于其 view 加载，日志从未出现 `mini player viewDidLoad styled`；③ 仅隐藏 host 子视图，Music 重布局可能重新显示原生栏。 | 新增直接 hook：`MiniPlayerViewController -viewWillAppear:` 立即 `AM27MiniPlayerApply`；全局 `UIViewController -viewWillAppear:` 对 `MiniPlayer*` 兜底；`-viewDidLayoutSubviews` 仅调用轻量 `AM27LiquidBarReassert`（不 BFS、不刷元数据）；安装/激活/刷新后按 `0.15 / 0.55 / 1.30 / 2.60s` 重试遍历窗口 VC 树寻找 MiniPlayer；host 挂到 window 后保存并隐藏 host 根视图本身，tick 每 0.5s 复assert，关闭开关时完整恢复原 hidden/背景。 |
| 小窗口卡死并闪退 | `AM27LiquidGlassBar -layoutSubviews` 末尾连续 10 次 `bringSubviewToFront:` 修改 window/host 子视图顺序，每次都会调度新一轮 layout；Stage Manager 拖动缩小时 frame 连续变化，形成主线程布局循环，最终 watchdog 杀掉；极小窗口下几何计算还可能产生负值/非法 frame。 | 彻底删除 `layoutSubviews` 内所有 `bringSubviewToFront:`；子视图按视觉顺序一次 add；`bringSubviewToFront:` 统一改为 `dispatch_async` 合并延迟执行，且不在 host 布局回调里同步修改层级；`updateFrameInWindow` 对有限值、最小 24pt、y>=0、safeArea 做钳制，仅 frame 真正变化时赋值；`layoutSubviews` 对 W/H/bounds.origin 做有限值与最小值早退；首次挂 window 在 `viewDidLayoutSubviews` 中延迟到下一 runloop，避免层级变更重入布局。 |
| 不拆东墙补西墙 | 前序修复（v0.9.2 顶/底栏恢复原生、v0.9.8–v0.9.12 顶栏毛玻璃/滚动遮罩、v0.9.5 取色/清底/字标、v0.9.13 旧毛玻璃已撤）全部保留。 | 本次只动 `AM27LiquidGlassBar.m/.h` 与 `Tweak.m` 的 MiniPlayer 挂载路径；未改 `NavigationBar` appearance 恢复、`AM27NavBarSubtreeHasInteractive`、页面取色、cell 清底逻辑，也未恢复旧 `GlassOpacity/GlassBlur`。 |

### v0.9.14 热修（取消旧毛玻璃设置 / 液态玻璃悬浮底栏）

> 依据：用户目标效果 + [Liquid-Glass-Design-Spec](https://github.com/Duoasa/Liquid-Glass-Design-Spec)（README / `tokens.json` / `liquid-glass.md`）。该 spec 为 macOS 26 design tokens，不能直接在 iPadOS 16.4.1 调用 `.glassEffect`；这里沿用其“连续曲率圆角、清透玻璃层次、玻璃不叠玻璃、文字可读性、四态降级”等原则，并把用户给定的 iOS 数值作为唯一实现依据。

| 项目 | v0.9.14 实现 |
|---|---|
| 移除旧设计 | 删除 `GlassOpacity` / `GlassBlur` 两个滑块、`AM27MiniGlassContainerView` 旧卡片、旧 `AM27MiniPlayerApply` 光学玻璃代码与默认值；`Root.plist` 只保留「启用液态玻璃悬浮底栏」开关 `LiquidBarEnabled`（默认开）。侧边栏/顶栏不读取该开关，v0.9.12 原生顶栏毛玻璃与全局蓝色控件保持不变。 |
| 新实现文件 | `AM27LiquidGlassConfig.h`（全部可调常量）、`AM27LiquidGlassBar.h`、`AM27LiquidGlassBar.m`；`Tweak.m` 的 `AM27MiniPlayerApply(host)` 只调用 `AM27LiquidBarApply(host)`。新增依赖 `MediaPlayer`、`AVKit`。 |
| 定位尺寸 | 悬浮于屏幕底部居中：宽 = `屏宽 × 0.92`，最大 `640pt`，竖屏边距 `16pt`、横屏 `24pt`；高 `64pt`，带进度条 `72pt`，最小化 `48pt`；`border-radius 32pt`、`cornerCurve = .continuous`；距底 `safeAreaInsets.bottom + 12pt`；内边距水平 `12pt`、垂直 `8pt`。随横竖屏和 Stage Manager 缩放，每 0.5s 校验窗口尺寸。 |
| 浅/深色玻璃 | `UIVisualEffectView` + `UIBlurEffectStyleSystemUltraThinMaterial`（公开 API；`AM27LG_USE_PRIVATE_CUSTOM_BLUR=0` 可切 `_UICustomBlurEffect` 尝试 blur 30 / saturation 1.8）；浅色白 α0.55，深色 `#1C1C1E` α0.42；顶部 45% 高度高光白 0.32（深 0.18）→ 透明；底部反光白 0.05（深 0.03）；0.75pt 渐变描边（`CAGradientLayer + CAShapeLayer` 上 0.60 / 下 0.15，深色 0.35 / 0.08）；内阴影顶线白 0.40（深 0.25）；外投影浅 `0 8 24 rgba(0,0,0,.18)` + `0 1 2 rgba(0,0,0,.08)`，深 `0 10 28 rgba(0,0,0,.45)`；投影用两个透明 backer 层实现，内容层裁剪圆角。 |
| 专辑封面 | 48×48pt，圆角 10pt continuous，距左 12pt、垂直居中，投影 `0 2 6 rgba(0,0,0,.20)`；与文字间距 12pt；最小化 36×36pt、圆角 8pt；切歌封面 `UIView.transitionWithView` 交叉淡入 0.25s。 |
| 文字 | 歌名 15pt Semibold、行高 18pt、kern −0.2、单行尾部截断；副标题（歌手 — 专辑）13pt Regular、行高 16pt、主色 α0.60、两行间距 2pt；文字块宽度按控件实际位置动态计算并保持最小 20pt，避免与控件重叠。 |
| 播控区 | 上一首 / 下一首图标 20pt semibold、热区 40×40、间距 4pt；播放/暂停 22pt semibold、热区 44×44、间距 6pt；隔空播放（`AVRoutePickerView`）/歌词/待播 18pt α0.70、热区 36×36；距右 12pt。所有按钮使用 `AM27LGButton`，按下缩放 0.92、0.15s ease-out。 |
| 进度条 | 高 3pt、圆角 1.5pt；轨道白 α0.20、填充白 α0.90；位于文字块下方、左右各距 12pt；拖动热区高 24pt；拖动更新本地进度，松手写入原生 slider（或 `MPMusicPlayerController.currentPlaybackTime`）。仅在 `duration > 0.5` 且非最小化时显示。 |
| 动效 | 上滑：弹簧 `damping 0.82 / response 0.35s`，随后触发原生展开；最小化并入状态：高 64→48、封面 48→36、次要控件 0.2s 淡出；切歌封面交叉淡入 0.25s；开启「减弱动态效果」时不播放缩放动画。 |
| 数据与原生交互 | 0.5s timer 读取 `MPNowPlayingInfoCenter` 的标题/歌手/专辑/封面/时长/进度/播放速率，并用本地时钟外推进度避免 0.5s 跳动；同时镜像原生 MiniPlayer 子视图的标签、封面与 slider 作兜底。隐藏原生 MiniPlayer 视觉子树但保留其对象；点击自绘按钮、拖动进度、上滑时优先给原生控件 `sendActionsForControlEvents:`，找不到时用公开 `MPMusicPlayerController systemMusicPlayer` 兜底。 |
| 挂载 VC | 挂到 `MusicApplication.MiniPlayerViewController` 的 `view`（底部悬浮迷你播放栏由该 VC 承载）。`Tweak.m` 的 `MiniPlayerViewController -viewDidLoad` / 遍历刷新都会调 `AM27MiniPlayerApply` → `AM27LiquidBarApply`；bar 挂到 `host.window` 做屏幕底部居中悬浮，window 未就绪时先挂到 host，tick 检测到 window 后自动迁移。关闭开关或卸载时恢复 host 背景、`clipsToBounds` 和所有被隐藏原生子视图。 |
| 可调常量 | 全部在 `AM27LiquidGlassConfig.h`：宽度/高度/圆角/边距/模糊/浅深色 tint/高光/反光/描边/内外阴影/封面/字号/字距/控件/进度条/动效；可选陀螺仪 ±8pt 高光偏移与背景 1.04 折射宏默认关闭。 |
| 数值冲突说明 | 规格公式文字块宽按“控件区预留 150pt”计算，但同时要求三个 36pt 次要控件（含间隔实际约 112pt）与 134pt 传输控件，展开态实际控件约 256pt，无法同时塞进 150pt。当前实现取 `max(实际控件宽, 150pt)` 并动态收窄文字块，视觉不重叠；若想严格保持 150pt 控件区，可在配置中把次要控件隐藏/减为 1 个。 |
| 四态降级 | ① iOS 26+ 原生：本插件不调用，避免破坏 iPadOS 16.4.1；② 旧系统材质：`systemUltraThinMaterial` 公开材质；③ 开启“降低透明度”：系统材质自动降级为不透明/更实背景，文字保持可读；④ 减弱动态：关闭弹簧/缩放/交叉淡入，仍保留功能。 |
| 私有 API 风险 | `_UICustomBlurEffect`（`blurRadius`/`saturationDeltaFactor`）与 backdrop `gaussianBlur` CAFilter `inputRadius` 为**未公开私有 API**，默认关闭/仅在已存在的系统滤镜上 `@try` 微调，失败静默回退公开材质；`MusicApplication.*` 类名与 `accessibilityLabel` 匹配依赖系统实现，升级 iOS 可能失效；`MPMusicPlayerController systemMusicPlayer` 已标记 deprecated 但仍是公开 API。越狱自用可接受；上架/商店分发不可用。 |
| 回归保护 | v0.9.12 原生顶栏毛玻璃恢复、全局蓝色 tint、v0.9.11 三页遮罩统一/去抖/可见像素判断、转场占位、取色缓存、cell 清底、logo 防跳、动态封面保护等全部保留；不新增全局背景 setter / `didAddSubview` / `didMoveToWindow` / cell-layout 递归 hook。 |

**SwiftUI / Objective-C (Logos) 调用示例（独立文件，不参与 deb 构建）：**

- `Examples/LiquidGlassBarSwiftUI.swift`：完整原生 SwiftUI 版本（`LiquidGlassMiniPlayerBar` + `LGVisualEffectBlur` 公开材质 + `LGNowPlayingModel` + `LiquidGlassBarHostController` 挂载示例），常量 `LG.*` 与 `AM27LiquidGlassConfig.h` 一一对应，支持 iPadOS 16.4.1；当前 Linux Theos 环境没有 `swiftc`，因此该文件未在云端编译进 deb，需在 Xcode / 带 Swift 工具链的 Theos 工程中编译。纯 SwiftUI 版按钮通过 `MPMusicPlayerController` 直接控制播放，展开/歌词/待播通过回调或通知交给宿主；主工程内置的 ObjC UIKit 版则直接转发原生按钮，功能更完整。
- `Examples/AM27LiquidGlassMiniPlayer.xm`：Logos/Objective-C 调用示例，`MSHookMessageEx` hook `MusicApplication.MiniPlayerViewController` 的 `viewDidLoad` / `viewDidLayoutSubviews`，调用 `AM27LiquidBarApply(self.view)`。

```objc
// Objective-C 直接调用（主工程 Tweak.m 内同样如此）
#import "AM27LiquidGlassBar.h"
AM27LiquidBarApply(miniPlayerViewController.view);
```

```swift
// Swift 调用主工程 ObjC 版（需在 Bridging Header 中 #import "AM27LiquidGlassBar.h"）
import UIKit
AM27LiquidBarApply(miniPlayerViewController.view)
// 或使用独立 SwiftUI 版：
let host = LiquidGlassBarHostController()
host.view.frame = window.bounds
window.addSubview(host.view)
```

**注意**：旧版 `GlassOpacity` / `GlassBlur` 键已不再读取；升级后即使 plist 里残留也无效，设置面板不再显示这两个滑块。新开关 `LiquidBarEnabled` 默认 `YES`，关闭即恢复原生 MiniPlayer。

### v0.9.13 热修（播放底栏光学磨砂玻璃卡片 / 滑块文字辅助）—— 已被 v0.9.14 取消

| 项目 | 实现 |
|---|---|
| 目标玻璃质感 | `AM27MiniPlayerApply` 改为 `AM27MiniGlassContainerView` 卡片：系统 `UIVisualEffectView` 真实模糊 + 白色半透明 tint（`白膜 alpha = GlassOpacity × 0.32`，建议 0.35–0.75 对应 0.11–0.24，避灰遮罩/塑料感）；`blur radius = GlassBlur × 0.45px`（建议 36–54 对应 16–24px，默认 45≈20px）。底层优先微调系统 backdrop 已有的 `gaussianBlur` CAFilter.inputRadius（仅修改已存在滤镜、`@try` 保护，绝不新增私有层），失败时按半径映射系统公开材质 5 档保底。 |
| 描边 / 圆角 / 投影 | 圆角 18px（连续曲线），0.8pt 白色高光描边、左上到右下白色内高光渐变（边缘轻微发光），`rgba(0,0,0,0.1)` 柔和投影 `0 4px 12px`；卡片插在 MiniPlayer 最底层、不拦截触摸，所有文字/按钮保持原始不透明图层。 |
| 仅作用于播放底栏 | 只有 `MiniPlayerViewController` 底栏调用本逻辑；侧边栏、顶栏不读取 `GlassOpacity / GlassBlur`。原始背景与可能存在的原生 Background/Backdrop 包装层记录并隐藏，关闭设置或非玻璃样式时完整恢复。 |
| 文字辅助精准调节 | 设置面板保留「底栏透明度」「底栏磨砂度」滑块，标签与组尾说明写明：透明度建议 0.35–0.75（≈ rgba(255,255,255,0.11–0.24)，默认 0.65≈0.21）；磨砂度建议 36–54（≈ blur 16–24px，默认 45≈20px）。日志 `mini player glass applied: style=… radius=…px tint=…` 同步输出换算结果，便于核对。 |
| 回归保护 | 保留 v0.9.12 的原生毛玻璃顶栏恢复、全局蓝色控件与 tint hook；保留 v0.9.11 渐变/去抖/三页统一逻辑；不改 appearance；不新增全局背景 setter / `didAddSubview` / `didMoveToWindow` / cell-layout 递归 hook。 |

### v0.9.12 热修（遮罩恢复为原生毛玻璃 / 控件蓝色转场 / 播放底栏透明度与磨砂度）

| 现象 | 根因 | 修复 |
|---|---|---|
| 封面消失后顶栏仍呈透明/纯色页面渐变（截图 1 歌单、截图 2 专辑） | Music 在原生页面顶部 scroll edge 会把顶栏背景 `hidden=YES` 或 `alpha=0`；v0.9.8 为保留原生状态记录了这个原始 `hidden/alpha` 快照，v0.9.11 恢复遮罩时照快照还原，于是把原生毛玻璃又还原成隐藏。 | 页面认领顶栏期间，恢复状态强制 `hidden=NO`、目标 alpha 至少 1.0（若快照 alpha≈0），并在 `UIVisualEffectView.effect` 被清空时还原原始 effect（兜底 `SystemChromeMaterial`）；每次滚动 tick 继续校验，Music 再次隐藏背景也会被立即恢复为毛玻璃。离开页面仍按原快照还原，不污染其它页面。 |
| 蓝色强调色偶尔不全局生效，出现封面时控件会由蓝变红 | `AM27ApplyNavigationBar` / `AM27ApplyWindow` 在签名未变化时提前 return，Music 自己把 tintColor/按钮重置成红色后没有再写回；仅靠页面进入时设置一次会被覆盖。 | 每次布局/滚动校验都在提前 return 前重新写入蓝色 `bar.tintColor` / `window.tintColor`；新增 `UINavigationBar -setTintColor:` 窄域 hook，Music 想把导航控件改红时仍强制蓝色。透明/毛玻璃切换后立即重写，因此出现封面时控件保持/转为蓝色。不改 appearance，返回/星标/更多/标题继续保留。 |
| 希望毛玻璃可调，且不能影响侧边栏 | 原 MiniPlayer 只恢复原生背景，无调节项。 | 设置面板新增两组滑块：`GlassOpacity`（底栏透明度 0–1，默认 0.78）、`GlassBlur`（底栏磨砂度 0–100，默认 45）。仅 `AM27MiniPlayerApply` 读取并作用于底部迷你播放栏（`MiniPlayerViewController` 的 view），使用公开 `UIBlurEffect` 系统材质 5 档映射 + 叠加透明度，无私有 API；侧边栏、顶栏完全不读取这两个键。设置实时变更通过 Darwin 通知刷新底栏；日志输出 `mini player glass applied: style=… opacity=… blur=…` 便于验证。 |
| 回归保护 | — | 保留 v0.9.11 的 0.16s alpha 渐变与 60ms 去抖、专辑/歌单/歌手共用遮罩判定、裁剪可见像素判定；不改 appearance；保留转场占位背景、缩放/返回适配、取色缓存/首帧取色、cell 清底、logo 不跳动、动态封面容器保护；不恢复任何全局背景 setter / `didAddSubview` / `didMoveToWindow` / cell-layout 递归 hook。 |

### v0.9.11 热修（顶栏遮罩跳动 / 专辑·歌手·歌单统一遮罩逻辑）

| 现象 | 根因 | 修复 |
|---|---|---|
| 歌手页上下滑动时顶栏遮罩出现/消失会“跳一下”（视频 14.1s 逐帧可见 41→43 帧硬切） | v0.9.10 仍用 `hidden=YES/NO` 二值瞬间切换磨砂背景，60ms 去抖只过滤阈值抖动，不能消除硬切；Music 在滚动中还会自行把背景重新显示 | `AM27NavBarSetArtistTransparentLook` 改为目标态驱动的 0.16s alpha 渐变（`BeginFromCurrentState` 可中途反向），每个背景视图记录原 `hidden/alpha`；滚动 tick 只校验/修复目标态而不重启动画，Music 重新显示背景时自动淡出；离开页面走 `AM27NavBarRestoreBackgroundsImmediate` 立即还原，避免转场残影。保留 `AM27NavBarSubtreeHasInteractive` 保护按钮与标题，不改 appearance。 |
| 只有歌手页透明，专辑/歌单页仍一直是原生遮罩 | `AM27ApplyArtistNavTransparency` 只接受 `AM27PinTypeForVC == @"artist"` | 放开为 `artist / album / playlist` 三类有背景色的详情页，共用同一套认领、滚动更新、裁剪可见像素判定与释放逻辑。 |
| 专辑/歌单的方形封面在 iPad 上扫不到 hero，或宽度不够顶栏 55% 永远判为不可见 | hero 扫描门槛固定为屏宽 30%（iPad 横屏≈320–417px，封面只有约 240–280px）；对比顶栏宽度而非封面自身宽度 | `AM27ArtistHeroView` 对 album/playlist 使用 15% 扫描门槛与 11% 缓存校验（歌手仍 30%/24%）；`AM27ArtistCoverUnderNav` 的横向覆盖改为按 hero 自身可见宽度判定（`min(封面宽, 顶栏宽)*55%`），专辑/歌单顶部兜底距离放宽到 220px；`AM27HeroCandidateInScroll` 允许 PageHeaderContent/Promotional 包装层。 |
| 动态封面（歌手头图）仍可能有歌手不显示 | v0.9.10 已保护 Artwork/Video/Parallax 容器不被清底；进一步扩大保护面 | 清底跳过名单补充 `PromotionalImagery`，确保 Promotional 头图/动态封面包装视图不被清底或改背景；未启用 M7 横屏视频路径时不再与原生 videoLooper 抢层。若仍有个别歌手不显示，属原生网络/资源加载慢，可对照无插件确认。 |
| 回归保护 | — | 不触碰导航栏 appearance；保留转场占位背景、缩放/返回适配、色缓存与首帧取色、cell 清底、歌手 logo 不跳动、返回/更多/星标/标题保留、裁剪可见像素+60ms 去抖、无全局背景 setter/`didAddSubview`/`didMoveToWindow`/cell-layout 递归 hook。 |

### v0.9.10 热修（封面已滚出仍透明 / 滑至底部误恢复或闪烁 / 歌手头图与动态封面保护）

| 现象 | 根因 | 修复 |
|---|---|---|
| 歌手页滑到简介、专辑区后顶栏仍然透明，遮罩要滑到很下面才出现，底部还可能再次闪动 | `AM27ArtistHeroView` 缓存的封面视图 backing frame 大于实际显示区域(被 `PromotionalParallax`/滚动容器裁剪)，直接拿 `convertRect` 与顶栏求交会把屏外部分也算进来，几何一直判定封面仍在顶栏下；边界处 120Hz 滚动回调又会来回翻转阈值 | 新增 `AM27ArtistHeroVisibleFrameInWindow`：把 hero 的窗口坐标 frame 与所有裁剪祖先（`UIScrollView` 以及 `clipsToBounds/masksToBounds` 视图）逐层求交，只用屏幕上真实可见的封面像素与顶栏相交；相交宽度/高度阈值调整为 55%/22% 并保留封面紧贴顶栏下方的顶部兜底。状态切换增加 60ms 去抖（滚动中先记录候选，稳定后才应用），消除封面边缘处的 0/1 高频闪烁，滚出后稳定恢复磨砂遮罩，回顶稳定再次透明。找不到真实 hero 封面（仍在加载/仅有 logo 的灰度头图）时不再按 scrollOffset 猜测，直接保留原生磨砂遮罩。 |
| 部分歌手（如 Ariana Grande）头图/动态封面长时间不显示，页面停在灰色渐变+正在载入 | 插件虽未隐藏 Artwork/Video，但全量维护与子 VC 清底仍会走入 `PromotionalParallaxContentView` / `PageHeaderContent*` / Artwork 容器内部，可能打断原生头图/动态封面的容器背景与加载态 | 在所有清底入口统一跳过类名含 `PromotionalParallax`、`PageHeaderContent`、`Parallax`、`Artwork` 的视图与控制器：`AM27ShouldSkipClearTarget`、维护主循环、子 VC 清底、`viewWillAppear` 子 VC 清底、`AM27ClearJSBackground`。只处理页面普通容器，不碰歌手头图/动态封面层级。日志中 `lyricsLandscapeEnabled=0` 时 M7 视频接管也不启用；若仍不显示，请对照无插件/原生网络加载确认。 |
| 回归保护 | — | 保留 v0.9.9 的滚动持续重隐藏背景、不改导航栏 appearance、保留返回/更多/星标/标题；保留转场占位背景、缩放/返回适配、取色缓存、cell 清底、logo 不跳动、原生优先动态封面与全部窄域 hook。 |

### v0.9.9 热修（滚动后遮罩卡住 / 回顶仍带遮罩 / 动态封面卡住）

| 现象 | 根因 | 修复 |
|---|---|---|
| 歌手页一开始透明，往下滑顶栏出现磨砂遮罩，滑回封面顶部后遮罩仍不消失（视频复现） | Music 在滚动时会自行重新显示顶栏背景视图，但 v0.9.8 的 `AM27UpdateArtistNavCoverState` 在封面可见性未变化时直接 return，没有重新执行隐藏；同时唯一的页面维护状态此前没有重新套用背景隐藏。 | 保持原「不改 appearance、只隐藏背景子树」策略；`AM27UpdateArtistNavCoverState` 即使状态未变化也在每次滚动/维护 tick 重新调用 `AM27NavBarSetArtistTransparentLook(bar, visible)`，Music 一重建或显示背景就再次隐藏；封面滚出后恢复原 hidden 状态并继续在每次 tick 复原，回顶自动再次透明。 |
| 滑到简介/专辑区时遮罩没有切回（日志无 `artist nav mask restored`） | `AM27ArtistHeroView` 可能命中不随页面滚动的整页背景图/Backdrop artwork，它的 frame 永远与顶栏重叠，导致几何判断一直返回 YES。 | 新增 `AM27HeroCandidateInScroll`：hero 候选必须位于 `UIScrollView` 内，排除类名含 `Backdrop`/`Background` 的静态背景与高于页面 74% 的整页图层；缓存命中时同样校验。真正的页头封面滚出顶栏后几何重叠归零，立即记录 `artist nav mask restored` 并恢复磨砂遮罩。 |
| 动态封面播放卡住（横屏全屏播放器） | M7 在原生 `ArtworkComponentVideoView` 已接管动态封面后仍启动自定义 `AVPlayer` 兜底播放器，两层视频叠放可盖住或卡住原生循环；自定义播放器还关闭缓冲并缺少停滞重启；`AM27M7EnsureNativeVideo` 每次重新吸附原生视频时未停掉兜底。 | 原生视频存在且可用时直接跳过自定义 catalog 视频，并在原生吸附时调用 `AM27M7StopVideo` 清理兜底层；自定义兜底恢复系统默认缓冲策略，增加 1 秒看门狗（播放暂停时按 Now Playing 播放速率恢复、接近片尾时归零重播）和结束通知 seek→play；`StopVideo` 同步清理定时器。当前日志 `lyricsLandscapeEnabled=0` 时 M7 视频路径不启用，若关闭歌词横屏仍卡住则更可能是系统/资源问题。 |

### v0.9.8 热修（顶栏遮罩按封面可见性切换 / 保留返回·更多按键）

| 现象 | 根因 | 修复 |
|---|---|---|
| 歌手页滑到封面以下（简介、专辑栏）时顶栏仍透明，文字从顶栏底下穿过、可读性变差 | v0.9.7 只要当前是歌手页就无条件透明，未判断封面是否还在顶栏后方 | 新增 `AM27ArtistCoverUnderNav`：缓存页面 hero 封面视图，实时把封面 frame 与 `NavigationBar` frame 转到同一窗口坐标比较；只有封面仍覆盖顶栏 ≥70% 宽高（或位于页面最顶部、紧贴顶栏下方）时才去除遮罩；滑到封面以下立即走 `AM27ArtistNavCoverVisible=NO` 恢复原生磨砂外观。`AM27UpdateArtistNavCoverState` 在 `ScrollView setContentOffset:`（含 animated）、维护流程与布局刷新中触发，只在状态切换时重套顶栏，不增加每帧开销。滑回封面顶部自动再次透明。 |
| 透明顶栏下右侧“收藏星标 / 更多”按钮消失，只剩返回与标题 | v0.9.7 直接复制 Music 私有的 `transparentBarAppearance`，其中按钮外观可能把 trailing bar button 设为透明/隐藏；同时隐藏背景子树时未排除含控件/文字的容器 | v0.9.8 起**完全不改写** `standardAppearance / scrollEdgeAppearance / compactAppearance`，保留 Music 自己的按钮与标题外观（同时消除反复重套 appearance 的 `navbar styled` 刷屏）；只隐藏顶栏内部纯背景 / 毛玻璃视图，并增加 `AM27NavBarSubtreeHasInteractive` 保护（含 `UIControl` / `Button` / `Label` 的视图一律不动）；滑到封面以下时按记录的原 `hidden` 状态逐个还原，返回/更多/收藏/标题始终保留。 |
| 往返歌手页/缩放/滚动时状态尾随 | 顶栏透明状态只随 `PageApply` 更新；滚动时没有即时切换；切页时标志可能残留 | 每次 `ViewWillAppear` / 布局 / 滚动维护都会刷新封面可见性；释放歌主权时清空 `gAM27ArtistNavCoverVisible` 并恢复原顶栏；v0.9.7 的转场占位背景、缩放逐帧 logo 跟随、返回强制刷新、底层页跳过维护、BFS hero catalog 首帧取色全部保留。 |

### v0.9.7 热修（滑动/切页掉色白闪 / 歌手页透明顶栏 / 缩放与返回适配 / 首帧取色路径）

| 现象 | 根因 | 修复 |
|---|---|---|
| 滑动或点进下一位歌手/专辑时，仍有局部整块掉色变白（视频 20.53s、6.20s 可见新页面滑入首 1–3 帧整块白） | 新 cover 页的根视图保持系统工厂白底，要等 `AM27PageApply` 拿到页面基色后才清底/套渐变；转场动画已经在显示这个白色根视图，颜色晚到 70ms 就出现明显白闪/掉色 | 新增转场占位背景 `AM27ApplyPlaceholderBackdrop`：cover 页在 `viewWillAppear` 与首次 `PageApply` 就立即挂底层渐变（优先本页色缓存 → 45 秒内上一张封面色 → 深/浅中性灰），根视图与直接滚动容器同步清透明；真实基色到达后按原「先渐变后清底」路径无缝替换，不改缓存与取色校验。 |
| 歌手页封面顶上的灰色磨砂遮罩（截图黄圈） | `MusicApplication.NavigationBar` 仍使用系统默认毛玻璃 material（`NavigationBarBackgroundView`/`musicPartialBackgroundView`），旧版顶栏逻辑只有 accent 与原生恢复，没有歌手页透明态 | 仅当前可见歌手页把顶栏切到透明：优先使用 bar 自带的 `transparentBarAppearance`（否则 `configureWithTransparentBackground`），强制 `backgroundColor/shadowColor=clear`，并隐藏 `musicPartialBackgroundView`、类名含 `NavigationBarBackground` / `UIBarBackground` 的视图及 `UIVisualEffectView`，逐个记录原 `hidden` 以便恢复；每次 `NavigationBar layoutSubviews` 校验，防止 Music 原生布局重置；离开歌手页（push/返回/播放器/弹窗）或切到其它页立即恢复背景。注意这是 v0.9.7 的旧行为记录；v0.9.8 已改为不触碰 appearance、仅按封面可见性隐藏/恢复背景。 |
| 调整窗口大小、返回时歌手 logo/顶栏/背景适配不稳 | 缩放期间 `viewDidLayoutSubviews` 连续触发但重 UI 被 0.08s 节流成阶梯重排；返回 cover 页时没有主动重套顶栏/背景；被覆盖的旧页仍持续 `transparency maintained` 与顶层页抢维护 | 缩放时歌手 logo 在每次布局中无动画直接跟随 header（仍只在有效几何后显示，首次不跳动）；返回 cover 页在 `viewWillAppear` 立刻重新认领透明顶栏并异步强制 `AM27PageApply(force)` + 补扫；新增 `AM27PageIsTopVisible`，被导航栈上层或播放器覆盖的旧页跳过透明维护，返回时再统一刷新，避免底层页面与顶层页面互相打架。 |
| 首帧 160px 缩略图路径实际没有触发（日志无 `hero artwork catalog picked` / `catalog thumbnail request`） | `AM27HeroArtworkCatalogFromVC` 的深度优先栈扫描 2200 节点预算被页面装饰子树耗尽，尚未走到 head 大图；候选视图只查直接类 ivar | 改为广度优先扫描（预算 7000），候选仅检查类名含 `Artwork` 的可见视图，支持 `artworkComponent`/`component`/`imageView` 多种结构与超类 ivar，读取 `_internalImageCatalog`/`imageCatalog`/`artworkCatalog` 等字段；命中/未命中各记一次日志（`hero artwork catalog picked|miss`），命中后继续走 160px 独立 catalog 缩略图首帧取色。 |
| 回归保护 | — | 不恢复任何全局背景 setter / `didAddSubview` / `didMoveToWindow` / cell/list layout 递归 hook；窄域 hook 仍为 21 项 + 4 个泛型容器方法。v0.9.5/v0.9.6 的基色门槛、先渐变后清底、色缓存、原生取色校验、logo 首次无动画布局、cell `backgroundConfiguration`/dequeue 清理全部保留。 |

### v0.9.6 热修（快速滑动白行 / 点击进入掉色 / 稳定缓存键）
| 现象 | 根因 | 修复 |
|---|---|---|
| 快速滑动歌单/专辑时，新滑入的半屏行整块白底，旧行仍是背景色（截图复现） | 列表 cell 的行底色由 `UIBackgroundConfiguration`（`_UISystemBackgroundView`）绘制，不是 `cell.backgroundColor`。cell 被 dequeue 时还未挂到页面层级，旧 hook `AM27CoverVCForView(cell)` 找不到 cover 页，配置里的白色没被清除；后续透明维护只清了 `backgroundColor/backgroundView`，配置仍是白色，所以一直白到离屏 | ① 新增 `AM27ClearBackgroundConfiguration`，在容器外壳清理/维护里直接把 cell 的 `backgroundConfiguration.backgroundColor` 拷成透明；② `UICollectionView`/`UITableView` dequeue 窄域 hook，在返回 cell 前把 cover 页 owner 记到 cell 上并清旧外壳；③ 配置 hook 同时识别 owner，即使 cell 在离屏配置也能立即清成透明；④ `UITableViewCell setBackgroundConfiguration:` 同样处理。不挂全局 `setBackgroundColor`，不改层级。 |
| 点击歌曲 / 专辑进入页面瞬间掉色露白 | 上版只从 `MPModelAlbum/Playlist/Artist` 找 artwork catalog，列表详情页模型在 Swift 私有结构里扫描不到，日志从未出现 `catalog thumbnail request`；页面只能等 2000px 头图下载完才算色（0.13–1.4s） | 直接从页面 hero `MusicArtworkComponentImageView.artworkComponent._internalImageCatalog` 取同一个原生 `MPArtworkCatalog`（无需模型对象）：先查 `bestImageFromDisk`，否则用 `MPArtworkCatalog initWithToken:dataSource:` 克隆一个 160px 独立 catalog 请求缩略图，不会改动原生头图的 fittingSize；返回后同样走原生分析器+本地校验并套色，日志 `source=native-thumb|local-thumb|native-disk|local-disk`。 |
| 专辑/歌单每次进入都命中不了颜色缓存（日志标题解析成 “More by Ariana Grande” / “A shuan”） | 缓存键依赖 `-title`/页头 label，详情页可能拿到推荐栏标题，键值漂移；且标题晚到导致第一次没写入缓存 | 缓存键优先用 artwork catalog 的稳定身份（`token.artworkURL` / `imageArtworkInfo` / `stringRepresentation` / `visualIdenticalityIdentifier` / `cacheIdentifier` 做 FNV-1a 64-bit 哈希，`type|asset:<hash>`）；catalog 晚到时自动升级键并补写缓存；找不到 catalog 才退回旧标题键。 |
| 滚动维护刷屏日志拖慢主线程 | 每次全量维护都同步写一行日志（每秒约 10 次） | 全量维护日志按页 0.8s 节流，清理逻辑不变。 |

回归保护：不恢复任何全局背景 setter / 全局 `didAddSubview` / `didMoveToWindow` / cell/list layout 递归 hook；新增的 table cell 配置、collection/table dequeue hook 均走 `AM27HookOwned`（父类继承时安全跳过并写 `hook skipped`），总数 21 项。v0.9.5 的基色门槛、先渐变后清底、歌手 logo 无动画一次性布局、原生取色校验均保留。

### v0.9.5 热修（进入/滚动掉背景色 / 懒加载白块 / 歌手字标跳动 / 原生取色）

| 问题 | 根因 | 修复 |
|---|---|---|
| 进入专辑/歌手页时整页先白/空一帧，或任意位置短暂掉背景色 | v0.9.4 在 `AM27PageApplyInner` 里先清 root 与直接滚动容器，再等主图下载并同步算色；主图晚到 0.1–1.4s 时透明根直接露出底层空白窗，初始 0.01s 维护也会提前清底。 | 终色就绪前不再清任何页面/容器背景（`AM27MaintainTransparency` 增加 `st.baseColor != nil` 门槛）；拿到基色后由 `AM27AdoptPageBaseColor` **先写渐变 colors 再清 root/列表并触发全量维护**，消除“透明根 + 无 colors”空窗。页面基色缓存写入 `com.am27.music.covercolors.plist` 跨重启保留，重进页面在 `viewDidLoad`/首帧前直接套最终色；原生 artwork catalog 若已有颜色分析，先于大图采用；否则模型可用时优先拉 160px 缩略图在 0.2s 级出首帧色（`native-thumb`/`local-thumb`），再等 2000px 头图落盘后仅补模糊层、不重算颜色。 |
| 滚动或进入后 About / 右列 / 曲目列表等位置仍短暂出现白块 | About/JSBiography/JSLoading 等懒加载子 VC、复用 cell 内部卡片与材质晚于上一轮维护；旧快扫只清 cell 外壳，全量只在滚动停止 0.24s 后跑。 | 新增窄域容器 `didMoveToWindow`（`UICollectionReusableView` / `UITableViewCell` / `UITableViewHeaderFooterView`）：进入窗口时在首帧前同步清该容器外壳 + 有界深子树（深度 ≤6、预算 240，跳过图片/标签/控件/Artwork/AM27 元素）；新增 `UIViewController -addChildViewController:` / `-viewWillAppear:`：懒加载子 VC 挂入/显示前同步清其根背景并安排 0.0/0.08/0.30s 全量补扫；滚动快扫加深到可见 cell 子树，滚动中全量通道每 0.08s 周期触发（不防抖），滚动停顿后再补 0.12/0.32/0.62/1.05s 四次全扫；不新增任何全局 setter/layout 清底 hook。 |
| 点进歌手页时名字 Logo 跳动/先错位再归位 | `AM27ArtistOnPageApply` 在 `host.bounds == 0x0` 时就按默认值布局（y=0, h=96），真实 header 到达后（hostH≈70）又改成 y=-32/h=102；修改 frame 还处于隐式动画中，窗口宽度变化时连续重排可见跳动。 | host 未入 window 或 `hostW < 80` / `hostH < 24` 时只保留标题占位与 logo 隐藏，不写 frame；首次有效布局在 `performWithoutAnimation` + `CATransaction disableActions` 内一次性设置最终 frame，设置完成后再取消隐藏；记录 `kAM27ArtistLogoHasFrameKey`，header 换绑/teardown 时重置；窗口缩放期间沿用节流并在动画关闭状态下更新。 |
| 取色进一步对齐新版原生 Apple Music | Apple Music API 的 Artwork 公开 `bgColor` / `textColor1–4`（服务端预计算背景色与文字色）；系统内存在 `MPArtworkColorAnalyzer` / `MPArtworkColorAnalysis` / `MPArtworkCatalog -existingColorAnalysisWithAlgorithm:`。旧版仅用本地 24×24 采样。 | 取色优先级：① `MPArtworkCatalog existingColorAnalysisWithAlgorithm:` 已带的有效有彩色分析（跳过纯白/黑/灰回退，避免白块锁死）；② 主图到达后调用原生 `MPArtworkColorAnalyzer -initWithImage:algorithm:`（128px 缩略图，尝试算法 0–2，读取 `backgroundColor` / `isBackgroundColorLight`）；③ 原生结果用本地主色结果做合理性校验（拒白/黑回退、彩色→灰、灰阶→彩、暗→亮、色相偏差 >0.17、亮度差过大）；④ 原生不可用或被拒时保留 v0.9.4 本地主色簇算法。最终基色仍只套用一次并落盘缓存。 |

### v0.9.4 热修（取色失配 / 材质白块 / 首帧跳色）

| 问题 | 根因 | 修复 |
|---|---|---|
| 黑白/黑色封面背景变粉或棕黄（如 petal、Ariana 歌手头图） | 旧算法忽略暗部后把最强色相簇强行 `sat >= 0.30, v >= 0.42`，浅色渐变又强制顶/中/底亮度为 0.95/0.88/0.80；无彩色时色相默认 0（红）直接生成粉色。 | 重写 `AM27DominantColorFromImage`：全图平均 HSV 的亮度决定基色明度；平均饱和度/像素彩度低于阈值时按中性灰处理（饱和度上限 0.055）；彩色封面保留主色相但按封面亮度压低饱和/明度，不再把暗封面抬成浅棕。`AM27GradientForBase` 取消无彩色强制饱和与浅色固定高亮度；浅色顶部按封面明暗映射（暗封面为深灰/暗调），中下部再渐淡保证文字可读。 |
| 歌手页右列歌曲、About 介绍、专辑曲目列表/页脚仍白底 | 白色来自 `UIVisualEffectView` 系统材质卡片（旧清理直接跳过）；另 About/右列等是懒加载的普通容器，滚动时只跑可见 cell 快扫，新增容器不会被清。 | 新增 `AM27ClearVisualEffect`：清理页面内材质视图的 `effect`/底色并保存原 effect 供退出恢复，同时覆盖 cell/backgroundView/`_UISystemBackgroundView` 内部材质子视图；维护快扫补清列表 `backgroundView` 子树。全量维护增加独立防抖通道，滚动停止 0.24s 后补扫懒加载容器；滚动 hook 放宽到任意 `UIScrollView`，横向 shelf 滚动也能触发；`viewDidLayoutSubviews` 以 0.10s 补扫，取色应用后立即全扫一次，初始延迟补扫增加 2.20s。 |
| 进入专辑/歌手页先无背景，或先中间色再变最终色 | 旧流程先填中性占位色，后台算色 24ms 后再替换；封面扫描 0.4s 一次；主色与模糊图一起后台计算后才回主线程。 | 删除中性占位色；根/直接滚动容器在首次挂载时同步清底；封面扫描改为前 18 次每 0.06s；找到封面后主线程同步计算基色并一次套用（24×24 采样），后台只算模糊图且不再改色；同会话同页（按类型 + 标题）用内存色缓存，再次进入直接套用最终色。 |

### v0.9.3 热修（列表闪退 / 页头背景 / 歌手取色与返回变色 / 窗口缩放）

| 问题 | 根因 | 修复 |
|---|---|---|
| 进入歌单/专辑或滑动闪退 | v0.9.2 仍保留全局 `UIView setBackgroundColor`、`CALayer setBackgroundColor`、`didAddSubview`、`didMoveToWindow` 及 cell/list `layoutSubviews` hook，在 UIKit 配置/布局过程中同步改背景与 layer。 | 全部移除上述全局 hook，改为仅保留 VC 生命周期 hook、`UIScrollView` 滚动节流触发器和 `UICollectionViewCell setBackgroundConfiguration:`（调用原实现前把配置底色改成透明）；透明清理由 `AM27MaintainTransparency` 在主队列异步执行（页面初次布局、缩放停止、滚动节流），绝不在 layout/setter 回调中改层级。 |
| 专辑/歌单封面栏（页头）没有背景色、仍是白底 | 首次深扫早于页头 cell/reusable header 创建，后续布局不再深扫；`UICollectionReusableView` 与 `_UISystemBackgroundView` 未被清到底。 | 异步维护会遍历可见页面容器，清理 root/子 VC 视图、滚动视图、`UICollectionView`/`UITableView`、`UICollectionViewCell`、`UICollectionReusableView`/`UITableViewHeaderFooterView` 以及 `_UISystemBackgroundView` 渲染子树，并在页头出现后的多个延迟时点补扫（0.16/0.55/0.95/1.45s）。 |
| 歌手页横屏中间出现白色竖条 | 窄竖向 `CAGradientLayer` / 分隔容器在页头异步创建时未被清理。 | 维护扫描会清掉窄竖向渐变条的 colors 和窄条的不透明底色（浅色/深色模式均生效），横竖屏与缩放后同样执行。 |
| 点进歌曲返回歌手页背景色概率变化 | 每次布局/返回都会重新扫描可见封面，封面图 from 1200→600 变化导致重新取色。 | 页面首次选中主封面后锁定 `lastImageIdent` 与 `baseColor`，后续布局、返回、缩放、前后台刷新都不再换图；仅在还没有选中封面时按 0.4s 重试（最多 20 次）。 |
| 歌手页取色与歌手封面不协调 | 原取色是 16×16 简单均值，容易发灰/偏色。 | 改为 Apple Music 风格的鲜艳主色提取：24×24 采样、忽略近黑/纯白背景像素、按饱和度与中间亮度加权、取最强色相簇（含相邻簇）后夹紧饱和度/明度；优先选择页面上方主视觉封面。 |
| 窗口缩放/竖屏大小后背景色失效、歌手封面消失、掉帧 | 尺寸每次变化都触发同步深扫；歌手页判定依赖会随布局变化的子 VC，缩放时误判为非歌手页而 restore/teardown；布局热路径反复扫描 header/导航栏。 | 缩放时只同步更新背景 layer frame，透明维护用 0.14s debounce 在停止缩放后执行；歌手页判定加 sticky 标记，缩放期间不再丢失背景色/字标；缓存页头宿主和 leading inset，重 UI（置顶/字标）节流到 0.08s 并在 0.10s 后补一次布局。 |

### 未实现（后续阶段）

- M6 AutoMix 原版效果（仅保留交叉淡入淡出说明，未做半成品上线）；M3.1 跨重启持久直达（可选增强）
- 不实现：DRM/解密/账号 token/付费校验（不触碰）、服务端能力（Siri AI / Friends / Concerts）、Selfie Sing、自定义字体、`ArtistViewController` 资料库本地艺人页（M4 再评估）

---

## 2. 安装 / 升级（v0.9.28 定稿）

1. 安装 `packages/com.am27.music_0.9.35_iphoneos-arm64.deb`（覆盖升级即可；设置文件和置顶数据保留）。
   - 命令行：`/var/jb/usr/bin/dpkg -i com.am27.music_0.9.35_iphoneos-arm64.deb && killall -9 Music`
   - 若设备的系统「设置」里没有出现「AM27 Music」条目，请确认已安装 PreferenceLoader；它负责加载 `/var/jb/Library/PreferenceLoader/Preferences/AM27Music.plist` 和 `AM27MusicPrefs.bundle`。
2. **强制退出「音乐」App 后重新打开**（首次升级后执行一次；之后设置面板的修改即时生效）。
3. 验证日志（Filza 搜 `am27_music.log`，在音乐沙盒数据根目录）：
   ```
   [AM27] AM27 Music 0.9.35 loaded. version=0.9.35 ... coverBackground=1 pinnedEnabled=1 liquidBarEnabled=1 source=... log=...
   [AM27] hooked ...（M1 8 条 + M2 6 条 + 2 个泛型 ContainerDetail 类 × 2 方法）
   [AM27] all hooks ready after N attempt(s): specific=21/21 genericContainerMethods=4
   [AM27] hero artwork catalog picked on MusicApplication.JSDrivenViewController: MPArtworkCatalog (scanned=N)   ← v0.9.7 BFS 找到封面 catalog；未找到时记一次 hero artwork catalog miss
   [AM27] catalog thumbnail request type=artist via=catalog160 token=...   ← 160px 首帧取色路径已生效
   [AM27] cover nav claimed on MusicApplication.JSDrivenViewController bar=MusicApplication.NavigationBar coverVisible=1   ← 进入歌手页并识别到封面可见
   [AM27] cover nav mask restored on MusicApplication.JSDrivenViewController   ← 滑到封面以下后恢复磨砂遮罩
   [AM27] cover nav mask removed on MusicApplication.JSDrivenViewController    ← 滑回封面顶部后再次去除遮罩
   [AM27] navbar styled: MusicApplication.NavigationBar (accent=0 transparent=1)   ← 仅封面可见时 transparent=1；滑到封面以下/离开歌手页应回到 transparent=0（日志仅在状态变化时打印，不再刷屏）
   [AM27] hook skipped ... didMoveToWindow: ... is inherited on ... (global superclass hook avoided)   ← 目标类继承而未自带该方法时的安全降级，不是失败
   [AM27] cover colour cache path=... ; cover colour cache loaded N entries
   [AM27] cover backdrop created on MusicApplication.AlbumDetailViewController ...
   [AM27] cover containers cleared on MusicApplication.AlbumDetailViewController: N
   [AM27] cover artwork picked on MusicApplication.AlbumDetailViewController: image={...}
   [AM27] cover colours set on ...: base=... style=dark source=cache|native-catalog|native-analyzer|native-thumb|local-thumb|local-dominant
   [AM27] liquid glass floating bar created for MusicApplication.MiniPlayerViewController   ← 首次创建液态玻璃底栏
   [AM27] pin title resolved on ... type=playlist title=love
   [AM27] pin button added on MusicApplication.PlaylistDetailViewController host=… frame=… title=love
   [AM27] pinned store path=/var/jb/var/mobile/Library/Preferences/com.am27.music.pins.plist
   [AM27] cover colour cache path=/var/jb/var/mobile/Library/Preferences/com.am27.music.covercolors.plist
   [AM27] native colour analyzer algo=... bg=(...) light=...
   ```

---

## 3. 设置（系统设置面板 + com.am27.music.plist）

**推荐：打开系统「设置 → AM27 Music」**，直接在面板里切换全部开关；修改后 Darwin 通知会立刻触发运行中的音乐 App 重新读取并刷新/恢复界面。面板还提供「恢复默认设置」。

底层仍兼容直接编辑 plist。读取顺序：在 `/var/mobile/Library/Preferences/com.am27.music.plist` 与 `/var/jb/var/mobile/Library/Preferences/com.am27.music.plist` 中选取**最近修改的合法 plist**（设置面板会把同一份内容同步写入两个可写位置）→ `NSHomeDirectory()/AM27Music.plist` → `NSTemporaryDirectory()/AM27Music.plist`；都找不到用内置默认（全开、glass）。日志 `source=` 显示实际生效路径。

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Enabled</key><true/>              <!-- 总开关 -->
    <key>SafeMode</key><false/>            <!-- 安全模式：true 时不装任何 hook -->
    <key>AccentBlue</key><true/>           <!-- M1 蓝强调色 -->
    <key>AppearanceEnabled</key><true/>    <!-- M1 外观材质开关 -->
    <key>AppearanceStyle</key>             <!-- glass=半透明 / tint=着色 -->
    <string>glass</string>
    <key>CoverBackground</key><true/>      <!-- M2 整页封面取色背景 -->
    <key>PinnedEnabled</key><true/>         <!-- M3 置顶按钮 + 置顶栏 -->
    <key>ArtistPageEnabled</key><true/>     <!-- M4 原生头部歌手名字 Logo -->
    <key>LyricsLandscapeEnabled</key><true/> <!-- M5 横屏歌词封面融合 -->
</dict>
</plist>
```

改完设置：**强杀音乐重开**，或切后台再回前台（`UIApplicationDidBecomeActiveNotification` 自动重读并重新应用/恢复原界面）。布尔值接受 `true/false/1/0/yes/no` 字符串；`AppearanceStyle` 接受 `glass/translucent` 或 `tint/colored` 或 0/1。

---

## 4. 卸载与回滚（v0.9.3 定稿）

**正常卸载（保留用户偏好设置）：**

```sh
/var/jb/usr/bin/dpkg -r com.am27.music && killall -9 Music
```

**彻底清除（卸载并清理本插件全部自有文件）：**

```sh
/var/jb/usr/bin/dpkg -P com.am27.music && killall -9 Music
```

`postrm` 的行为：
- `remove`：删除置顶存储 `com.am27.music.pins.plist`；包内 dylib/filter、`AM27MusicPrefs.bundle`、`AM27Music.plist` 设置入口由 dpkg 自动移除；用户设置 plist 作为 conffile 保留。
- `purge`：额外清理 `/var/jb/var/mobile/Library/Preferences/com.am27.music.plist` 与 `/var/mobile/Library/Preferences/com.am27.music.plist`，对原 App 零残留。

手动删除 / Filza 回滚（任选其一）：
- 删除 `/var/jb/Library/MobileSubstrate/DynamicLibraries/AM27Music.dylib` 和 `AM27Music.plist`
- 删除 `/var/jb/Library/PreferenceBundles/AM27MusicPrefs.bundle`
- 删除 `/var/jb/Library/PreferenceLoader/Preferences/AM27Music.plist`
- 删除 `/var/jb/var/mobile/Library/Preferences/com.am27.music.plist`（可选）
- 删除 `/var/jb/var/mobile/Library/Preferences/com.am27.music.pins.plist`（置顶数据）
- 之后强杀音乐重开，无需重启设备。

**紧急回滚（页面异常/疑似崩溃时）：** 打开「设置 → AM27 Music」开启「安全模式」或关闭「启用插件」，回到音乐 App 即恢复原生；如果设置面板打不开，用 Filza 删除 dylib + filter（或改 plist `Enabled=false` / `SafeMode=true`）后强杀音乐重开。

**按功能单独回滚（面板或 plist 均可）：** `CoverBackground=false` 关闭 M2 取色背景；`AccentBlue/AppearanceEnabled=false` 关闭 M1 主题；`PinnedEnabled=false` 关闭 M3 置顶；`ArtistPageEnabled=false` 关闭 M4 字标；`LyricsLandscapeEnabled=false` 关闭 M5–M7 横屏播放页与歌词融合。单项关闭不影响其他模块；关闭/恢复由 `AM27RefreshAll` 按原值记录还原。

---

## 4.1 v0.2.1 修复记录（相对 0.2.0）

1. **专辑 / 歌单详情页点进去全黑、无内容**：0.2.0 在泛型父类 `_TtGC16MusicApplication29ContainerDetailViewController…` 上装 hook，但实例的实际类是其子类 `MusicApplication.AlbumDetailViewController` / `PlaylistDetailViewController`；hook 里按实例类名查原始 IMP 查不到 → 原始 `viewDidLoad` / `viewDidLayoutSubviews` 没被调用，页面内容没构建。0.2.1 改为沿父类链查找原始 IMP（`AM27ContainerOrigIMP`），原方法一定会先执行，再套我们的背景。
2. **取色恒为白色**：16.4.1 上 `MPArtworkColorAnalyzer` 的 `analyze` 返回白色（日志 `base=UIExtendedGrayColorSpace 1 1`）。0.2.1 弃用该系统分析器，直接用自绘 16×16 位图平均色 + 渐变层饱和度/亮度增强。
3. **页面识别补全**：`AM27IsCoverPageVC` 现在用 `isKindOfClass:` 识别 `JSDrivenViewController` 的全部子类（JSListenNowTabViewController / JSTabViewController 等），并显式识别 `AlbumDetailViewController` / `PlaylistDetailViewController`（用于设置重载/回前台的刷新恢复）。
4. 日志降噪：`hero artwork view` 不再每次 layout 都打印，仅在新封面被选中时打印一次 `cover artwork picked on …`。

---

## 4.3 v0.2.3 修复记录（相对 0.2.2）

1. **点开专辑空白（0.2.1 是同源崩溃）**：日志实证 `WARN Container.viewDidLoad orig IMP is our own replacement on MusicApplication.AlbumDetailViewController`——对两个 Swift 泛型特化类用 `MSHookMessageEx` 时，Album 类拿到的「原始 IMP」其实是我们的替代函数（Playlist 正常）。0.2.1 无保护 → 无限递归崩溃；0.2.2 加了跳过 → 原始 `viewDidLoad`/`viewDidLayoutSubviews` 没执行、页面空白。0.2.3 改用运行时 `class_copyMethodList` + `method_setImplementation` 精确替换该类自己的方法并获取真实原始 IMP（继承方法则 `class_addMethod` 覆盖），不再依赖 `MSHookMessageEx` 的返回值；日志会打印 `hooked generic ContainerDetail class … viewDidLoad orig=… repl=…`。
2. **滚动后/懒加载区域变黑、滑回顶部原背景也变黑**：滚动会复用/新建 cell 并重新套上 App 自己的深色底，而 VC 的 `viewDidLayoutSubviews` 在滚动时不触发，漏掉的新视图没被清底。0.2.3 增加三重自愈：① hook `UIScrollView -setContentOffset:` / `-setContentOffset:animated:`，滚动时按页合并（每轮主队列至多一次）重新清底；② 每个封面页驻留一个 0.25s 的轻量 `NSTimer`，页面在屏期间周期补清（离屏自动失效）；③ 视图树标记所属封面页（`AM27PageOwner`），只在封面页子树内生效。
3. **部分黑色块是画在 `CALayer` 上而非 `UIView.backgroundColor`**：递归清底新增对 `view.layer.backgroundColor`（alpha ≥ 0.6）的清理与原值记录/恢复（例如部分 JS 内容块、About 文本底板、列表容器）。
4. 分页/滚动清理均保留原色记忆（`cover_container_bg` / `cover_layer_bg`），关闭 `CoverBackground` 后按记录恢复。

---

## 4.4 v0.2.4 修复记录（相对 0.2.3）

1. **任意专辑空白**：0.2.3 日志显示 Album 泛型特化类在 `class_copyMethodList` 读到的 IMP 已经是我们的替代函数（与 Playlist 特化共用同一份 ObjC 方法列表），导致 `orig IMP missing`、原始 `viewDidLoad`/`viewDidLayoutSubviews` 从未执行。0.2.4 在 hook 阶段遇到 `old == repl` 时，从 `gAM27ContainerOrigIMPs` 中同后缀（`|viewDidLoad` / `|viewDidLayoutSubviews`）的兄弟特化键复制真实原始 IMP 到当前类键；`AM27ContainerOrigIMP` 查不到时也按同样规则兜底，并过滤掉指向替代函数本身的伪 IMP。
2. **快速滑动时上方几行掉黑**：根因是 cell 复用/新建时 App 在 `UIScrollView` 滚动回调之后又重新 `setBackgroundColor:` 套上不透明底色（以及滚动事件合并刷新存在一帧延迟）。0.2.4 新增 `UIView -setBackgroundColor:` hook：只要视图位于封面页子树内、新颜色 alpha ≥ 0.6 且不在排除名单，就记录原值并即时改为透明，从源头阻止黑底被重新刷上（`specific=17/17`）。
3. **艺人页（TAEYEON / Bruno Mars）顶部与底部竖向黑色渐变分隔条**：黄圈处的黑条是窄而高的 `CAGradientLayer` 渐变淡出视图（列间/区域边界的分隔渐变），此前清理只处理 `backgroundColor` / `layer.backgroundColor`。0.2.4 在 `AM27ClearBackdropContainers` 中新增规则：位于封面页子树内、可见宽 ≤ 90pt 且高 ≥ 120pt 的 `CAGradientLayer` 视图，记录原 colors 后置为透明；关闭 `CoverBackground` 或恢复原界面时按 `cover_gradient_colors` 原样还原。
4. 其余保持不变（M1 主题层、CoverBackground 整页取色、分割线等样式项后续再处理）。

## 4.5 v0.2.5 修复记录（相对 0.2.4）

1. **点进歌单/专辑/资料库先黑一下再出背景色**：日志显示两个原因——① 页面刚创建时背景层 `gradLayer` 已挂上但 colors 为空，首帧透出 App 自己的纯黑底，约 60–150ms 后取色完成才填色；② 首轮取色误选了页面里的 21.5×20.5 小图标（`image={21.5, 20.5}`），先算出 `base=0 0 0` 再切到真正封面。0.2.5 在背景层创建的同一次调用里立即填入中性深蓝灰占位渐变（`base=(0.16, 0.20, 0.28)`），取色完成后替换；同时 `AM27FindHeroArtworkImage` 只接受宽高均 ≥ 64pt 的图片，忽略小图标。
2. **快速滑动时底部/新行仍掉黑**：cell 复用/新建时 App 往往在 cell 还没挂到页面上之前就设了不透明黑底，此时 `setBackgroundColor:` hook 找不到所属封面页而放行；挂上去后要等下一轮刷新才清，连续快滑就持续露出黑行。0.2.5 新增 `UIView -didAddSubview:` hook（`specific=18/18`）：新视图加入封面页的瞬间同步递归清理其子树（含背景色、layer 背景、`backgroundView`、窄竖向渐变条），不再依赖异步刷新与 0.25s 定时器；同时允许清理 `UIImageView` 的不透明背景色（不改 `image`/`layer.contents`，不影响封面图本身）。
3. 其余（专辑空白、艺人页竖向黑条）沿用 0.2.4 修复并保持。

## 4.6 v0.2.6 修复记录（相对 0.2.5）

1. **歌单/专辑点进去第一首往下先黑再上色**：歌曲列表的 `UICollectionView`/容器常带不透明黑底，之前 `didAddSubview` 快速清理要求 `subview.window != nil`，列表在页面根视图挂上窗之前就被添加 → 跳过清理，只能等下一次 layout 时整页清（约 150–200ms，正好是黑一下的时长）。0.2.6 放宽为“只要页面根视图也还没上窗，就允许提前清理”；并在清背景色时同步把 `layer.opaque` 置 NO（否则 CALayer 仍按不透明图层画黑）。
2. **快速滑动残留黑行**：`UIBackgroundConfiguration` 会在 cell 的 `layoutSubviews` 期间重新把系统背景视图刷成黑，此时 `setBackgroundColor:` 与 `didAddSubview:` 都已结束，只能等下一轮滚动异步刷新（约 1–3 帧）。0.2.6 新增 `UICollectionViewCell -layoutSubviews`、`UITableViewCell -layoutSubviews` 两个 hook（`specific=20/20`）：cell 每次布局完成后立刻同步复清自身子树，赶在渲染前完成。
3. **诊断**：日志新增 `darkprobe[...]` 一次性诊断（最多 14 条），若还有黑块，会打印残留黑视图的类名、frame、背景色、`layer.opaque`、是否被跳过等，便于下一轮精确定位。

## 4.7 v0.2.7 修复记录（相对 0.2.6）

1. **残留黑底的真实来源**：0.2.6 日志显示歌单页 01:11:17.644 创建背景层后，直到 17.945（约 300ms 后定时器整页清）才清掉 20 个视图——说明 `UIView -setBackgroundColor:` / `didAddSubview:` / cell `layoutSubviews` 都没抓到列表 cell 的黑底，App 走的是 `UIView` setter 之外的路径（`CALayer.backgroundColor` 直接写、或 `UIBackgroundConfiguration` 内部刷背景）。
2. **新增 `CALayer -setBackgroundColor:` hook**：当 layer 的 delegate 是封面页内的 UIView、新颜色不透明时，直接记录原值并改为透明——封住所有绕过 UIView setter 的 layer 写入。
3. **新增 `UICollectionViewCell -setBackgroundConfiguration:` hook**：`UIBackgroundConfiguration` 在 cell 上应用背景配置时不经过 `setBackgroundColor:`，hook 在设置后立刻同步复清 cell 子树（`specific=22/22`）。
4. **诊断增强**：`darkprobe` 只记录真正的不透明深色背景/子图层深色/UIVisualEffectView（不再被 `layer.opaque` 提示占满配额，并按类限流）；页面创建后 1.5s 内的清理会打印 `earlyclear view=… frame=… bg=… src=view/layer/backgroundView`，若仍有黑块可直接从日志看出是哪个类、哪条路径。

## 4.8 v0.2.8 修复记录（相对 0.2.7）

1. **0.2.7 日志证据**：`darkprobe` 显示残留黑底来自 cell 的 `_UISystemBackgroundView` 内部子视图 `UIView`，其 backgroundColor 是动态系统色 `tableCellPlainBackgroundColor`（深色模式下纯黑）；`earlyclear` 在页首约 0.29s 的整页清理里一次清了 19–20 个这样的视图。说明这些背景色是在 cell 还在**复用池/离屏**（还没挂进封面页子树）时由 App 设置的——此时 `AM27CoverVCForView` 返回 nil，`setBackgroundColor:` hook 放行；随后 cell 挂上屏幕时 `didAddSubview:` 也没有被列表内部添加路径触发，只能等定时器整页清。
2. **离屏复用 cell 拦截**：`UIView -setBackgroundColor:` hook 新增判断——虽然当前不在封面页子树内，但如果 `v.window == nil`（离屏/复用池）且父视图链 10 层内有 `UICollectionViewCell`/`UITableViewCell` 祖先，且已有封面页激活，就把不透明背景直接改透明并记录原值（日志 `offscreen cell bg suppressed`），等 cell 挂上屏时已经是透明底。
3. **列表布局后同步复清**：新增 `UICollectionView -layoutSubviews`、`UITableView -layoutSubviews` hook（`specific=24/24`）：列表每次布局完成（含 `willDisplayCell:` 之后的重新配色）同步清一遍页面子树，赶在帧提交前，不再依赖滚动事件/定时器的异步刷新。
4. `darkprobe` 修正：检测子图层时忽略 delegate 为 UIView 的子视图 layer，避免误报。

## 4.9 v0.2.9 修复记录（相对 0.2.8）

1. **0.2.8 日志证据**：`darkprobe[pre]` 在 cell 已上屏时仍抓到两两成对的普通 `UIView`（frame 与行一致，bg=`<UIDynamicSystemColor … name = tableCellPlainBackgroundColor>`），紧接着 `earlyclear` 才清掉。说明背景视图是在**还没有 cell 祖先**（尚未插入 cell / cell 在池中）的时候就被设上了 `tableCellPlainBackgroundColor`，0.2.8 依赖“父视图链里有 cell”的判断同样没拦住；`didAddSubview`/列表 `layoutSubviews` 也没在这些视图上触发。
2. **按动态色名全局拦截**：`UIView -setBackgroundColor:` hook 中直接识别 `color.description` 包含 `tableCellPlainBackgroundColor` 的动态系统色，只要封面页功能开启，无论视图当时是否挂在页面上都立即改透明并记录原值（会排除 NowPlaying / MiniPlayer / Sidebar / PaletteContainer 这些不改造的区域；日志 `cellPlain bg suppressed`）。
3. **cell 上窗即清**：新增 `UIView -didMoveToWindow` hook（`specific=25/25`）：`UICollectionViewCell` / `UITableViewCell` 一挂进窗口且能追溯到封面页，就同步清一遍自身子树，作为复用 cell / 首次上屏的最后一道保险。

## 4.10 v0.3.0 新增记录（相对 0.2.9）

1. **M3 置顶入口**：自绘 `pin` 圆形按钮，按页面类型自动出现于歌单详情、专辑详情、目录艺人页；点击置顶/取消置顶，图标 `pin.fill` 高亮并写入独立 plist；`×` 或置顶栏胶囊菜单可取消；0.25s 页面刷新与前台唤醒都会同步按钮与置顶栏状态。
2. **自绘置顶栏**：位于「现在就听」顶部（自动避让 `MusicApplication.NavigationBar`），横向可滚动胶囊，显示类型图标 + 标题 + `×`；无置顶时隐藏；不修改原 App 数据源与任何资料库数据库。
3. **独立存储与清理**：`com.am27.music.pins.plist` 独立于原 App，`postrm` 在卸载/清除时删除，实现卸载零残留。
4. **隔离 M2**：M3 的创建/刷新在 `AM27PageApplyInner` 的 `CoverBackground` 开关判断之前执行，关掉封面背景也能正常置顶；所有自绘视图类名带 `AM27Pin` 前缀，已加入 M2 清底排除名单，互不干扰。

## 4.11 v0.3.1 修复记录（相对 0.3.0）

1. **置顶栏挡住「现在就听」首个板块标题**：置顶栏原来浮在页面根视图顶部、直接盖在 `Top Picks for You` 标题上。0.3.1 找到「现在就听」页的主滚动视图（`UICollectionView` / 纵向 `UIScrollView`），有置顶项时把顶部 `contentInset` 额外增加 58pt（置顶栏 44pt + 上下间距），让首个板块标题完整落到置顶栏下方；取消全部置顶/关闭开关时按记录恢复原始 `contentInset.top`，返回页面不会重复累加。
2. **置顶按钮位置右移**：歌单/专辑/艺人详情页的 pin 按钮从原导航栏右侧第三个位置移到最右侧、与右上角「更多（•••）」垂直对齐（距右边缘约 16pt，保持原纵向位置），不再占用页面中部空间。
3. **置顶条目名称纠正**：日志显示专辑页 `-title` 返回的是艺人名（Terence Lam 而非专辑《隐形色》），歌单页返回的是创建者（A shuan 而非歌单 love）。0.3.1 对歌单/专辑改为优先读取 `MPModelPlaylist.name` / `MPModelAlbum.title`，读不到再用 `-title` 与页面标题兜底；艺人页仍优先 `-title`。

## 4.12 v0.3.2 修复记录（相对 0.3.1）

1. **置顶 pin 不再悬浮在整屏前台上**：0.3.1 把按钮加在页面根视图并每 0.25s 置顶，滚动时像悬浮按钮一样一直压在内容上。0.3.2 找到页面的主纵向滚动视图（优先 `VerticalStackViewController` 的 `ScrollView`，否则最大纵向 `UIScrollView` / `UICollectionView` / `UITableView`），把按钮按内容坐标加进**滚动视图内部**：初始仍位于右上角「更多（•••）」正下方，滚屏时随页面内容一起滚走，回到顶部时回到原位；找不到主滚动视图才退回根视图。
2. **置顶标题再次纠正**：日志显示详情页的 `MPModelPlaylist` / `MPModelAlbum` 不在 VC 的直接 ivar 里，而在 `containerResponse`（`MPModelResponse`）的 `results`（`MPSectionedCollection`）中。0.3.2 从 `containerResponse.results.allItems` 中按类型找模型对象读取 `name`/`title`（歌单/专辑），失败后才退回 `-title` / 页面标题；艺人页仍优先 `-title`。

## 4.13 v0.3.3 修复记录（相对 0.3.2）

1. **缩放窗口后 pin 错位到中间**：0.3.2 只按首次布局时算出的内容坐标固定按钮位置，窗口变窄/恢复后页面宽度变了、按钮仍留在旧的 x 坐标。0.3.3 每次窗口尺寸变化（`root.bounds.size` / 滚动视图宽度变化）都把 x 重新设为「滚动视图当前视口宽度 − 54」（距右边缘固定 16pt），并记录 `pin button repositioned ...` 日志。
2. **艺人页上下滑动时 pin 移位**：0.3.2 用 `convertPoint:fromView:` 按「当前滚动偏移」计算按钮的内容坐标；如果页面在滚动后或缩放中途重建按钮，pin 会被钉到页面中部（日志/视频里 R&B 艺人头像中间那个 pin 就是这样来的）。0.3.3 改为按页面顶部锚点计算内容 y：`(导航栏锚点 y − 滚动视图在页面中的 y) − adjustedContentInset.top`，与当前 `contentOffset` 完全无关；scrolling 时不再重算，已绑定到滚动视图后也不再重新搜索 host。
3. **防止子控制器重复创建 pin**：艺人页只允许顶层 `MusicApplication.JSDrivenViewController` 创建 pin 按钮，其内部 JS 子控制器不再参与（即使 `isArtistPromotionalLayoutStyle` 在子控制器上可读）。
4. **日志文件不再停更**：之前日志超过 1MB 后直接丢弃新行，导致新版日志看不到；0.3.3 改为超过 1MB 时截断文件后继续写新日志。
5. 提示：如果旧版本留下的错位 pin 仍在，强杀音乐重开后所有 pin 按钮都会按新逻辑重新创建。

## 4.14 v0.3.4 新增记录（相对 0.3.3）

1. **M3.1 置顶胶囊直达**：`AM27PinChipTarget -tapped:` 先调用 `AM27PinnedTryOpenOriginal`，从内存登记表取出原详情 VC，通过右栏详情 `UINavigationController` 重新 push / popTo 回原歌单、专辑或艺人页；成功时不再弹面板，直接返回原页面。
2. **VC 实例登记与释放**：置顶时、以及再次进入已置顶页面时登记 `type+title -> VC` 强引用（`pin retained vc ...`）；取消置顶（胶囊菜单、`×`、pin 按钮）时移除该引用（`pin released retained vc ...`）；关闭开关时清空（`pin released all retained vcs ...`）。
3. **重启回退**：App 重启后无内存实例，点胶囊会显示提示面板（`pinned direct open miss ... reason=no-retained-vc`），重新进入一次原页面即可重新登记；不修改置顶 plist 结构。
4. **关键日志**：`pinned direct open attempt/ok/miss ... type=... title=... vc=... nav=... top=... mode=push|popTo|alreadyTop`，便于对照排查。
5. **版本号**：`0.3.3 -> 0.3.4`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.15 v0.3.5 修复记录（相对 0.3.4）

1. **专辑置顶显示成歌手名**：专辑/歌单详情页的 `-title` 返回歌手/创建者名，0.3.4 的模型标题提取在部分专辑页未命中，回退到 `-title` 后把歌手名写进置顶。0.3.5 改为：`MPModelAlbum/MPModelPlaylist` 模型标题 → `PageHeaderContentViewController.pageTitle`（页面头部真正的专辑/歌单标题）→ 页面头部最大标题标签 → 最后才用 `-title`；歌单同样处理。日志新增 `pin title from page header ...` / `pin title from header label ...`。
2. **修复旧版错误置顶标题**：进入已置顶的专辑/歌单页时，如果旧置顶项标题等于该页 `-title` 的歌手/创建者名、且新标题未被置顶，插件自动把旧条目标题改成正确的专辑/歌单名（日志 `pinned migrated legacy title ... type=... old=... new=...`），并同步内存中保留的 VC 索引；艺人置顶项不受影响。
3. **直达歌手页出现两个歌手名**：复用上次保留的 `JSDrivenViewController` 时，滚动位置停在旧偏移，导致导航栏内联标题和大头部标题同时显示。0.3.5 在重新 push/popTo 前设置 `needsContentOffsetResetOnViewDidAppear`，并在展示后把主滚动视图 `contentOffset` 复位到顶部（触发 `scrollViewDidScroll:` 让导航栏标题状态刷新；日志 `pinned direct open scroll reset ... fromY=... toY=...`），再重新应用页面刷新。
4. **版本号**：`0.3.4 -> 0.3.5`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.16 v0.3.6 修复记录（相对 0.3.5）

1. **专辑置顶仍显示歌手名（根因）**：`PageHeaderContentViewController` 在专辑/歌单详情页里通常只挂在容器的 `pageHeaderContentViewController` / `pageHeaderContentView` ivar 上，并非 `childViewControllers` 成员；0.3.5 只遍历子 VC 导致找不到 `pageTitle`，退回扫描页面标签时抓到歌手名。
2. **头部标题提取补全**：`AM27PageHeaderTitleFromVC` 现在会遍历当前 VC 及其子 VC、逐层扫描所有 `pageHeader*` ivar（对象类型），再直接读取 `PageHeaderContentViewController.pageTitle` 或 `PageHeaderContentView.title`（兼容 `NSAttributedString`）；仍找不到时再扫描视图树里的 `PageHeaderContent*` 视图。日志命中会记 `pin title from page header ... title=...`。
3. **不再提前缓存错误标题**：专辑/歌单页在模型与页面头部标题都未就绪时返回 pending，每 0.8s 重试（日志 `pin title pending ... tries=N`）；到第 6 次仍拿不到才允许 `-title`/标签兜底，避免把歌手/创建者名永久写进置顶。
4. **旧错项自动迁移**：进入已置顶专辑/歌单页时，仍按 0.3.5 的 `pinned migrated legacy title ... old=<歌手> new=<专辑名>` 逻辑自动把旧条目标题改正确。
5. **版本号**：`0.3.5 -> 0.3.6`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.17 v0.4.0 新增记录（相对 0.3.6）

1. **M4 艺人页大播放按钮**：只在目录艺人页生效，自绘 64pt 红色圆形按钮定位并覆盖在原生 `MusicPageHeaderPlayButton` 上；点击调用原生按钮 `sendActionsForControlEvents:UIControlEventTouchUpInside`，复用原 App 播放状态，不自行调用播放器。日志 `artist big play forwarded to native class=...` / `artist big play miss`。
2. **「最新发行」头部**：导航栏下方左侧挂玻璃胶囊「最新发行」，点击查找原生 `Latest Release` 标题并滚动主滚动视图至该板块；日志 `artist latest chip scrolled to ...`。
3. **自绘控件嵌入滚动视图**：两个控件都加入页面主 `UIScrollView` 内容，跟随页面滚动，不悬浮遮挡；`AM27Artist` 前缀已纳入 M2 清底排除。窗口尺寸变化/页面刷新会重新对齐原生按钮位置（日志 `artist overlay layout ... anchored=1`）。
4. **独立开关**：新增 `ArtistPageEnabled`（默认开启）；关闭后切后台再回前台或重开音乐即移除自绘控件，不影响 M1/M2/M3。
5. **版本号**：`0.3.6 -> 0.4.0`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.18 v0.4.1 修复记录（相对 0.4.0）

1. **艺人页出现两个播放按钮**：0.4.0 自绘大按钮直接盖在原生 `MusicPageHeaderPlayButton` 上但未隐藏原生按钮，且定位时对已在滚动视图内的原生按钮又额外加了一次 `contentOffset`，导致上下错开成两个按钮。0.4.1 改为直接用 `convertRect:toView:container` 的内容坐标（不再叠加 offset），精确定位后把原生按钮 `alpha=0` 隐藏，只保留一个 64pt 自绘播放按钮；点击仍转发原生按钮。关闭开关/离开页面时恢复原生按钮透明度。
2. **「最新发行」与原生 Latest Release 重叠**：0.4.0 把胶囊固定挂在内容顶部，刚好压在原生 `Latest Release` 文字上。0.4.1 改为查找原生 `Latest Release` 标题：在相同位置用自绘「最新发行」胶囊**替换**它，并把原生标题 `alpha=0` 隐藏，二者不再重叠；找不到原生标题时才回退到顶部默认位置。点击胶囊会定位到原生 Latest Release 板块（扫描时排除我们自己的 `AM27Artist*` 控件，避免滚动目标变成胶囊自身）。
3. **日志节流**：`artist overlay layout` 改为最多每 0.5s 记一条，避免列表布局期间刷屏。
4. **版本号**：`0.4.0 -> 0.4.1`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.19 v0.4.2 重做记录（相对 0.4.1）

1. **撤回自绘按钮**：按用户反馈移除 `AM27ArtistPlayButton`（大播放按钮）与 `AM27ArtistLatestChip`（「最新发行」胶囊）及其隐藏/替换原生视图的逻辑；原生 `MusicPageHeaderPlayButton` 与原生 `Latest Release` 标题完全恢复，不再出现重复按钮或文字重叠。
2. **使用原生头部架构加入歌手名字 Logo**：定位艺人页原生 `PageHeaderContentView`（经 `PageHeaderContentViewController.pageHeaderContentView` 或视图树查找），读取歌手名后调用原生 UIKit/CoreText 生成透明底白色字标 `UIImageView`，嵌入同一原生头部容器；同时把原生 `title` 临时置空避免「字标 + 纯文字」重复，退出页面/关闭开关时恢复。不同歌手按名称哈希稳定选用不同系统字体（Snell Roundhand、Baskerville Italic、Didot、Avenir Next Italic 等），形成专属名字签名感，不打包任何字体文件。
3. **日志**：新增 `artist logo applied on <VC> host=<class> name=<name> font=<font> frame=... hostBounds=...` 与 `artist logo miss: ...`，便于根据实际头部 bounds 微调位置。
4. **版本号**：`0.4.1 -> 0.4.2`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.20 v0.4.3 闪退修复（相对 0.4.2）

1. **进入歌手页闪退根因**：0.4.2 把原生 `PageHeaderContentView.title` 设为 `""` 导致其 `bounds` 高度折叠为 0，同时每轮布局都重复写 `title`/重建字标图片，触发原生头部反复重排；另外用 `OBJC_ASSOCIATION_ASSIGN` 缓存 host 存在悬空风险，字标 `UIImageView` 还被 M2 封面探测误当成页面封面图。
2. **修复**：`title` 改为写入不换行空格 `\u00A0` 保持原生头部高度；只在首次挂载时保存并改写一次标题，字标图片按歌手名缓存复用；移除悬空 host 指针，改为通过 `logo.superview` 恢复；新增 `AM27ArtistLogoView` 子类，并在封面探测中排除 `AM27Artist` 类，避免把字标当封面取色。
3. **版本号**：`0.4.2 -> 0.4.3`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.21 v0.4.4 名字 Logo 原生样式（相对 0.4.3）

1. **改用原生文本渲染**：撤销按歌手名随机选自定义字体与 CoreText 字标图片；改用原生 `UILabel` + 系统粗体 `UIFont systemFontOfSize:40 weight:Bold`、纯白 `UIColor`、无阴影，贴合 Apple Music 原生头部标题形状和颜色。
2. **修复字母裁切**：原先 `drawInRect:` 绘制区域高度不足导致 y/g 等下行字母被裁；改用 UILabel 原生行高与 `sizeToFit` 逻辑，完整显示全部字母。
3. **居中显示**：字标在 `PageHeaderContentView` 宽度内水平居中，并在头部高度内垂直居中。
4. **版本号**：`0.4.3 -> 0.4.4`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.22 v0.4.5 Apple 艺人 Logo + 位置 + 动态封面（相对 0.4.4）

1. **拉取 Apple Music 原生艺人 Logo**：从公开的 Apple Music 艺人页 `artistLogo`（Apple Music for Artists 上传的专属透明字标）解析并下载 PNG，缓存到 `tmp/AM27ArtistLogoCache`；艺人没有上传 Logo 时回退原生系统粗体文字。示例（Ariana Grande）已确认可取得 `ariana grande` 花体透明字标。
2. **位置对齐 Latest Release**：去掉居中，改为左对齐并优先取原生 `PageHeaderContentView.leadingStackView` 的 x，其次取原生 `Latest Release` 标题的实际 x，兜底 44pt；字标在原生头部底部对齐并向上延伸。
3. **动态封面冲突修复**：M2 清底排除 `Promotional`、`ArtworkComponent` 相关视图，不再清空 `PromotionalParallaxViewController` 的 JS 背景色，保留原生动态艺人封面/视差容器。
4. **版本号**：`0.4.4 -> 0.4.5`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.29 v0.6.1 修复封面跳动/歌词闪烁/动态封面（相对 0.6.0）

1. **封面跳动根因**：v0.6.0 每次 `viewDidLayoutSubviews` 都先还原 transform、重新查找封面并重建 aura/blurEdge，且修改 view.transform 又触发新的 layout，形成 20ms 级循环，并在 `ArtworkComponentImageView` 与 `ArtworkComponentVideoView` 间来回切换、反复 teardown/apply。v0.6.1 增加 `gAM27M6InApply` 重入保护，全部改用 `CALayer.transform` + `CATransaction disableActions`，不再触发布局循环；一旦选定封面视图就保持稳定，只有它离开窗口/隐藏才重选。
2. **动态封面优先**：在正在播放页子树内查找封面时优先选择 `ArtworkComponentVideoView`，其次才是静态 `ArtworkComponentImageView`，并把原生视频视图整体放大到满屏，原生视频播放层不替换、不截图，动态封面可正常播放。
3. **去边框**：歌词页隐藏原生背景不再只看类名，改为识别所有非子 VC 视图的满屏背景子视图并隐藏（保留 `SyncedLyricsViewController` / `StaticLyricsContentViewController` 等歌词内容视图），同时继续清零根背景/圆角/边框，去掉右侧圆角卡片边界。
4. **歌词不再闪烁**：移除 `viewWillDisappear` 的 teardown 钩子，避免切歌时先拆后建造成歌词闪一下；只在竖屏/关闭开关/非右侧面板时恢复。
5. **版本号**：`0.6.0 -> 0.6.1`。

## 4.28 v0.6.0 iOS 27 横屏无边框播放页重做（相对 0.5.3）

1. **1:1 参考最新原生播放页**：左侧封面不再是小方块+小光晕，而是直接放大原生封面视图到满屏高度（约 0.7 屏宽）并贴左全出血，形成无边框大画幅；封面右缘 54%→96% 透明羽化，并在右缘叠加实时毛玻璃条，形成边缘模糊过渡。
2. **保留原生动态封面架构**：直接操作原生 `ArtworkComponentImageView` / `ArtworkComponentVideoView`（优先 VideoView），只改 transform 和蒙版，不替换视图、不截图替代，因此动态封面仍由原生视频层播放。
3. **歌词页覆盖在画面上**：`MusicNowPlayingLyricsViewController` 只透明化根背景/图层底色/圆角/边框，并仅隐藏 delegate 不是 UIView 的独立背景图层（不会再误隐藏歌词视图层），因此歌词和翻译保持完整；叠加一层 0→10%→32% 黑的可读性渐变。
4. **全屏环境层**：在正在播放页最底层插入封面模糊 ambient（仅在尚未有图时截图一次，静态图直接复用），让右侧歌词背景也有封面色彩过渡。
5. **版本号**：`0.5.3 -> 0.6.0`。

## 4.27 v0.5.3 回退破坏性 M5 + 非破坏式封面边缘模糊（相对 0.5.2）

1. **修复歌词消失**：0.5.2 把歌词根层下所有满屏 `CALayer` 的 opacity 设为 0，而歌词子 VC 的 view layer 正是满屏，导致歌词整体不可见。0.5.3 删除所有歌词面板改动（不透明化/去圆角/隐藏背景/清子图层），完全恢复原生歌词。
2. **修复封面/动态封面消失**：0.5.2 隐藏了满屏 `UIImageView` 背景并改动正在播放页根背景，误伤原生封面/动态封面层。0.5.3 不再隐藏任何原生视图、不改根背景、不改歌词面板，只新增一个紧贴封面下方的模糊光晕子视图。
3. **非破坏式边缘模糊**：光晕位于 `art.superview` 中、插入在封面视图 z 序下方，只向外扩 26pt；使用封面当前帧/图片+暗色毛玻璃，圆角匹配封面。原生封面（包括 `ArtworkComponentVideoView` 动态封面）仍在最上层原样播放。
4. **版本号**：`0.5.2 -> 0.5.3`。

## 4.26 v0.5.2 横屏无边框播放页 + 边缘模糊（M5 重做，相对 0.5.1）

1. **根治 0.5.1 完全无效果**：旧版封面查找在遇到非目标类时 `continue`，直接跳过整棵子树，导致从未命中可见封面。新版遍历所有子视图，仅按可见方形区域（240pt+、比例 0.80–1.25、位于左侧）匹配 `MusicArtworkComponentImageView` / `MusicArtworkComponentVideoView`。
2. **iOS 27 风格播放页**：在横屏 `MusicNowPlayingControlsViewController` 底层插入全屏环境层，使用当前封面 overscan 铺满 + 暗色毛玻璃 + 径向边缘暗角，实现无边框与边缘模糊；同时隐藏原生满屏不透明背景并透明化歌词面板（去圆角、去边框、去自带背景），让背景从封面延续到歌词区。
3. **不破坏动态封面**：只读取封面用于背景，从不替换、遮盖或给原生封面加 mask；动态封面（`ArtworkComponentVideoView`）照常播放；静态封面歌曲保持原生静态封面。读不到静态帧时自动跳过环境层。
4. **歌词可读性**：仅覆盖一层极轻的右深左浅渐变（0 → 8% → 34% 黑）。
5. **版本号**：`0.5.1 -> 0.5.2`。

## 4.25 v0.5.1 横屏歌词融合修正（相对 0.5.0）

1. **修复界面怪异**：v0.5.0 误把窗口内另一张 `MusicArtworkComponentImageView`（播放队列/推荐封面）当作左侧方形封面并整张铺进歌词面板，出现巨大的重复文字和硬边分界。v0.5.1 不再复制/模糊任何封面图。
2. **改为透明面板透出原生环境背景**：仅把 `MusicNowPlayingLyricsViewController` 的面板底色与圆角背景透明化，并隐藏其自带的背景子视图，让正在播放页原生封面环境色无缝延伸到歌词区；叠加很轻的右深左浅渐变保证歌词可读。
3. **精确封面选择与淡出**：只匹配左侧方形、位图比例 0.82–1.22、宽 240–58% 屏宽的 `ArtworkComponentImageView`，对其右缘 72%→100% 做透明蒙版；找不到就完全不改动原生 UI。
4. **完整恢复**：竖屏、退出歌词或关闭 `LyricsLandscapeEnabled` 时恢复面板底色、圆角、隐藏子视图与封面蒙版。
5. **版本号**：`0.5.0 -> 0.5.1`。

## 4.24 v0.5.0 横屏歌词封面融合（M5，相对 0.4.6）

1. **iOS 27.3 风格横屏歌词**：仅在横屏且歌词面板位于右侧时生效；抓取左侧最大静态封面（`UIImageView.image`，跳过 MiniPlayer、导航栏、背景等），在右侧歌词面板底层插入 `AM27LyricsBlendView`：封面铺满 + 暗色毛玻璃 + 横向渐变遮罩，使封面色彩自然渗入歌词区。
2. **消除硬分界**：对左侧封面图层加 66%→100% 透明渐变 mask，右缘融入歌词面板；原封面没有 mask 才加，原有 mask 不覆盖，退出歌词/切竖屏/关闭开关时恢复。
3. **安全回退**：读不到静态封面（例如纯视频动态封面）时自动移除环境层，不破坏原生动态封面和歌词布局，并写 `lyrics landscape blend` 日志。
4. **独立开关**：新增 `LyricsLandscapeEnabled`（默认开）；`AM27RefreshAll` 也会立即应用/撤销。
5. **版本号**：`0.4.6 -> 0.5.0`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.23 v0.4.6 艺人 Logo 闪动/照片误抓修复（相对 0.4.5）

1. **无 Logo 艺人名字消失变成照片**：根因是页面里 `"artistLogo":null` 后紧跟 `circleArtwork` 头像的 `"url"`，旧解析匹配到 `"artistLogo"` 键后直接取下一个 URL，把圆形头像当成 Logo。现已严格匹配 `"artistLogo":{` 对象，`null` 直接判为无 Logo，并更换缓存目录为 `AM27ArtistLogoCache2` 清掉旧的错误头像缓存；无 Logo 艺人回退原生粗体名字。
2. **有 Logo 的艺人先闪原始粗体名字**：拉取期间不再显示 fallback 文字，原生标题置空并暂时隐藏字标容器，拿到 Apple 官方字标后直接显示；只有确认无 Logo 才显示粗体文字。
3. **左对齐 Latest Release**：优先取页面内 `Latest Release` / `最新发行` 标签实际 x，兜底 44pt，不再采用 leadingStackView 的 8pt。
4. **版本号**：`0.4.5 -> 0.4.6`（`AM27_VERSION_STRING`、`layout/DEBIAN/control`、README、包名）。

## 4.2 v0.2.2 修复记录（相对 0.2.1）

1. **一点开专辑就闪退**：0.2.1 的取封面函数会对类名含 `Artwork/Imagery/ImageView` 的非 `UIImageView` 视图读取 `layer.contents` 并调用 `CFGetTypeID`。专辑页的动效封面色视图 `MusicApplication.ArtworkComponentVideoView`（`layerClass` 为视频层）的 `contents` 不是 CF 对象，`CFGetTypeID` 直接触发野指针崩溃。0.2.2 **完全移除 `layer.contents`/`CFGetTypeID` 探测**，只读取纯 `UIImageView.image`。
2. **降低对容器 VC 的侵入**：背景由「插入子视图」改为「插入根视图 `layer` 最底层」，不再改变 `subviews` 顺序；专辑/歌单详情 `viewDidLoad` 内的套背景改为下一个主队列回合执行，并给 `AM27PageApply` 加重入保护（清背景/改图层会触发新的 layout 回调）。
3. **歌单/专辑「只有顶部有颜色、列表全黑」与各处黑色块**：0.2.1 只清页面根视图、面积 ≥50% 的直系子视图与滚动视图，漏掉了滚动视图内部的内容容器、Header 容器、CollectionView 的 `backgroundView`、以及单元格/卡片自身的黑底。0.2.2 改为**递归清底**：遍历整棵页面视图树，把可见且不透明的容器/单元格/滚视/CollectionView（及其 `backgroundView`）清为透明，并在每次布局时重新巡检，让底层取色渐变整页透出；日志会多一行 `cover containers cleared on <VC>: N` 便于确认。
4. **安全兜底**：容器详情 hook 调用原始 IMP 前检查是否为自身（防止万一重复 hook 导致无限递归）；原始 IMP 缺失时仍回退原界面并记 `WARN`。

---

## 5. 已知说明与排查（M2）

- M2 背景是「近似」实现：渐变 + 模糊封面叠层，不是 27.x 原生的动态取色系统；深色/浅色两种模式按页面特质自动切换配色。
- 若某页出现**全黑/全白背景**或原列表底色被过度清空：把 `CoverBackground` 关掉即恢复。日志里 `cover backdrop created on ...` 和 `cover colours set on ...: base=...` 可判断该页取色是否成功；`hero artwork view: ...` 会打印取到的封面视图类名与位置（发我即可定位）。
- 若某页**仍显示原背景**（我们的背景没透出）：说明还有一层不透明容器未清，日志会显示 `cover backdrop created` 但看不到 `cover colours set`/画面无变化，发我页面类型即可在 M2.1 补该层。
- 取色已改为自绘 16×16 平均色（日志 `base=UIExtendedSRGBColorSpace ...` 为正常；若再见到 `UIExtendedGrayColorSpace 1 1` 即取到纯色占位图）。
- 侧边栏选中态仍是原样（M1 已注明，通过 collectionView tintColor 渗透）。

---

## 6. 源码结构

```
AM27Music/
├── Makefile                              # Theos（rootless，arm64e+arm64，-fobjc-arc，ld64-957，CoreImage）
├── AM27Music.plist                       # filter: com.apple.Music
├── AM27Common.h / AM27Common.m           # 设置(plist)、日志([AM27])、动态配色；v0.9.14 新增 LiquidBarEnabled
├── AM27LiquidGlassConfig.h               # 液态玻璃底栏全部数值常量（可微调）
├── AM27LiquidGlassBar.h / .m             # 液态玻璃悬浮底栏（UIKit 手动模拟，不依赖 iOS 26 API）
├── Tweak.m                               # M1 8 hooks + M2 6 hooks + 2 ScrollView hooks + 泛型 ContainerDetail 动态 hooks
│                                         #   + CALayer 背景 + 取色/模糊/递归清底/恢复 + M3 置顶按钮/置顶栏/存储
│                                         #   + v0.9.14 AM27MiniPlayerApply -> AM27LiquidBarApply
├── Examples/AM27LiquidGlassMiniPlayer.xm # Objective-C (Logos) 调用示例（不参与构建）
├── Examples/LiquidGlassBarSwiftUI.swift  # 原生 SwiftUI 调用/实现示例（不参与构建）
├── com.am27.music.plist                  # 默认设置模板（与包内一致）
├── layout/DEBIAN/{control,conffiles,postrm}
└── layout/var/mobile/Library/Preferences/com.am27.music.plist
```

构建：

```sh
cd AM27Music
export THEOS="$HOME/theos"
export PATH="$HOME/ldid:$THEOS/toolchain/linux/iphone/bin:$HOME/bin:$PATH"
make package FINALPACKAGE=1
```

产物：`packages/com.am27.music_0.9.35_iphoneos-arm64.deb`

---

## 7. 下一步（需确认后再动）

- M3.1 跨重启持久直达（可选增强：当前同会话内直达已可用，重启后需重进一次原页面）
- M4 艺人页原生头部歌手名字 Logo（v0.4.2 已交付；等待真机验收位置/字号）
- M5/M6 横屏无边框播放页（v0.6.1 修复跳动/闪烁 + 优先动态视频层，等待真机横屏验证）
- M6 AutoMix 交叉淡入验证：hook `MPAVItem` 的 `shouldPerformCrossFadeTransitionWith:` / `crossFadeParameters`

---

## 4.30 v0.7.0 原生架构重做横屏播放页 + 真正启用动态封面（相对 0.6.1）

参考用户提供的 iOS 27.3 横屏歌词页截图与 Apple Music 动态封面资料后，放弃"在原生封面上叠模糊条/自绘 aura"的思路，改为直接接管 Apple Music 自己的 Now Playing 架构：

1. **版本 0.6.1 为什么仍是小方块/跳动**：`viewDidLayoutSubviews` 中每次先把上一张封面 transform 还原、再判断 `window/hidden` 重新查找，导致 native 每次布局后都触发 `restored -> applied` 20–40ms 循环；截图/录屏恰好拍到 identity 状态，所以封面仍停在 319pt 圆角卡片，且圆角/阴影/边框都在父容器上，内层 `MusicArtworkComponentImageView` 放大后被父容器裁切。
2. **改用原生 `artworkView` ivar**：直接读取 `MusicNowPlayingControlsViewController.artworkView` 作为唯一稳定容器（不再递归找内层 UIImageView、不再在 image/video 之间切换），缓存初始 frame，只有窗口尺寸变化才重新测量；`CALayer.transform` + `CATransaction` 一次性放大到满高、左贴边，不再加子视图改 frame，彻底消除跳动/闪烁循环。
3. **去掉方卡边框**：清除封面容器、所有祖先（至 controls 根视图）以及子树内每个 UIView/CALayer 的 `cornerRadius`、`masksToBounds`、`borderWidth`、`shadowOpacity`，并解除所有 `clipsToBounds`；父级不再裁切满出血封面。歌词面板继续保持全透明、无圆角、无边框。
4. **对齐 iOS 27.3 全出血 + 羽化过渡**：全屏背景改为用原生封面生成的 CoreImage 高斯模糊图（`CIGaussianBlur`，不再用黑色半透明蒙层 + 黑色毛玻璃条）；前景封面右缘改成 4 段 alpha 渐变蒙版（0.56→0.965）融进自己的模糊延续；封面底部加轻微纵向渐变保证标题/进度条/播控可读；歌词直接悬浮在模糊背景上，不再出现硬边卡片。
5. **动态封面底层逻辑**：保留原生 `Artwork.Component`（含 `imageView` / `videoView` / `videoLooper` / `isVideoArtworkAllowed` / `prefersImageArtwork`）不破坏；运行时读取 `MusicArtworkComponentImageView.artworkComponent`，强制 `isVideoArtworkAllowed=YES`、`prefersImageArtwork=NO`、`needsArtworkReload=YES`（绕过低电量/自动播放动图等限制），取出组件自带的 `videoView` 与 `AVPlayerLayer/AVPlayer`，挂到全出血封面容器内同尺寸播放；若视频已由原生 `videoLooper` 播放则只做尺寸同步，不重复创建播放器；切歌时原生组件会自行重载，附加变量记录在 `[AM27] M7 video:` 日志中。
6. **新增日志**：`M7 full-bleed player applied ... base=... scale=...`、`M7 backdrop sourced from native artwork ...`、`M7 video: allow=... prefers=... comp=... vv=... looper=... player=... attached=...`、`M7 transparent lyrics applied ...`，便于下一次直接定位是容器、背景还是视频开关的问题。
7. **依赖**：Makefile 增加 `AVFoundation` 框架；版本号 `0.6.1 -> 0.7.0`。


---

## 4.31 v0.7.1 修复点进播放页闪退（相对 0.7.0）

v0.7.0 日志停在 `M7 transparent lyrics applied` 后即闪退，定位为 0.7.0 中直接按 ObjC 运行时偏移读写 Swift 类 `_TtCV16MusicApplication7Artwork9Component` 的 `isVideoArtworkAllowed / prefersImageArtwork / needsArtworkReload / videoView / videoLooper` 字段，写入了 Swift 打包位域并可能读到非法对象指针，导致进播放页崩溃；同时 `UIColor colorWithCGColor:` 对非常规颜色空间可能返回 nil 后写入字典也会抛异常。

v0.7.1 处理：
1. **彻底移除所有 Swift 存储属性的底层偏移读写**（`AM27M7IvarAddr/IvarObject/SetBoolIvar` 全部删除），不再修改 `isVideoArtworkAllowed / prefersImageArtwork / needsArtworkReload`。
2. **动态封面改为只读探测**：通过 KVC + 视图树查找 `ArtworkComponentVideoView`、`AVPlayerLayer/AVPlayer`，只有原生组件确实已经带视频且已有 `currentItem` 时才把视频层贴到全出血容器并同步播放；不主动创建/篡改 Swift 状态，不会再因动态封面探测崩溃。
3. 获取 `artworkView` 改为 `valueForKey:` 的异常安全方式并校验 window/尺寸；`UIColor colorWithCGColor:` 全部加 nil 保护。
4. 增加分阶段日志 `M7 dbg strip / dbg video done / dbg image done / dbg transform`，若再异常可直接定位到具体阶段；版本 `0.7.0 -> 0.7.1`。


---

## 4.32 v0.7.2 恢复操作按钮 + 原生 MPArtworkCatalog 动态封面 + 歌词可读性修复（相对 0.7.1）

v0.7.1 日志确认：`artworkView` 实际是 `MusicApplication.NowPlayingContentView`（489×489，内部含 `MusicArtworkComponentImageView`），满出血已生效但放大后的封面遮住了同层/后层播控，且 `MusicArtworkComponentImageView.artworkComponent` 无法通过 KVC 读取，原生 `ArtworkComponentVideoView` 从未创建。

v0.7.2 改动：
1. **恢复播控**：记录并设置封面 `art.layer.zPosition = -5`、封面顶层分支 `zPosition = -10`、模糊背景 `zPosition = -20`，让标题/进度/播放暂停/上下首/音量/歌词队列按钮始终位于封面与背景之上；teardown 完整恢复原 zPosition。
2. **改用 Apple 原生 `MPArtworkCatalog requestVideoWithCompletionHandler:` 获取动态封面**：从歌词 VC 的 `song` 取 `artworkCatalog`，异步请求原生视频 representation（`MPArtworkRepresentation.video` → `AVAsset`），再用 `AVQueuePlayer + AVPlayerLooper + AVPlayerLayer` 铺满封面容器循环播放（静音、`resizeAspectFill`），套用系统自己的动态封面数据源与缓存逻辑，不依赖 Swift 私有组件字段；无动态视频时自动保持静态图。切歌/退出页面停止旧播放器并重建。
3. **歌词可读性**：歌词面板遮罩改为 0.16→0.50 黑色渐变；背景高斯模糊半径 22→44；封面右侧羽化延长为 0.44→0.985 五段渐变，减少蓝/橙突变硬缝。
4. 版本 `0.7.1 -> 0.7.2`；新增日志 `M7 catalog: requesting video ...`、`M7 catalog: video response rep=... asset=...`、`M7 catalog video playing ...`。


---

## 4.33 v0.7.3 修复封面+播控整块消失（相对 0.7.2）

v0.7.2 把封面顶层分支 `zPosition=-10` 后，该分支连同其中的标题/播控一起被压到原生背景层后面，导致只剩模糊背景；同时歌词 VC 并非 controls VC 的子控制器，导致 `lyrics song unavailable`，动态封面请求根本没有发起。

v0.7.3 改动：
1. **不再降低封面/顶层分支/背景的 zPosition**，封面保持原层级正常显示；改为收集 controls VC 中所有 `UIControl / UILabel / Slider / Button / TimeControl / Transport / Volume 等` 播控元素，计算它们与封面视图的最近公共父视图，只把这些播控所在的分支 `zPosition` 提升到 20（高于封面），并记录/退出时还原。这样只抬播控、不压封面整块，也不会把整块内容藏到背景后面。
2. **全局查找歌词 VC**：从所有 window 的 `rootViewController` 递归查找 `MusicNowPlayingLyricsViewController`（不再只查 controls 的子 VC），通过 KVC / ObjC ivar 取 `song`，从而能拿到 `MPArtworkCatalog` 发起原生视频请求。
3. 新增 `M7 dbg zorder artZ=... raised=... rootSubs=... hidden=... alpha=...` 与 `M7 catalog: song=... artworkCatalog=...` 日志。
4. 版本 `0.7.2 -> 0.7.3`。

### 4.34 v0.7.4（M7 播放/暂停封面尺寸统一、动态封面取歌修复）
- 封面布局改用当前原生 `bounds/position` 实时计算，不再依赖缓存的 489 基准；暂停时原生改写 transform/frame 也能立即恢复同一全出血状态与羽化遮罩。
- 新增 0.12s 轻量重应用定时器（teardown 时销毁），播放/暂停切换不再出现方形带框小封面。
- 封面缩小至屏幕高度 88%（宽度上限 64%），左侧贴边垂直居中，羽化起点 0.66，贴近参考图三比例。
- `MusicNowPlayingLyricsViewController` 在歌词布局时缓存为全局弱引用，补上 `UIApplication.windows` 回退，并增加 lyricsVC/song 类别日志；修复 `M7 catalog: lyrics song unavailable`，使 `MPArtworkCatalog` 视频请求真正发出。

### 4.35 v0.7.5（M7 固定封面覆盖层 + 原生 Catalog 兜底）
- 封面改为独立固定覆盖层：直接挂载在原生封面父视图内、仅覆盖原生封面之上，由自身 frame 决定位置与大小，不再随原生暂停/播放布局变化；暂停与播放尺寸、位置、羽化完全一致。
- 封面改为左上角 (0,0) 起铺，尺寸 = min(屏高×0.88, 屏宽×0.64)，右侧羽化提前并收窄至 0.42→0.82，对齐参考图三。
- 动态封面取歌路径扩展：歌词 VC 的 `response`、`MPCPlayerResponse.tracklist.playingItem`、`MPCPlayerResponseItem.metadataObject.song`、controls 的 accessibility response 全部纳入递归提取。
- 新增 `MPArtworkCatalog requestImageWithCompletionHandler:/requestImageWithCompletion:` 捕获钩子：即使取歌失败，也直接拿原生正在使用的 MPArtworkCatalog 发起 `requestVideoWithCompletionHandler:`，不再依赖 lyrics song。
- 视频层改用 `AVPlayer + AVPlayerLayer + 结束通知循环`，加入 5s 重试窗口；等待期间封面保持原图不闪空。

### 4.36 v0.7.6（消除双封面与底部硬边 + 动态封面多源链路）
针对 v0.7.5 实测的三个问题修复：
1. **双封面/鬼影**：原生 `NowPlayingContentView` 内部图片视图的 `clipsToBounds` 被清空后溢出到覆盖层外，形成第二张未羽化图。现在布局时直接隐藏原生 `artworkView`（保存并在退出播放页时还原），只保留唯一的全屏容器 + 左上角方形羽化封面层。
2. **底部音量条硬边**：覆盖层由 `811×811` 方形改为全屏容器，尺寸/位置只作用于内部 `square` 子层；底部黑色渐变 `shade` 覆盖整个屏幕高度（0→0.45 透明，0.62 为 0.22，0.80 为 0.55，1.0 为 0.86），不再在 y=811 被截断成横向接缝，音量条和底栏过渡平滑。
3. **动态封面**：
   - 候选封面来源扩展为：原生 `Artwork.Component` 的 `_internalImageCatalog/_internalVideoCatalog`（仅通过运行时 ivar 类型安全读取，不再写 Swift 字段）、所有候选 `MPModelSong.artworkCatalog`（含 videoArtworkInfo 的优先）、`MPMusicPlayerController` 当前歌曲 catalog、原生实际请求过的 catalog 缓存。
   - 每个候选请求前设置 `representationKinds = 3`、`fittingSize = 1400×1400`、`destinationScale = 2.0`；逐个串联尝试 `requestVideoWithCompletionHandler:`，成功回调拿到 `AVAsset` 后用 `AVPlayer + AVPlayerLayer` 全屏裁切循环静音播放，覆盖在静帧上方。
   - 失败后设 20 秒冷却、请求中 12 秒超时保护，彻底消除每 0.12s 无限重试刷日志；新增 `M7 comp:`、`M7 catalog: start chain`、`M7 catalog: try[i/n] ... token=... vid=...` 日志便于核对视频源。
4. 版本 `0.7.5 -> 0.7.6`。

### 4.37 v0.7.7（修复进入播放页卡死）
- 根因：v0.7.6 的候选歌曲收集器对 `MPCPlayerResponse` 做深度 6、每层 40 分支的全图遍历并扫描 ivar，在 Swift/ObjC 混合响应对象上展开成超大量同步消息，阻塞主线程，导致点击进入播放页后界面卡死但进程未退出。
- 修复：删除通用图遍历，改为只沿 `lyricsVC.response`、`lyricsVC.song`、controls accessibility response 三条已知路径，用已稳定的 `AM27M7ExtractSong` 做有界提取，最后回退 `AM27M7CurrentSong`；不再扫描响应对象的 ivar。
- 版本 `0.7.6 -> 0.7.7`；其余双封面隐藏、全屏底部渐变、视频 catalog 串联逻辑保持不变。

### 4.38 v0.7.8（彻底移除主线程视频阻塞 + 不再隐藏整个原生封面视图）
v0.7.7 日志仍停在 `M7 dbg image done`，说明卡死点仍在紧接其后的视频 catalog 准备阶段或 `art.hidden = YES`。
- **视频链路整体后台化**：主线程只做已稳定的 `lyrics.response → AM27M7ExtractSong` 与 `song.artworkCatalog` 取用；catalog 尝试、`videoArtworkInfo` 读取、`setRepresentationKinds/FittingSize`、`requestVideoWithCompletionHandler:` 全部放入后台队列，成功后再回主线程挂载 `AVPlayerLayer`。
- 删除会触碰系统媒体服务的 `MPMusicPlayerController.nowPlayingItem` 探测与原生 Swift `Artwork.Component` ivar 探查，只保留歌曲 catalog 与原生已捕获 catalog。
- **不再隐藏原生 `artworkView`**（避免触发 Music 内部隐藏状态回调），改为只隐藏内部 `MusicArtworkComponentImageView` 的 CALayer（`layer.hidden/opacity`）且不再清它的 `masksToBounds`，从根源阻止内图溢出形成第二张封面，退出时恢复。
- 版本 `0.7.7 -> 0.7.8`。

### 4.39 v0.7.9（动态封面读取原生内部视频 catalog + 底部渐变收口）
- **动态封面**：补回 `Artwork.Component`（NowPlayingContentView.artworkComponent @424）的读取，并直接取 `_internalVideoCatalog @72` / `_internalImageCatalog @64` 作为最高优先级候选；字段只在类名核验为 `MPArtworkCatalog` 后加入后台 catalog 链，视频请求仍完全在后台进行。日志新增 `M7 comp: _internalVideoCatalog -> ...` 与 `allow/prefersImage`，用于确认系统设置是否允许原生动态封面。
- **底部割裂**：方形封面层高度为屏高 88%，原来底部渐变在 y=88% 处只有约 0.65 不透明度，导致图片在方框底边被硬截断。现在底部渐变从屏高 44% 开始渐暗，82% 达到 0.90，87% 即完全黑，方形封面底边（88%）前已无缝融入底部黑色区域，音量条/底栏不再出现横向硬边。
- 版本 `0.7.8 -> 0.7.9`。

### 4.40 v0.8.0（隐藏歌词时封面居中 + 待播清单底部渐变融合）
- **封面居中**：通过可见面板检测区分三种横屏布局：歌词面板可见时保持左上角全出血；待播清单打开时封面适配左侧栏宽度并与左侧播控中心对齐；歌词隐藏且无右侧面板时，封面按屏宽居中到播放控件中心（横向居中，左右两侧羽化，避免硬边）。新增 `mode=centered/left` 日志。
- **待播清单底部色块**：原生队列面板底部渐变叠在我们的全黑底部渐变上时会露出矩形浅色块；现在在队列面板底部添加同色系黑色渐变层（84% 开始渐暗、97% 几乎全黑），与底部黑色控制区无缝衔接。
- **动态封面**：arm64e 指针读取先剥离高 16 位 PAC 签名，并补充从 `MusicArtworkComponentImageView.artworkComponent @488` 读取 `Artwork.Component` 的兜底；仍只读取并校验 `MPArtworkCatalog` 类型，不写 Swift 字段。
- 版本 `0.7.9 -> 0.8.0`。

### 4.41 v0.8.1（队列底部渐变更高级叠加 + 隐藏歌词时封面横向铺满全屏）
- **待播清单底部色块**：v0.8.0 在原队列视图内部加的渐变被原生底部层遮挡，色块仍在。现在把队列底部渐变提升到 **window 层级**（`AM27M7QueueBottomOverlay`，盖在队列面板之上、不拦截触摸），按队列面板实际 frame 定位，底部 20% 从透明渐变到全黑，与下方黑色控制区平滑融合，打开/关闭队列时自动增删。
- **隐藏歌词时横向铺满**：不再用居中方形封面留出左右模糊空带。新增本地图像横向延展（`AM27M7ExtendedFullscreenImage`）：把方形专辑图按屏幕高度居中铺开，左右两侧用专辑图边缘镜像延展填充至整个 16:9 屏宽，再叠加轻微左右暗角，无硬边、无平色块，也不需要联网或设备端生成模型；按专辑图缓存，仅在切歌时生成一次。
- 仅在“歌词隐藏且待播清单未打开”时启用全屏横向延展；歌词显示或队列打开时仍使用方形封面布局。
- 版本 `0.8.0 -> 0.8.1`。

### 4.42 v0.8.2
- 待播清单底部残条：在队列面板底部左右边缘自动隐藏非 cell 的竖向/渐变残留控件（滚动指示器/边缘渐隐层），退出时恢复。
- 隐藏歌词全屏：移除左右镜像拼接与接缝，改为原封面直接 `UIViewContentModeScaleAspectFill` 全屏满铺，无拼接缝/无空带。
- 专辑封面高清：通过歌曲/专辑 storeID 调用 Apple Music iTunes lookup 获取原始 artwork URL，将尺寸模板替换为 `3000x3000bb` 下载最高清原图；无 storeID 时回退到 `MPArtworkCatalog` 以 3000×3000 请求，显示后异步替换。

### 4.43 v0.8.3
- 修复切歌封面不更新：每帧用当前歌曲的 storeID/歌名歌手重新计算歌曲键，切歌立即清除上一首缓存的高清图并先显示本首原生封面，再异步替换本首高清封面。
- 待播清单底部：遮罩渐变提前到约 68% 开始并在 83% 完全黑，且延伸至窗口底部，彻底遮住底部残留条/下一行残余；面板内残留控件继续隐藏。
- 底部遮罩大幅减淡（最高 0.50），全屏封面底部不再出现无封面黑色区，队列模式标题区域也不再出现黑块。

### 4.44 v0.9.0（M8：设置面板 + 性能 + 回归/文档定稿）
- 新增 PreferenceBundle `AM27MusicPrefs.bundle`（源码在 `Prefs/`）：系统「设置 → AM27 Music」内提供主开关、安全模式、M1–M5/M7 全部开关、外观样式选择、恢复默认设置；图标为自绘 PNG，不打包 Apple 资源。
- 面板直接读写 tweak 使用的 plist，兼容 rootless `/var/jb` 与 `/var/mobile` 路径；每次切换通过 Darwin 通知 `com.am27.music.prefsChanged` 让音乐 App 即时 reload + 刷新，不需要重启。
- `AM27Settings reload` 选择最近修改的合法 plist，解决手动 Filza 编辑与面板保存路径不一致的问题。
- 性能：日志时间戳改用 `gettimeofday + localtime_r + snprintf`，去掉每条日志的 `NSDateFormatter` 分配；设置热重载合并到主队列异步应用。
- 主 Makefile 会自动构建并 stage `Prefs/AM27MusicPrefs.bundle`，产物 `packages/com.am27.music_0.9.0_iphoneos-arm64.deb`。
- 回归说明：本环境无法连接真机，以下清单供安装后逐项验收（重点：设置面板开启/关闭每个开关后回到音乐 App 观察是否即时恢复；冷启动、后台恢复、缩放窗口、切歌、横屏/竖屏、队列、歌词页、卸载/重装）。
- 未实现项与取舍保持：AutoMix 原版效果不做半成品；Selfie Sing、服务端功能不伪造；M3.1 跨重启直达仍为可选增强。

### 4.45 v0.9.1（滚动性能 / 稳定性 / 顶栏底栏同色热修）
- 删除 `UIScrollView setContentOffset:` 两个全局 hook 与 0.25s 页面巡检定时器；整页深扫只在新页面/尺寸变化/强制刷新时执行，滚动时只对可见 cell 做轻量清底，解决滑动掉帧。
- 修复偶发闪退路径：后台模糊改用纯 CoreGraphics/CoreImage；所有颜色 alpha 读取改走安全判空；去掉每帧视图层级改动和调试 darkprobe 扫描。
- 顶栏导航栏与底栏 PaletteContainer 改为跟随当前封面页渐变首/末色；隐藏 palette 原生渐变雾层，关闭开关或切换页面时恢复；缓存页面重新出现时会重新应用顶底栏颜色。
- 版本 `0.9.0 -> 0.9.1`；产物 `packages/com.am27.music_0.9.1_iphoneos-arm64.deb`。

### 4.48 v0.9.4（取色失配 / 材质白块 / 首帧跳色热修）
- 取色：改为平均亮度驱动的基色 + 主色相簇饱和度；黑白封面保持中性灰，暗色封面保持暗调；浅色模式顶部响应封面明暗，中下部渐淡保障黑字；移除无彩色强制饱和和高亮渐变。
- 漏色：清 `UIVisualEffectView` 材质并保存原 effect 恢复；清列表 `backgroundView` 内部材质；滚动停止/布局后全量补扫懒加载 About、歌手右列、专辑曲目容器；滚动触发覆盖任意 `UIScrollView`。
- 闪色：移除中性占位色，主线程同步算基色一次套用；封面扫描 0.06s 快速重试；模糊图仅更新叠加层不改色；增加同会话页面色缓存。
- 版本 `0.9.3 -> 0.9.4`；产物 `packages/com.am27.music_0.9.4_iphoneos-arm64.deb`。

---

## 8. M8 全量回归清单（安装后验收）

> 构建环境为 Linux 交叉编译，无法在本机连接真机；以下为真机验收顺序。每次切换开关后先回到音乐 App，等 1–2 秒确认日志出现 `prefs changed notification received` / `settings reloaded live`。

### 8.1 设置面板与开关
- [ ] 系统「设置」出现「AM27 Music」，图标正常，进入后所有分组和开关可见。
- [ ] 关闭「启用插件」：回到音乐 App，蓝强调色、材质、取色背景、置顶栏、字标、横屏播放页全部恢复原生；再打开立即恢复。
- [ ] 开启「安全模式」：回到音乐 App 恢复原生；强杀重开后不安装任何 hook（日志 `disabled by settings` 或 `install aborted`）。
- [ ] 分别关闭 `AccentBlue` / `AppearanceEnabled` / `CoverBackground` / `PinnedEnabled` / `ArtistPageEnabled` / `LyricsLandscapeEnabled`：只影响对应模块，其他模块保持正常，重新打开能恢复。
- [ ] `AppearanceStyle` 在 `glass` / `tint` 间切换：材质即时变化，重启后仍保留。
- [ ] 设置面板只有「启用液态玻璃悬浮底栏」开关（`LiquidBarEnabled`），不再出现 `GlassOpacity` / `GlassBlur` 两个旧滑块；关闭后底栏恢复原生外观，打开后立即出现液态玻璃底栏。
- [ ] 液态玻璃底栏：竖屏/横屏均底部居中悬浮，宽约屏宽 92%（最大 640），高 64（带进度条 72），圆角 32 连续曲线；浅色/深色模式 tint、高光、描边、阴影随系统外观切换；切歌封面 0.25s 淡入；播放/暂停、上一首/下一首、进度拖动有效；上滑可触发展开；最小化高度 48、封面 36、次要控件淡出。
- [ ] 点「恢复默认设置」：所有开关回到默认（全开、glass、LiquidBarEnabled 开），并即时应用。
- [ ] 用 Filza 手动改 `/var/jb/var/mobile/Library/Preferences/com.am27.music.plist` 任一开关：强杀重开或切后台回前台后生效。

### 8.2 稳定性与主要页面
- [ ] 冷启动音乐：不白屏不闪退（10 秒内不触发 0x8BADF00D），日志出现 `AM27 Music 0.9.35 loaded`、`liquid glass floating bar created`、`liquid bar attached host=...`、`liquid bar apply done`、`all hooks ready`。
- [ ] v0.9.18 底栏挂载：启动后 1–3 秒内无需手动刷新即出现悬浮液态玻璃底栏；日志出现 `liquid glass floating bar created`、`liquid bar attached host=...`、`liquid bar apply done hostHidden=0`；整个 Music 内容区正常显示不空白；原生底栏控件被隐藏，播放/暂停/切歌/进度拖动可用。
- [ ] v0.9.18 小窗口稳定：Stage Manager 连续快速缩小/放大窗口到极小尺寸 10 秒，音乐不卡死、不闪退；旋转横竖屏、全屏/分屏切换后底栏仍居中不重叠、不出现负宽高；切歌/进出专辑与歌手页后底栏不消失。
- [ ] v0.9.1 性能：在歌单/专辑/艺人/现在听页面连续快速上下滑动 10 秒，帧率明显平稳；日志不再出现每帧 `cover containers cleared` / `list layout re-clear` 刷屏。
- [ ] v0.9.3/0.9.4 闪退：反复进入歌单/专辑/歌手页并快速上下滑动（>30 秒），不闪退、不卡死；日志无异常刷屏。
- [ ] v0.9.4 取色与漏色：暗色/灰阶封面背景不发粉不发棕；歌手页右列/About 与专辑曲目列表均透明无白块；进入页面直接出现最终背景色。
- [ ] v0.9.5 首次进入新页：无缓存时也先套渐变（缩略图/原生色）而不裸露白底；有缓存页面首帧直接最终色，日志 `source=cache` / `native-*` / `native-thumb` / `local-thumb` 之一。
- [ ] v0.9.5 滚动白块：在歌手页（About/右列）与专辑页快速上下滑、来回跳转 30 秒，任何位置都不出现白色卡片/白条；日志无 `AM27` 异常，不卡死。
- [ ] v0.9.5 歌手字标：点进歌手页，字标直接出现在最终位置，不在顶部/中间先出现再跳到 y=-32；窗口宽度变化时字标跟随但不抖动；无字标歌手保持原生文字。
- [ ] v0.9.5 原生取色：日志出现 `native catalog colour` / `native colour analyzer` 或 `source=local-dominant`；彩色封面不变灰、黑白封面不发粉/棕，Camila 蓝、Ariana 暗棕、petal 黑白灰保持正确。
- [ ] v0.9.5 稳定性：新增 5 个 hook 后 `specific=18/18`；连续滚动/进入 30 秒和快速开关设置无闪退；关闭 `CoverBackground` 立即恢复原生背景。
- [ ] v0.9.3 页头背景：专辑/歌单页封面栏与歌曲列表连续显示同一取色背景，无整块白底；歌手页横屏无白色竖条/白块。
- [ ] v0.9.3 歌手页：进入歌曲再返回歌手页，背景色保持不变；背景色与歌手头图主色协调；歌手字标正常。
- [ ] v0.9.3/0.9.4 缩放：无极拖动窗口 / 从横屏缩到竖屏再恢复，专辑/歌单/歌手页背景色持续存在，歌手封面与字标不消失，滑动/缩放无明显掉帧。
- [ ] v0.9.2 顶底栏：顶栏与底栏均为系统原生样式，不带页面背景色；蓝强调色按钮正常。
- [ ] v0.9.2 背景范围：仅专辑、歌单、歌手页出现封面取色背景；现在就听、浏览、搜索、资料库、最近添加均为原生背景。
- [ ] v0.9.2 专辑稳定性：在专辑页连续快速上下滑动 30 秒、进出专辑多次，无闪退、无卡死；歌单/歌手页同样复测。
- [ ] v0.9.1 稳定性：连续快速切换 5 个不同页面并进出播放页 10 次，无闪退、无黑块、无卡死。
- [ ] 后台恢复：切出再切回音乐 App，背景、封面、歌词、置顶栏无闪烁/黑块/重复层。
- [ ] M3/M3.1：置顶/取消置顶、置顶栏胶囊、缩放窗口后 pin 不漂移；重启后置顶仍保留但胶囊直达回退提示面板。
- [ ] M4：有字标艺人页显示特殊字标、无字标艺人保持原生文字，无重复标题/闪动；关闭开关恢复原生。
- [ ] M5–M7：横屏播放页（歌词显示/隐藏/队列打开）布局切换正常，封面不跳动、不双封面、无黑块；切歌时封面与高清图更新到当前歌曲；歌词页透明后文字可读。
- [ ] 横竖屏旋转、Stage Manager 缩放：布局跟随，不崩不变形。
- [ ] 切后台/锁屏/恢复播放/耳机或车机切换：播放状态与界面保持，不崩不卡死。
- [ ] 内存/日志：播放页停留 5 分钟与连续切歌 20 次，日志文件不超过 1MB 自动截断，无明显卡顿。

### 8.3 安装 / 卸载 / 回滚
- [ ] `dpkg -i com.am27.music_0.9.5_iphoneos-arm64.deb` 覆盖安装成功，Settings 面板出现，旧设置保留。
- [ ] `dpkg -r com.am27.music` 后 dylib、Prefs bundle、PreferenceLoader 入口全部消失，设置 plist 保留（conffile），置顶数据由 postrm 清理。
- [ ] `dpkg -P com.am27.music` 后设置 plist 也被清理，原 App 界面与数据无残留。
