<div align="center">

<img src="assets/readme/hero-banner.svg" alt="MenuCue Hero Banner" width="100%" />

# MenuCue

**The native SwiftUI & AppKit macOS command center — world clock, lunar & holiday calendar, live Power Flow, safe SMC charge guard, AI Agent guard, and zero-CPU Notch Cue in ~0.2% idle CPU.**

[简体中文](README.zh-CN.md) · [Releases](https://github.com/TalexDreamSoul/menucue/releases) · [Changelog](https://github.com/TalexDreamSoul/menucue/releases/latest)

[![macOS](https://img.shields.io/badge/macOS-13%20%E2%80%93%2027-0ea5e9?style=flat-square&logo=apple&logoColor=white)](https://github.com/TalexDreamSoul/menucue/releases)
[![Swift](https://img.shields.io/badge/Swift-Pure%20Native-f05138?style=flat-square&logo=swift&logoColor=white)](#architecture--efficiency)
[![Idle CPU](https://img.shields.io/badge/Idle%20CPU-~0.2%25-10b981?style=flat-square)](#architecture--efficiency)
[![Signed & Notarized](https://img.shields.io/badge/Apple-Notarized%20%2B%20Sparkle%20OTA-6366f1?style=flat-square)](#installation)

</div>

---

## Why MenuCue?

Most macOS power users end up running 5–6 separate menu bar apps (a calendar, a system monitor, a battery charge limiter, a notch shelf, a caffeinate toggle, and a keyboard cleaner) — burning 6–10% CPU and 400+ MB RAM in the background.

**MenuCue consolidates all of them into one obsessively crafted native Swift binary** designed around Apple's two-surface clarity (**Calendar** + **Status**) and strict zero-idle-redraw engineering.

<img src="assets/readme/architecture-benchmark.svg" alt="MenuCue Efficiency Benchmark" width="100%" />

---

## Key Capabilities

| Pillar | What It Does |
| :--- | :--- |
| **Dual Menu Bar Entry Points** | Click the **Clock Capsule** to open **Calendar** directly; click the dedicated **Status Waveform Icon** to open **System, Power Flow & AI Guard** right beneath it. Optional 3rd icon for **File Shelf**. |
| **World Clock & Smart Calendar** | Multi-timezone scroll carousel, Lunar calendar, 24 Solar Terms, statutory holidays & makeup workdays, **visual Month Workday Progress Bar**, and a **floating glass hover card** showing festivals & day schedules beside the popover. |
| **Redesigned Obsidian Power Flow** | Live proportional Sankey power-path diagram (Adapter → System / Battery / Assist) with distinct semantic paths, direct-AC resting bypass arc, real USB-C PD voltage, SMC battery thermistor temperature (`TB0T`), adapter headroom bar, and battery health/cycles. |
| **Safe SMC Charge Limit & Thermal Guard** | Privileged `MenuCueHelper` v4 supporting `CHTE` (macOS 15.5–26), `CH0B/CH0C` (M1–M3), and `BCLM` (Intel) with Sailing hysteresis band, high-temp pause, one-click Top-Up to 100%, automatic rollback on helper removal, and honest macOS 27+ native Charge Limit integration. |
| **AI Agent Guard & Remote Push** | Zero-fork in-process monitoring (`proc_listallpids`) for **Claude Code, Codex, OpenCode, Aider, Gemini CLI, Swift, Xcode & Cargo** + `~/.menucue/agent-status.json` hook support. Automatically holds `IOPMAssertion` keep-awake while running and notifies via **System, Bark, Feishu, Telegram, or Webhook** on finish or input wait. |
| **Restrained Notch Cue & File Shelf** | Zero-idle-CPU dynamic capsule (`orderOut(nil)` when idle). Gently blooms on important events or when dragging files to the top-center notch edge — stash files, drag out to any app, or send via **AirDrop**. Works on both notched MacBooks and external displays. |
| **64-bit Network & AWDL Diagnostics** | Overflow-safe `if_data64` throughput counters, gateway latency & packet-loss monitoring, and automatic Wi-Fi / AirDrop (`awdl0`) channel conflict detection. |
| **Minimalist Cleaning Mode & Trackpad Gestures** | Unobstructed OLED-black / Matte / White screen lock with deliberate hold-to-exit, 1-click minimize & reliable expand, plus customizable multi-touch trackpad edge & gesture rules. |

---

## Installation

### Option 1: Homebrew Cask (Recommended)

```bash
brew install --cask TalexDreamSoul/tap/menucue
```

### Option 2: Direct Download

Download the latest Apple-notarized `.zip` from [GitHub Releases](https://github.com/TalexDreamSoul/menucue/releases/latest), unzip, and drag **MenuCue.app** into `/Applications`. Future updates arrive automatically via **Sparkle OTA**.

---

## AI Agent Hook Integration (Claude Code / Codex)

MenuCue automatically detects local `claude`, `codex`, `opencode`, `aider`, `swift-build`, `xcodebuild`, and `cargo` processes out of the box.

For instant **"Waiting for Input"** or **quota** cues in Notch Cue & Bark/Feishu/Telegram, drop a one-liner into your agent hook (e.g. `~/.claude/settings.json`):

```json
{
  "hooks": {
    "Notification": [
      {
        "matcher": "",
        "hooks": [
          {
            "type": "command",
            "command": "mkdir -p ~/.menucue && printf '{\"agent\":\"claude\",\"state\":\"waiting_input\",\"task\":\"Needs your review\",\"updatedAt\":\"%s\"}\\n' \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\" > ~/.menucue/agent-status.json"
          }
        ]
      }
    ]
  }
}
```

---

## Architecture & Efficiency

- **Pre-composited Menu Bar Blit**: Rasterizes the menu bar date capsule + clock bitmap onto a fixed numeric `statusItem.length`, preventing AppKit AutoLayout thrashing on every 1 Hz tick.
- **Visibility-Gated UI**: `PausablePeriodicTimelineView` and `VisibilityGate` suspend all SwiftUI timers, charts, and animations whenever the popover or dashboard is closed.
- **Zero-Fork Telemetry**: Battery telemetry (`AppleSmartBattery`), thermal sensors (`AppleSMC` / `IOHID`), 64-bit network counters (`sysctl` / `if_data64`), and AI Agent process detection (`proc_listallpids`) all execute in-process in sub-millisecond time.
- **Security-Hardened Privileged Helper**: `MenuCueHelper` verifies the caller's code signature, bundle identifier, and Team ID via `SecCodeCheckValidity` on every XPC connection and automatically restores `disablesleep` and SMC charge state on removal.

---

## Build from Source

Requires macOS 13+ and Swift 5.9+ (Xcode 26+ recommended for full Liquid Glass SDK features).

```bash
git clone https://github.com/TalexDreamSoul/menucue.git
cd menucue

# Run full test suite & localization parity verification
swift test
swift scripts/verify-localizations.swift

# Build release app bundle (.build/app/MenuCue.app)
BUILD_CONFIG=release ./scripts/build-app.sh
```

---

## License

MIT License — crafted with obsession by [@TalexDreamSoul](https://github.com/TalexDreamSoul).
