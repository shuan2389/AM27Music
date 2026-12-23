# 参与贡献

感谢你愿意改进 AM27 Music。

## 提交 Issue

请尽量提供：

- 设备型号、iPadOS 版本、越狱方式（如 Dopamine rootless）
- Apple Music 版本号、AM27 Music 版本号
- 复现步骤（录屏最佳）
- 最新 `am27_music.log` 相关片段
- 是否开启 Safe Mode 后问题仍能复现

## 提交 Pull Request

1. 从 `main` 创建分支，保持改动聚焦，一个 PR 只解决一个问题。
2. 遵循现有代码风格：逐页 hook、局部改动、`@try/@catch` 防御式调用，不修改系统 App 文件。
3. 不要提交构建缓存、`*.bak*` 备份、个人日志或包含签名/凭据的文件。
4. 在 PR 描述中说明：问题现象、根因、修改点、验证方式以及回归风险。
5. 涉及顶栏遮罩、动态封面、底栏、侧边栏布局等逻辑时，请重点验证历史修复不回退，并附上测试记录。

## 开发约定

- 每个功能点应有独立开关，默认失败时回退原生界面。
- 避免新增全局背景 setter、递归 layout hook、原始内存扫描或同步 MediaPlayer XPC 调用。
- 版本变更时同步更新 `AM27Common.h`、`layout/DEBIAN/control`、`Prefs/Resources/Info.plist`、`README.md` 与 `CHANGELOG.md`。

提交 PR 即表示你同意以 MIT License 授权你的贡献。