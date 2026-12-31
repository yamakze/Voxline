# Third-party notices

Voxline is licensed under the [MIT License](../LICENSE). Third-party components retain their own licenses.

The application links WhisperKit and ArgmaxCore from Argmax Open-Source SDK v1.1.0, pinned to `1e2a163736dfa5a198e637ae44c114e1c6d5cc2d`. WordTimestampAligner adapts this version's SegmentSeeker, preserves its MIT attribution, and corrects the word-alignment matrix row stride.

- [Argmax MIT license](Argmax-LICENSE.txt)
- [Vendored component notices](Argmax-NOTICES.txt)
- [Sparkle MIT license and bundled component notices](Sparkle-LICENSE.txt): Sparkle 2.10.0 is linked only by the macOS application.
- [TinyASR Apache-2.0 license](TinyASR-LICENSE.txt): Built from source (`dkaraush/tinyasr`, pinned to `c2e03f26442ab2e4b9e14c3919a85eede2f86d84`) and statically linked on macOS and iOS. On-demand language packs (`TelegramMessenger/TinyASR`, Apache-2.0) and the shared Silero VAD model (MIT) are downloaded separately.

These files reproduce the pinned dependency's LICENSE and NOTICES and are bundled with both platform applications. Model weights are downloaded separately and retain their respective licenses.
