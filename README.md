# AM27 Music

面向 低系统iPad 、Dopamine rootless 的 Apple Music 改造插件，使用 Theos + Objective-C 编写。

![Platform](https://img.shields.io/badge/platform-iPadOS%2016.4.1%20%7C%20Dopamine%20rootless-blue)
![Language](https://img.shields.io/badge/language-Objective--C-lightgrey)
![License](https://img.shields.io/badge/license-MIT-green)

> 本项目不修改系统 App 文件，通过 MobileSubstrate 在运行时以逐页 hook 的方式增强 Apple Music 界面；每个功能点独立开关，可在设置中关闭或通过 Safe Mode 回退原生界面。

## 功能特性

- **外观与材质**：全局蓝色强调色；原生毛玻璃 / 着色材质；原生毛玻璃迷你播放器底栏。
- **封面取色背景**：专辑、歌单、资料库、歌手页根据封面自动生成整页渐变与模糊背景，带颜色缓存，减少进入页面时的白屏/闪色。
- **顶栏遮罩自适应**：封面位于顶栏下方时保持透明；下滑至封面离开顶栏时恢复原生毛玻璃遮罩，含 resize hold、滚动即时恢复与几何滞回。
- **侧边栏与转场平滑**：侧边栏收起/打开时补齐分割视图底色、平滑重排尾段；页面切换/旋转/Stage Manager 缩放自适应。
- **置顶与列表增强**：专辑/歌单/歌手页置顶按钮与置顶栏，支持快速回到顶部。
- **歌手页增强**：原生 Apple 艺人名字 Logo 样式与位置适配。
- **横屏播放页**：横屏封面与歌词融合布局（iOS 27 风格）。
- **动态封面**：解析 Apple Music 公开页的 Motion Artwork HLS，静音循环播放；下拉播放界面不中断、不重播。
- **设置面板**：系统「设置 → AM27 Music」图形化开关，修改后回到音乐 App 即时生效。

完整版本记录与修复细节见 [CHANGELOG.md](CHANGELOG.md)。

## 兼容性

- 已验证环境：iPad Pro 2021（M1，arm64e）/ iPadOS 16.4.1 / Dopamine rootless / Apple Music
- 最低编译部署目标：iOS / iPadOS 16.0
- 支持架构：`arm64e` / `arm64`
- 越狱方式：rootless（安装路径为 `/var/jb`，如 Dopamine）
- 目标 App：`com.apple.Music`

> 说明：项目最低部署目标为 iPadOS 16.0，并在运行时对私有类和方法做存在性检查与异常回退；但目前在 iPadOS 16.4.1 以外的系统版本（包括其他 iPadOS 16.x、17.x及更高版本）尚未逐版本实机验证。由于 Apple Music 的私有界面实现会随系统版本变化，部分功能在不同版本上可能失效或需要适配，无法保证“iPadOS 16 以上所有版本完全兼容”。
## 安装

从 [packages](packages/) 下载当前版本 `.deb`（发行版也会通过 GitHub Releases 发布），然后选择任一方式安装：

**Filza**

1. 打开 `com.am27.music_<版本>_iphoneos-arm64.deb`
2. 选择安装 / Install
3. 强制退出「音乐」App 后重新打开

**命令行**

```sh
/var/jb/usr/bin/dpkg -i com.am27.music_0.9.35_iphoneos-arm64.deb
killall -9 Music
```

卸载：

```sh
/var/jb/usr/bin/dpkg -r com.am27.music
```

设置文件与置顶/封面颜色缓存会在卸载时清理，相关脚本位于 `layout/DEBIAN/` 与 `Prefs/`。

## 构建

需要准备：

- [Theos](https://github.com/theos/theos)（设置 `THEOS` 环境变量）
- iOS toolchain（`clang`、`ldid`、`dpkg-deb` 等）
- 如需正确链接 arm64e，可选配置经典 `ld64` 并放在 `$(HOME)/ld64-957/bin/ld`

```sh
export THEOS="$HOME/theos"
export PATH="$HOME/ldid:$THEOS/toolchain/linux/iphone/bin:$HOME/bin:$PATH"

make -C Prefs clean
make -C Prefs
make clean
make package FINALPACKAGE=1
```

产物位于 `packages/com.am27.music_<版本>_iphoneos-arm64.deb`。

> arm64e 链接时出现 `libclang_rt.ios.a ... built for iOS-arm64` 警告属于当前工具链的预期现象，不影响产物生成。

## 项目结构

```text
AM27Music/
├── Tweak.m                    # 主 tweak 实现（hook、主题、背景、顶栏、动态封面等）
├── AM27Common.h / .m          # 设置、日志、颜色工具
├── AM27LiquidGlassConfig.h    # 液态玻璃底栏配置（v0.9.20 起默认关闭）
├── AM27LiquidGlassBar.h / .m  # 实验性自绘底栏（保留备选，默认不启用）
├── AM27Music.plist            # MobileSubstrate 过滤配置（仅 com.apple.Music）
├── Makefile                   # Theos 主工程构建脚本
├── Prefs/                     # 设置面板 PreferenceBundle 源码与资源
├── layout/                    # rootless 安装布局、DEBIAN 控制脚本与默认配置
├── Examples/                  # Liquid Glass 播放器示例代码
├── packages/                  # 当前版本 .deb 安装包
├── CHANGELOG.md               # 详细开发与修复记录
└── README.md
```

## 配置与日志

- 设置面板：系统「设置 → AM27 Music」
- 配置文件：`/var/jb/var/mobile/Library/Preferences/com.am27.music.plist`
- 日志文件：Music 数据容器根目录下 `am27_music.log`（同时输出 `os_log`，subsystem `com.am27.music`）
- Safe Mode：将配置中的 `SafeMode` 设为 `true` 后重启 Music，可临时禁用全部 hook

## 参与贡献

欢迎提交 Issue / Pull Request。提交前请阅读 [CONTRIBUTING.md](CONTRIBUTING.md)；安全问题请按 [SECURITY.md](SECURITY.md) 私下反馈，不要直接公开漏洞利用细节。

## 免责声明

- 本项目为个人开源的第三方插件，与 Apple Inc. 无任何关联。Apple Music、iPadOS 及相关商标、界面和内容版权均归 Apple Inc. 所有。
- 本项目通过运行时 hook 调用系统及 Apple Music 的部分私有接口，主要面向学习、研究和个人设备自定义场景。使用本项目可能违反你所在地法律或 Apple 服务条款，是否安装及使用请自行判断并承担相应后果。
- 本项目按“现状”提供，不提供任何明示或暗示的担保，包括但不限于适销性、特定用途适用性和不侵权。作者不对安装、使用或无法使用本插件造成的设备故障、App 崩溃、数据丢失、账号限制或需要重装/恢复系统等后果承担责任。
- 安装前请自行备份设备与数据，并了解越狱环境、rootless 插件及系统更新可能带来的风险；出现异常时请先卸载插件，或将配置中的 `SafeMode` 设为 `true` 后重新打开音乐 App。


## 开源协议

本项目采用 [MIT License](LICENSE) 开源。
