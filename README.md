# pin-dock

一个轻量级单文件脚本，用于在 **macOS 多显示器**环境下将程序坞（Dock）固定在**主屏幕**，防止鼠标移到副屏底部时程序坞跟着跑过去。

## 核心特点

- **保留副屏菜单栏与独立空间**：无需关闭 macOS 的「显示器具有单独的空间」，副屏继续保留顶部菜单栏与独立全屏体验。
- **无需「辅助功能」权限**：无需在隐私设置中授权辅助功能或输入监控，即下即用。
- **零外部依赖**：脚本内嵌原生 Objective-C 守护程序，使用系统自带 `clang` 一次编译即可运行，支持 **Apple Silicon** 与 **Intel** Mac，常驻 CPU 占用约 `0.0%`，无菜单栏/程序坞图标打扰。
- **自动恢复与热插拔适配**：
  - 鼠标靠近副屏底边触发区（且下方无其他显示器）时，轻柔阻挡光标贴死底边，从源头阻止程序坞跨屏迁移。
  - 若启动前或睡眠唤醒后程序坞已停留在副屏，自动将其拉回主屏。
  - 自动监听显示器插拔与排列变化；若将程序坞移至左/右侧或切换为单屏模式，守护进程会自动静默。
- **一键开机自启与彻底卸载**：内置 `LaunchAgent` 安装/卸载命令，不残留系统垃圾。

## 环境要求

- macOS（支持 Apple Silicon 与 Intel 架构）
- 已安装 Xcode Command Line Tools（用于首次编译原生守护程序；如未安装可执行 `xcode-select --install`）

## 快速开始

```bash
git clone https://github.com/StartNight/pin-dock.git
cd pin-dock
chmod +x pin-dock.sh

# 方式一：仅在当前会话后台启动
./pin-dock.sh start

# 方式二：安装为开机自启服务（LaunchAgent）并立即启动（推荐）
./pin-dock.sh install
```

## 命令说明

| 命令 | 说明 |
| --- | --- |
| `./pin-dock.sh start` | 编译并在后台立即启动主屏程序坞守护进程 |
| `./pin-dock.sh stop` | 停止后台守护进程 |
| `./pin-dock.sh status` | 查看守护进程状态、开机自启状态、显示器布局及程序坞当前所在屏幕 |
| `./pin-dock.sh install` | 安装用户级开机自启服务（`~/Library/LaunchAgents/com.local.pin-dock.plist`）并立即运行 |
| `./pin-dock.sh uninstall` | 卸载开机自启服务、停止进程并清理编译生成的文件 |
| `./pin-dock.sh native-on` | 备选方案：通过关闭系统「显示器具有单独的空间」原生固定程序坞（需重新登录生效） |
| `./pin-dock.sh native-off` | 恢复开启系统「显示器具有单独的空间」（需重新登录生效） |

## 自定义参数

可通过环境变量调整副屏底边阻挡距离（单位像素，默认 `3`，允许范围 `1–20`）：

```bash
PIN_DOCK_MARGIN=4 ./pin-dock.sh install
```

## 生成文件位置

- 编译产物与 PID 文件：`~/Library/Application Support/PinDock/`
- 运行日志：`~/Library/Logs/pin-dock.log`
- 开机自启配置（执行 `install` 后生成）：`~/Library/LaunchAgents/com.local.pin-dock.plist`

## 工作原理

1. **自适应底边保护**：守护进程以极低频率监听当前鼠标坐标；仅当光标进入副屏底边附近（且下方未拼接其他显示器）时提高采样频率，并在光标距离副屏最底边不足 `PIN_DOCK_MARGIN` 像素时将其轻柔保持在底边上方，从而阻止 macOS 触发程序坞迁移。
2. **主屏状态兜底**：当程序坞处于底部且未开启自动隐藏时，结合 `NSScreen.visibleFrame` 检测程序坞实际所在屏幕；若因睡眠唤醒等极端情况跑偏至副屏，自动重启 Dock 将其恢复到主屏。

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
