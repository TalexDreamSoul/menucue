<div align="center">

<img src="assets/readme/hero-banner.svg" alt="MenuCue 视觉总览" width="100%" />

# MenuCue

**原生 SwiftUI & AppKit 打造的 macOS 菜单栏指挥中心 —— 集世界时钟、农历节假日悬浮日历、功率流图、安全 SMC 充电守护、AI Agent 护航推送与零待机灵动胶囊于一体，后台静置仅 ~0.2% CPU。**

[English](README.md) · [下载发布版](https://github.com/TalexDreamSoul/menucue/releases) · [最新更新日志](https://github.com/TalexDreamSoul/menucue/releases/latest)

[![macOS](https://img.shields.io/badge/macOS-13%20%E2%80%93%2027-0ea5e9?style=flat-square&logo=apple&logoColor=white)](https://github.com/TalexDreamSoul/menucue/releases)
[![Swift](https://img.shields.io/badge/Swift-%E7%BA%AF%E5%8E%9F%E7%94%9F-f05138?style=flat-square&logo=swift&logoColor=white)](#架构与极致低功耗设计)
[![待机 CPU](https://img.shields.io/badge/%E5%BE%85%E6%9C%BA%20CPU-~0.2%25-10b981?style=flat-square)](#架构与极致低功耗设计)
[![苹果公证](https://img.shields.io/badge/Apple-%E5%AE%98%E6%96%B9%E5%85%AC%E8%AF%81%20%2B%20Sparkle%20OTA-6366f1?style=flat-square)](#安装方式)

</div>

---

## 为什么做 MenuCue？

很多 macOS 重度用户为了补齐系统短板，不得不同时挂 5–6 个菜单栏软件（日历 + 硬件监控 + 电池限充 + 刘海文件架 + 防休眠 + 键盘清洁），后台动辄吃掉 6–10% CPU 和 400+ MB 内存。

**MenuCue 用极致的纯原生 Swift 将这些高频能力融为一体**，遵循 Apple 双核心极简信息架构（**日历** + **状态**）与严格的零隐藏重绘工程准则。

<img src="assets/readme/architecture-benchmark.svg" alt="MenuCue 性能基准对比" width="100%" />

---

## 核心特性一览

| 模块 | 能力说明 |
| :--- | :--- |
| **Apple 风格双状态栏入口** | 点击 **时间胶囊** 直接打开 **日历**；点击独立的 **状态波形图标** 直接打开 **系统监控、功率流图与 AI 护航**；还可在设置中开启第 3 个 **文件暂存架** 图标。 |
| **世界时钟与增强日历** | 滚轮切换多时区、农历/二十四节气/法定调休假日、**可视化月度工作日进度条**；鼠标悬停在有节日或日程的日期上，**左侧自动弹出液态玻璃悬浮详情窗**。 |
| **重设计的暗黑玻璃功率流图** | 实时桑基能量流图（适配器 → 系统 / 电池 / 辅助放电），不同路径语义分色，直充旁路休息状态可视化，实时显示 USB-C PD 电压、SMC 电池温度 (`TB0T`)、适配器负载条与电池健康/循环。 |
| **安全 SMC 充电上限与高温保护** | 特权 `MenuCueHelper` v4 自动适配 `CHTE`（macOS 15.5–26）、`CH0B/CH0C`（M1–M3）与 `BCLM`（Intel），支持航行滞回区间、高温暂停充电、一键临时充至 100%、卸载自动回滚；在 macOS 27+ 固件锁定机型上诚实提示并支持一键直达系统电池设置。 |
| **AI Agent 护航与远程完工推送** | 零子进程 (`proc_listallpids`) 监听 **Claude Code、Codex、OpenCode、Aider、Gemini CLI、Swift、Xcode、Cargo**，支持 `~/.menucue/agent-status.json` Hook。运行期间自动防休眠，完工或等待输入时秒推 **系统通知 / Bark / 飞书 / Telegram / Webhook**。 |
| **克制的灵动胶囊与文件暂存架** | 平时完全 `orderOut(nil)` 隐藏（0% 待机 CPU）；仅在关键事件或拖文件到顶部刘海区域时轻盈展开，支持暂存文件、拖出到任意 App 或一键 **AirDrop**，同时兼容刘海屏与外接显示器。 |
| **64 位网络测速与 AWDL 冲突检测** | 无溢出 64 位 `if_data64` 实时速率、网关延迟与丢包监测，自动识别 Wi-Fi 与隔空投送 (`awdl0`) 信道冲突。 |
| **极简清洁模式与触控板手势** | 纯黑 / 磨砂 / 纯白三色无边框画布，擦拭自动暂停倒计时，最小化后点击底部药丸丝滑展开恢复，长按防误触退出；内置可定制多指触控板边缘与手势引擎。 |

---

## 安装方式

### 方式一：Homebrew Cask（推荐）

```bash
brew install --cask TalexDreamSoul/tap/menucue
```

### 方式二：直接下载安装包

前往 [GitHub Releases](https://github.com/TalexDreamSoul/menucue/releases/latest) 下载经过 Apple 官方公证的 `.zip` 包，解压后拖入 `/Applications` 即可。后续版本支持 **Sparkle 自动增量更新**。

---

## AI Agent Hook 联动示例（Claude Code / Codex）

MenuCue 默认已自动识别本地运行的 `claude`、`codex`、`swift-build`、`xcodebuild`、`cargo` 等进程。如需在 **等待审批输入** 时立即触发灵动胶囊与手机端 Bark / 飞书推送，可在 `~/.claude/settings.json` 中加入：

```json
{
  "hooks": {
    "Notification": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "mkdir -p ~/.menucue && printf '{\"agent\":\"claude\",\"state\":\"waiting_input\",\"task\":\"等待你的确认\",\"updatedAt\":\"%s\"}\\n' \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\" > ~/.menucue/agent-status.json"
          }
        ]
      }
    ]
  }
}
```

---

## 架构与极致低功耗设计

- **菜单栏位图预合成**：固定数值宽度 `statusItem.length` 配合离屏位图缓存，彻底消除 1Hz 刷新导致的 AppKit AutoLayout 重算。
- **可见性门控 (`VisibilityGate`)**：弹窗或仪表盘关闭时自动挂起所有 SwiftUI `TimelineView`、图表与动画，后台零无效重绘。
- **零 Fork 进程内采集**：电池遥测 (`AppleSmartBattery`)、热传感器 (`AppleSMC` / `IOHID`)、64 位网卡流量 (`if_data64`)、AI 进程监测 (`proc_listallpids`) 全部在进程内亚毫秒完成。
- **特权 Helper 安全闭环**：`MenuCueHelper` 每次 XPC 建连均严格校验调用方代码签名、Bundle ID 与 Team ID，卸载时自动恢复 `disablesleep` 与 SMC 充电状态，绝不留脏配置。

---

## 从源码构建

需要 macOS 13+ 及 Swift 5.9+。

```bash
git clone https://github.com/TalexDreamSoul/menucue.git
cd menucue

# 运行全量单测与多语言完整性校验
swift test
swift scripts/verify-localizations.swift

# 构建 Release 应用包 (.build/app/MenuCue.app)
BUILD_CONFIG=release ./scripts/build-app.sh
```

---

## 开源协议

MIT License · Made with craft by [@TalexDreamSoul](https://github.com/TalexDreamSoul).
