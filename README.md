<div align="right">

**English** | [简体中文](README.zh-CN.md)

</div>

<div align="center">

<img src="docs/screenshots/icon.png" width="140" alt="Voxline" />

# Voxline

**Subtitle transcription, translation, and proofreading workstation for macOS and iOS**

Native SwiftUI · WhisperKit · Apple Translation · Hard & Soft Subtitle Export · iCloud Sync

[![Platform](https://img.shields.io/badge/platform-macOS%2026%2B%20%7C%20iOS%2018%2B-blue?logo=apple)](#building)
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

<details>
  <summary><b>more</b></summary>
  <br />
  <table>
    <tr>
      <td width="50%"><img src="docs/screenshots/screenshot-appearance.png" alt="Appearance & Theme Settings" /></td>
      <td width="50%"><img src="docs/screenshots/screenshot-models.png" alt="On-Device Model Management" /></td>
    </tr>
  </table>
  <table>
    <tr>
      <td width="33%"><img src="docs/screenshots/screenshot-ios-proofreading.png" alt="iOS Bilingual Proofreading" /></td>
      <td width="33%"><img src="docs/screenshots/screenshot-ios-resolvers.png" alt="iOS Media Resolvers" /></td>
      <td width="33%"><img src="docs/screenshots/screenshot-ios-storage.png" alt="iOS Storage Management" /></td>
    </tr>
  </table>
</details>

</div>

## Overview

**Voxline** is a subtitle tool built natively with SwiftUI, focused on **Apple native texture and system-level capabilities**.

It supports an end-to-end on-device workflow—local media and link import, WhisperKit Core ML, TinyASR, and Apple Speech recognition, Apple Translation, bilingual proofreading, and native subtitle/video export—with optional cloud ASR, API translation, and iCloud folder sync.

## Features

- 📂 **Batch Media & Link Import** — Multi-file local media queue (MP4, MOV, M4V, M4A, MP3, WAV), iOS Photos video import, and URL import for direct links, HLS, Podcast RSS / Apple Podcasts / Xiaoyuzhou, Bilibili (parts, quality selection, DASH muxing, and captions), self-hosted Cobalt / yt-dlp bridges, or custom JavaScript resolvers; automatically inspects formats, durations, file sizes, and audio tracks.
- 🎙️ **On-Device WhisperKit Transcription** — Native WhisperKit integration with Core ML hardware acceleration, supporting Tiny, Base, Small, Turbo, Large v3, Large v3 Full, and Distil Large v3 models, with pause-guided speech chunking and preserved language detection on resume.
- ⚡ **On-Device TinyASR Transcription** — Compact, fast offline transcription using pinned per-language packs (~30–40 MB each, Apache-2.0) downloaded and verified on demand on macOS and iOS.
- 🎧 **On-Device Apple Speech Transcription** — Built-in speech recognition with on-demand language packs (macOS 26+ and iOS 26+, on supported devices).
- ☁️ **Cloud Audio Transcription** — Cloud transcription supporting OpenAI Audio Transcriptions, Deepgram Nova, ElevenLabs Scribe, Google Gemini, and Alibaba Cloud DashScope native transcription protocols, with lossless FLAC uploads and speaker labels in proofreading when returned by the service.
- 📄 **Existing Subtitle Import** — Import SRT and VTT source subtitles and translations; MP4, MOV and M4V text subtitle tracks are imported automatically. Preview time-based translation matching and assign unmatched entries later.
- 🌐 **Dual Translation Engines & Quality Review** —
  - **Apple Translation**: Native offline translation powered by installed language models, zero configuration, and no API key required;
  - **OpenAI-Compatible API Translation**: Batch LLM translation with customizable batch sizes, model IDs, system prompts, per-language common glossaries, per-media context briefs and terminology editing, local quality issue filtering (reading speed, glossary terms, numbers, repeated lines, untranslated text, malformed tags), and selective retranslation or reflection polish.
- ▶️ **Bilingual Proofreading Player** — Native AVKit playback controls on macOS and iOS with Source, Translation, and Bilingual views, overlapping subtitles, millisecond-accurate timeline jump, cue looping, and Mac keyboard shortcuts. Resume at your last position, preview a range transcription, replace text in bulk, correct timing drift, and undo or redo edits.
- ✂️ **Timeline & Structure Editing** — Complete subtitle timeline operations: insert cues, fine-tune timing, natural sentence split, merge adjacent subtitles, and global timecode offsets.
- 🎞️ **Subtitle Export & Video Packaging** —
  - **Subtitle export** — Save original, translated or bilingual subtitles as SRT, WebVTT, plain text or timestamped Markdown. Export selected lines or multiple media items.
  - **Soft Subtitle Embedding**: Lossless MP4 muxing with selectable subtitle tracks;
  - **Hard Subtitle Burn-in**: Native GPU rendering via Core Image and AVAssetExportSession for SDR video with frame preview and configurable subtitle track, H.264/HEVC codec, output quality, and font size.
- ✨ **Video Enhancement** — Independent SDR enhancement for playback and export via Core Image (denoising, sharpening, color adjustment, and 2× scaling), 60 fps frame interpolation, and Apple Super Resolution (macOS 26+ and iOS 26+, on supported devices), with side-by-side frame preview, sample rendering, and optional soft or burned-in subtitles.
- 🛡️ **Atomic Checkpoints & Recovery** — Transcription segments, translation batches, and interrupted revisions persist atomically, ensuring crashes, app quits, or cancellations never destroy finished work.
- 📲 **Multi-Device Continuity & Storage** — Export and import portable `.voxline` documents between macOS and iOS, sync tasks and subtitle progress via user-selected iCloud Drive folders, and inspect or clean managed media, caches, models, and unused files in Storage settings.
- 🔄 **App Updates** — Sparkle checks and installs signature-verified Mac updates, waiting for active processing to stop before restarting. iOS provides version checks and IPA downloads for manual installation.
- 🎨 **Appearance & Apple Native Interaction** — Customize accent color, subtitle typography, bilingual translation colors, player subtitle backdrop, and macOS window tint or local wallpaper, alongside dark mode, VoiceOver accessibility labels, and HIG-compliant keyboard navigation.

## Installation

System requirements: macOS 26+ (Apple Silicon and Intel), iOS / iPadOS 18+.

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

> [!NOTE]
> On first launch, macOS may show a warning such as *"Voxline cannot be opened because Apple cannot check it for malicious software"* or report the app as damaged.
>
> You can launch the app using any of the following methods:
> 1. **Control-Click**: In Finder, open `/Applications`, hold `Control` and click `Voxline.app`, select **Open**, and confirm in the alert dialog.
> 2. **System Settings**: Go to **System Settings** → **Privacy & Security**, scroll down to the **Security** section, and click **Open Anyway** next to the blocked Voxline notice.
> 3. **Terminal**: Remove the quarantine attribute by running: `xattr -cr /Applications/Voxline.app`

### iOS / iPadOS

Subscribe to the official AltStore / SideStore source for automatic update alerts and in-place upgrades:

```text
https://raw.githubusercontent.com/yamakze/Voxline/master/altstore-source.json
```

- [Add to SideStore](sidestore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Fyamakze%2FVoxline%2Fmaster%2Faltstore-source.json)
- [Add to AltStore](altstore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Fyamakze%2FVoxline%2Fmaster%2Faltstore-source.json)

Each release also includes an unsigned `ipa` for manual sideloading with [Sideloadly](https://sideloadly.io) or Xcode. Keep the same Apple ID when upgrading to preserve local tasks and models.

## Building

Requires macOS 26+, Xcode 26.2+ (Swift 6.2), and `rustup` for building the pinned [TinyASR](docs/tinyasr.md) C library.

```bash
# macOS
make build            # Build the Mac app bundle (dist/macos/Voxline.app)
make run              # Rebuild and launch the Mac app
make lint             # Check Swift module boundaries
make test             # Run boundary checks, distribution tests, and core Swift test suites
make benchmark        # Run Release benchmarks, including FLEURS with an installed Whisper model

# iOS & Release
make ios              # Build for iOS Simulator
make ios-run          # Launch inside iOS Simulator
make ios-test         # Run iOS unit and UI tests
make ipa              # Build unsigned Release IPA (dist/ios/Voxline-unsigned.ipa)
make release          # Build versioned Universal Mac ZIP, iOS IPA, and checksums
make clean            # Remove build caches and indexes, keeping dependencies and dist/
```

[Benchmark options and reports](docs/benchmarks.md)

## Architecture

[Package.swift](Package.swift) defines the module graph.

## Documentation

- [Data Handling & Privacy](docs/privacy.md)
- [Changelog](CHANGELOG.md) 

## License

[MIT](LICENSE).
