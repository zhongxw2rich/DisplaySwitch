# DisplaySwitch

![macOS](https://img.shields.io/badge/macOS-13.0%2B-000000?logo=apple)
![Architecture](https://img.shields.io/badge/Arch-Apple%20Silicon%20%26%20Intel-blue)
![Swift](https://img.shields.io/badge/Swift-Native%20AppKit%20%2F%20SwiftUI-F05138?logo=swift)
![License](https://img.shields.io/badge/License-MIT-green)

**DisplaySwitch** 是一款免费、开源、纯原生且极度轻量的 macOS 屏幕独立开关与主屏自动守护工具。

如果你不需要 BetterDisplay 复杂的付费功能，只想实现 **「无需合盖/拔线独立关闭某块屏幕」** 以及 **「外接副屏断开连接时自动重新打开主屏」**，DisplaySwitch 就是为此打造的极简替代方案。

---

## 核心特性

- **独立软关闭 / 开启任意屏幕**：支持 MacBook 内置屏幕与外接显示器，无需物理拔线或合盖。
- **副屏断开自动唤醒主屏（默认开启）**：拔掉外接显示器或显示器断电失联时，自动重新点亮已关闭的主屏（默认识别内置屏幕，也可手动指定任意屏幕为主屏）。
- **副屏接入自动关闭主屏（可选）**：开启后，插上外接显示器即可自动关闭主屏，拔线自动恢复。
- **屏幕应用分配（全屏显示）**：从菜单栏打开左右分栏分配面板，左侧实时预览各屏幕画面，右侧按最近使用顺序（MRU）列出打开的应用及多窗口/多进程实例（如多个 Chrome 窗口），拖入目标屏幕并点击「应用」即可一键完成跨屏迁移并进入 macOS 原生全屏（自动处理同屏/跨屏全屏退出与重新全屏、最小化恢复）。
- **可视化控制面板 + 精简状态栏菜单**：常用操作（屏幕开关、应用分配、主屏切换、防黑屏急救）保留在顶部菜单栏，低频自动化设置收纳在控制面板窗口内；关闭窗口后后台静默守护。
- **多重防黑屏安全保护**：
  - **唯一亮屏拦截**：禁止关闭当前最后一块亮着的屏幕，杜绝误操作全黑屏。
  - **会话级配置 (`.forSession`)**：底层采用当前登录会话级配置，重启或注销系统即可自动恢复所有屏幕。
  - **零亮屏看门狗 & 退出自动恢复**：检测到无活动屏幕时自动唤醒主屏；退出软件时默认恢复所有被软关闭的屏幕。
- **免权限全局快捷键**：基于 Carbon `RegisterEventHotKey`，无需授予“辅助功能”或“录屏”权限。
- **内置命令行 (CLI) 模式**：方便配合终端、Apple 快捷指令 (Shortcuts) 或 Raycast 自动化调用。

---

## 安装与使用

### 方式一：下载预编译版本（Releases）

1. 前往本仓库右侧的 **Releases** 页面下载 `DisplaySwitch-macos-universal.zip`。
2. 解压后将 `DisplaySwitch.app` 拖入 `/Applications`（应用程序）文件夹。
3. 由于个人开源软件未使用苹果付费开发者证书公证，首次打开如提示“已损坏”或“无法验证开发者”，请在终端执行一次解除隔离属性命令即可正常打开：
   ```bash
   xattr -cr /Applications/DisplaySwitch.app
   open /Applications/DisplaySwitch.app
   ```

### 方式二：从源码一键编译（无需 Xcode，仅需 Command Line Tools）

```bash
git clone https://github.com/zhongxw2rich/DisplaySwitch.git
cd DisplaySwitch
chmod +x build.sh
./build.sh

# 启动应用
open DisplaySwitch.app

# （可选）移入应用程序目录以支持“开机自动启动”
cp -R DisplaySwitch.app /Applications/
open /Applications/DisplaySwitch.app
```

> 如需构建支持 Apple Silicon + Intel 的通用二进制发布包：
> ```bash
> ./build.sh --universal --package
> ```
>
> **本地开发免重复授权提示**：首次本地编译前可执行 `./scripts/setup_local_cert.sh` 在登录钥匙串创建自签名代码签名证书（`DisplaySwitch Local Dev`），之后 `./build.sh` 会自动使用固定证书签名，重新编译无需反复授予「辅助功能」和「录屏」权限。

---

## 全局快捷键

软件在后台/菜单栏运行时随时生效（无需辅助功能权限）：

| 快捷键 | 功能 |
| :--- | :--- |
| `⌃⌥⌘O` (`Control + Option + Command + O`) | 呼出屏幕控制面板窗口 |
| `⌃⌥⌘P` (`Control + Option + Command + P`) | 快速切换主屏开 / 关 |
| `⌃⌥⌘R` (`Control + Option + Command + R`) | **防黑屏急救**：一键恢复开启所有屏幕 |

---

## 命令行 (CLI) 用法

同一份二进制文件直接支持命令行参数：

```bash
# 查看所有已识别显示器（包括当前已软关闭的屏幕）
/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch --list

# 关闭 / 开启 / 切换主屏（也支持 builtin、显示器 ID 或名称关键字）
/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch --off primary
/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch --on primary
/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch --toggle builtin

# 紧急恢复开启所有屏幕
/Applications/DisplaySwitch.app/Contents/MacOS/DisplaySwitch --restore-all
```

---

## 注意事项

- **与 BetterDisplay 共存**：如之前使用过 BetterDisplay 断开了某块屏幕，建议先在 BetterDisplay 中恢复屏幕并退出 BetterDisplay，避免两个工具同时接管屏幕连接状态。
- **原理说明**：通过 `dlopen / dlsym` 动态调用 macOS `CoreGraphics / SkyLight` 框架中的 `CGSConfigureDisplayEnabled`、`CGSGetDisplayList` 等会话级显示配置接口实现，不修改任何系统文件、不常驻 root 守护进程、零网络请求。

## License

[MIT License](LICENSE)
