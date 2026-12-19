<div align="right">

**English** | [简体中文](README.zh-CN.md)

</div>

<div align="center">

<img src="docs/screenshots/icon.png" width="140" alt="Voxline" />

# Voxline

**Subtitle transcription, translation, and proofreading workstation for macOS and iOS**

Native SwiftUI · WhisperKit · Apple Translation · Hard & Soft Subtitle Export · iCloud Sync

[![Platform](https://img.shields.io/badge/platform-macOS%2015%2B%20%7C%20iOS%2018%2B-blue?logo=apple)](#building)
[![Swift](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](Package.swift)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/screenshot-tasks.png" alt="Task Library & Queue" /></td>
    <td width="50%"><img src="docs/screenshots/screenshot-config.png" alt="Task Configuration" /></td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/screenshots/screenshot-proofreading.png" alt="Bilingual Proofreading & Player" /></td>
    <td width="50%"><img src="docs/screenshots/screenshot-burnin.png" alt="Subtitle Video Burn-in & Export" /></td>
  </tr>
</table>

</div>

## Overview

**Voxline** is a subtitle tool built natively with SwiftUI, focused on **Apple native texture and system-level capabilities**.

It supports a complete end-to-end on-device processing workflow: local media import, on-device WhisperKit Core ML speech recognition, Apple native offline translation, synchronized bilingual proofreading, and native subtitle/video packaging and export.

## Features

- 📂 **Batch Media Pipeline** — Multi-file local media queue (MP4, MOV, M4V, M4A, MP3, WAV); automatically inspects container formats, durations, file sizes, and audio tracks.
- 🎙️ **On-Device WhisperKit Transcription** — Native integration of WhisperKit with Core ML hardware acceleration, supporting Tiny, Base, Small, Large v3, and Turbo models.
- **Apple Speech** — On supported Macs and iOS devices running macOS 26 or iOS 26 or later, select a source language and download its on-device speech model in task settings. WhisperKit remains the default.
- ☁️ **Cloud Audio Transcription** — Cloud transcription fallback supporting OpenAI Audio Transcriptions, Google Gemini, and Alibaba Cloud DashScope / Qwen audio protocols.
- 📄 **Existing Subtitle Import** — Import SRT and VTT source subtitles and translations; MP4, MOV and M4V text subtitle tracks are imported automatically. Preview time-based translation matching and assign unmatched entries later.
- 🌐 **Dual Translation Engines** —
  - **Apple Translation**: Native offline translation powered by installed language models, zero configuration, and no API key required;
  - **OpenAI-Compatible LLM Translation**: Batch LLM translation with customizable batch sizes, model IDs, and system prompts.
- 🎧 **Bilingual Proofreading Player** — AVPlayer-backed player with Source, Translation, and Bilingual views, overlapping subtitles, millisecond-accurate subtitle timeline alignment, and waveform visualization for audio files.
- ✂️ **Timeline & Structure Editing** — Complete subtitle timeline operations: insert cues, fine-tune timing, natural sentence split, merge adjacent subtitles, and global timecode offsets.
- 🎞️ **Subtitle Export & Video Packaging** —
  - **SRT Export**: Export source, translated, or bilingual SRT subtitle files;
  - **Soft Subtitle Embedding**: Lossless MP4 muxing with selectable subtitle tracks;
  - **Hard Subtitle Burn-in**: Native GPU rendering via Core Image and AVAssetExportSession with customizable typography, sizing, and padding.
- 🛡️ **Atomic Checkpoints & Recovery** — Transcription segments and translation batches persist atomically, ensuring crashes, app quits, or cancellations never destroy finished work.
- 📲 **Multi-Device Continuity & Storage** — Export and import portable `.voxline` documents between macOS and iOS; sync tasks and subtitle progress via user-selected iCloud Drive folders.
- 🔄 **App Updates** — Sparkle checks and installs signature-verified Mac updates, waiting for active processing to stop before restarting. iOS provides version checks and IPA downloads for manual installation.
- 🎨 **Apple Native Texture & Interaction** — Fluid Liquid Glass materials, dark mode, VoiceOver accessibility labels, and HIG-compliant keyboard navigation.

## Installation

System requirements: macOS 15+ (Apple Silicon and Intel), iOS / iPadOS 18+.

### macOS

Homebrew

```bash
brew tap yamakze/voxline https://github.com/yamakze/Voxline.git
brew install --cask yamakze/voxline/voxline
```

Upgrade

```bash
brew update
brew upgrade --cask yamakze/voxline/voxline
```

Manual Download

Download from [Releases](https://github.com/yamakze/Voxline/releases/latest) and drag `Voxline.app` into **Applications**.

> [!NOTE] first launch with a warning such as *"Voxline cannot be opened because Apple cannot check it for malicious software"* or mark it as damaged.
> You can launch the app using any of the following methods:
> 1. **Control-Click**: In Finder, open `/Applications`, hold `Control` and click `Voxline.app`, select **Open**, and confirm in the alert dialog.
> 2. **System Settings**: Go to **System Settings** → **Privacy & Security**, scroll down to the **Security** section, and click **Open Anyway** next to the blocked Voxline notice.
> 3. **Terminal**: Remove the quarantine attribute by running: ` xattr -cr /Applications/Voxline.app`

### iOS / iPadOS

Subscribe to the official AltStore / SideStore source for automatic update alerts and in-place upgrades:

```text
https://raw.githubusercontent.com/yamakze/Voxline/master/altstore-source.json
```

- [Add to SideStore](sidestore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Fyamakze%2FVoxline%2Fmaster%2Faltstore-source.json)
- [Add to AltStore](altstore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Fyamakze%2FVoxline%2Fmaster%2Faltstore-source.json)

Each release also includes an unsigned `ipa` for manual sideloading with [Sideloadly](https://sideloadly.io) or Xcode. Keep the same Apple ID when upgrading to preserve local tasks and models.

## Building

Requires macOS 15+ and Xcode 26.2+ (Swift 6.2).

```bash
# macOS
make build            # Build the Mac app bundle (dist/macos/Voxline.app)
make run              # Rebuild and launch the Mac app
make test             # Run core test suites

# iOS
make ios              # Build for iOS Simulator
make ios-run          # Launch inside iOS Simulator
make ipa              # Build unsigned Release IPA (dist/ios/Voxline-unsigned.ipa)
make clean            # Remove build caches and indexes, keeping dependencies and dist/
```

## Architecture

[Package.swift](Package.swift) defines the module graph.

## Documentation

| Document | Purpose |
| --- | --- |
| [Data Handling & Privacy](docs/privacy.md) | Local processing, cloud endpoints, credential management, and sync boundaries |

## License

Voxline is open source under the [MIT License](LICENSE). Third-party dependencies and model weights retain their respective licenses (see [Licenses/README.md](Licenses/README.md)).
