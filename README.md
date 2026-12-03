# Sweep

原生 macOS 磁盘清理和应用卸载工具。先看清占用，再决定哪些文件要移入废纸篓。界面使用 SwiftUI，目录遍历、文件识别和进程识别由 C 与 Objective-C 组件辅助完成。[English](README.en.md)

[![下载源码 ZIP](https://img.shields.io/badge/%E4%B8%8B%E8%BD%BD-%E6%BA%90%E7%A0%81%20ZIP-0071E3?logo=github)](https://github.com/huangzhuonan000-jpg/Sweep/archive/refs/heads/main.zip) [![CI](https://github.com/huangzhuonan000-jpg/Sweep/actions/workflows/ci.yml/badge.svg)](https://github.com/huangzhuonan000-jpg/Sweep/actions/workflows/ci.yml) ![macOS 14+](https://img.shields.io/badge/macOS-14%2B-495466) ![Apple Silicon](https://img.shields.io/badge/Apple-Silicon-495466) [![MIT](https://img.shields.io/badge/License-MIT-247747)](LICENSE)

## 界面预览

界面为简体中文。以下画面使用 Sweep 的真实界面组件和虚构演示数据。

[![磁盘体检显示容量、推荐释放空间、待复核缓存和保护分组](docs/images/health-overview.png)](docs/images/health-overview.png)

**磁盘体检。** 绿色区显示推荐清理的项目，黄色区的浏览器网页缓存和旧安装包需要逐项确认。

| 应用卸载 | 大文件雷达 |
| --- | --- |
| [![应用列表显示运行中的进程数，关联文件明细包含锁定项和卸载按钮](docs/images/app-uninstall.png)](docs/images/app-uninstall.png) | [![大文件雷达显示分类占比、扫描范围、大小门槛和待选文件](docs/images/large-files.png)](docs/images/large-files.png) |
| 查看运行状态、已核实的关联文件和锁定项，再选择要移入废纸篓的内容。为便于阅读，图中将列表和详情并排展示。 | 按大小、范围和类型筛选，查看哪些文件最占空间。 |

## 安全清理流程

```mermaid
flowchart LR
    A["扫描与归属核验"] --> B["安全护栏过滤<br/>锁定系统核心、文稿和凭据"]
    B --> C["用户逐项确认清单"]
    C --> D["经 macOS 移入废纸篓<br/>清空前可放回原处"]
```

## 功能与安全边界

| 模块 | 可以做什么 | 安全边界 |
| --- | --- | --- |
| 一键体检 | 按类别查看缓存、旧日志和下载的旧安装包，预览路径和预计可释放空间。 | 浏览器网页缓存需手动勾选，登录资料和书签受保护。 |
| 应用卸载 | 从列表选择应用，或拖入本机受支持位置中的 `.app`，分别选择应用本体与能核实归属的资料。 | 请先保存工作，再确认退出或强制结束已核实归属的进程，含未出现在 Dock 的后台辅助进程。 |
| 孤儿残留 | 查看已卸载应用可能留下的资料。 | 逐条核对路径和归属，共享或无法核实的资料会保留。 |
| 大文件雷达 | 在下载目录或个人目录非保护区按大小和类型筛选。 | 移动前请确认仍需要哪些文件，并检查备份。 |
| 开机自启 | 查看个人和系统级第三方 LaunchAgent、LaunchDaemon，备份原配置后停用，之后可从 Sweep 恢复。 | 系统级变更需要管理员确认。其他登录项可在 macOS 系统设置中管理。 |
| 只读预览 | 用 `--read-only` 浏览扫描结果和确认清单。 | 禁止文件移动、结束进程、修改启动项及写入扫描记录。 |

## 系统要求与构建

运行需要 Apple Silicon Mac 和 macOS 14 或更新版本。源码构建需要带 Swift 6、macOS SDK 和 Python 3 的 Xcode 工具链。

从仓库根目录运行以下命令。构建完成后，用访达打开 `dist/Sweep.app`。

```sh
./scripts/build-app.sh
```

脚本优先使用本机可用的 Developer ID Application 或 Apple Development 签名身份，没有证书时使用临时签名（ad-hoc）。可以用 `SWEEP_SIGN_IDENTITY` 指定证书名称或指纹，或用以下命令强制使用临时签名。

```sh
SWEEP_SIGN_IDENTITY=- ./scripts/build-app.sh
```

需要管理员授权的功能要从打包后的 `Sweep.app` 运行。打包时会对辅助程序签名，并把它的 SHA-256 摘要写入主程序。授权时，macOS 提示输入管理员凭据，Sweep 校验辅助程序的签名和摘要。辅助程序支持临时签名。脚本生成的应用包用于本机运行，公开分发签名和 Apple 公证需要另行办理。

## 权限

- **完全磁盘访问权限。** 如需读取受保护的应用容器等位置，可在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」添加 Sweep，再重新打开。Sweep 会标出无法访问的项目。
- **自动化。** 已确认移入废纸篓的操作如需访达协助，macOS 可能请求允许 Sweep 控制访达。可在「系统设置 → 隐私与安全性 → 自动化」查看授权。
- **App 管理与管理员授权。** 受保护的第三方应用可能还需要「App 管理」权限。对系统级第三方自启项的变更，以及某些文件或进程的操作，需要额外的管理员确认。

## 安全与免责声明

清理和卸载前会列出待处理的文件。确认后，文件通过 macOS 移入废纸篓。只要文件仍在废纸篓中，可在访达中选中并使用「放回原处」。请先保存工作，再结束应用进程，并逐项确认系统级操作。Sweep 保护系统核心、桌面、文稿、常见浏览器登录资料、密钥、应用自身，以及外接盘和网络卷。

从仓库根目录运行以下命令，可以在独立窗口中只读浏览扫描结果和确认清单。只读模式禁止移动文件、结束进程、修改启动项及写入 Sweep 的扫描记录。

```sh
open -n dist/Sweep.app --args --read-only
```

扫描、清理记录和启动项备份留在本机。用户侧记录保存在 `~/Library/Application Support/app.sweep.mac/`，其中的清理记录与扫描快照可能包含本地文件路径。Sweep 按 MIT 许可原样提供。请务必核对清单和备份重要数据，尤其是应用资料和系统级配置。

## 许可证

MIT，© 2026 Sweep contributors。[许可证全文](LICENSE)
