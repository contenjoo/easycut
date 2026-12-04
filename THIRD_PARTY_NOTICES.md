# Third-party notices

The release build bundles these components (license texts in [vendor/licenses/](vendor/licenses)):

- FFmpeg 8.0 — LGPL-2.1, built with the SecureTransport patch in `vendor/licenses` by `scripts/build_deps.sh`
- whisper.cpp v1.9.4 — MIT
- macOS includes OpenAI Whisper's multilingual base model (MIT) and the standalone yt-dlp 2026.11.23 macOS executable (GPL-3.0-or-later). The [component source list](vendor/licenses/media-sources.txt) identifies the releases, and the [yt-dlp dependency notices](vendor/licenses/yt-dlp-third-party.txt) cover the components of the executable.

The Windows installer also includes MediaPipe Tasks Vision and the landscape Selfie Segmenter model from Google LLC (Apache-2.0). [Model, version and license details](windows/app/src-tauri/resources/licenses/MediaPipe-notice.txt) and [license text](windows/app/src-tauri/resources/licenses/MediaPipe-Apache-2.0.txt) are included in its resources/licenses directory.

EasyCut includes Node.js 22.23.5 and the original notices distributed with its npm rendering packages, including the [Remotion license](https://github.com/remotion-dev/remotion/blob/main/LICENSE.md), [HyperFrames](https://github.com/heygen-com/hyperframes) and GSAP. The Mac installer includes the Chromium headless shell and its component licenses in `Contents/Resources/licenses/Chromium-headless.txt`.
