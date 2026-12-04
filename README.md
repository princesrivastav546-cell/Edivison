# Edivison — Simple Video Editor

A free, VN-style video editor for Android. Trim, split, filters, text,
music, speed, stickers and 1080p export — no account, no watermark, no
server. Everything is edited on your phone with FFmpeg.

## Features (v1)

| Feature | What it does |
|---|---|
| Import video | Pick videos from the gallery; add more clips to one project |
| Preview | Play / pause, seek, mute, fullscreen, timeline playhead |
| Timeline | Clip cards with real thumbnails, tap-to-seek audio waveform |
| Trim | Drag the start / end handles of any clip |
| Split | Cut a clip at the playhead into two clips |
| Filters | None, Bright, Warm, Cool, Vivid, Mono, Sepia, Faded (real FFmpeg filters on export) |
| Text | Add text, drag it anywhere on the preview, change size |
| Music | Add a song from your device, control its volume, mixed under the video audio |
| Speed | 0.5x – 2x per clip |
| Stickers | Emoji stickers, draggable, resizable |
| Transitions | None or Fade (crossfade) between clips |
| Export | Up to 1080p MP4 (H.264 + AAC), saved straight to the Gallery |

Projects are saved on the phone, so you can close the app and keep
editing later.

## How it works (tech)

- **Flutter 3.50.1** — the app UI (VN's light look: warm cream, tan-brown accent).
- **FFmpeg 8.1.2** via the maintained fork
  [`ffmpeg_kit_flutter_new`](https://pub.dev/packages/ffmpeg_kit_flutter_new)
  (the original `ffmpeg_kit_flutter` is archived). Thumbnails, waveforms
  and the whole export run through one FFmpeg filter graph on-device.
- Export uses **libx264**, which is GPL-licensed — that is why this app is
  distributed under **GPL-3.0** and its source is public here on GitHub.
- The release APK is signed with the debug key, which is fine for
  installing it on your own phone. For a Play Store release you would
  need your own release keystore.

## Get the APK — no computer needed

### 1. Create the GitHub repo (once)

1. Open github.com in Chrome on your phone and sign in as
   **princesrivastav546-cell**.
2. Tap **+ → New repository**.
3. Repository name: `Edivison`. Keep it **Public**. Tap **Create repository**.
4. Leave the repo empty — do **not** add a README or .gitignore there.

### 2. Push this code to the repo (from your phone, in Termux)

```bash
# Install git once (if you don't have it)
pkg install git -y

# Clone your empty repo
git clone https://github.com/princesrivastav546-cell/Edivison.git
cd Edivison

# Copy ALL files from this project folder into the Edivison folder
# (in your file manager: select all files in the Edivison project
# folder → copy → paste into the cloned Edivison folder)

git add .
git commit -m "Edivison v1.0.0"
git push origin main
```

GitHub will ask for your username and a **Personal Access Token**
(passwords don't work for push any more). Create one at
GitHub → Settings → Developer settings → Personal access tokens →
Tokens (classic) → Generate new token, tick `repo`, and use it as the
password. Keep it secret — never paste it in a chat.

> No Termux? You can also use the GitHub website: open the repo →
> **Add file → Upload files** and upload the project files. Uploading
> many files this way is slow, so Termux is recommended.

### 3. Download the APK

1. After the push, open the repo on GitHub → tap the **Actions** tab.
2. Open the run called **"Build Edivison APK"** and wait until it is
   green (the first build takes 10–20 minutes — it downloads the
   Flutter SDK and the FFmpeg libraries).
3. Scroll to the bottom → **Artifacts → edivison-apk** → download the
   zip, unzip it, and tap `app-release.apk` to install.
4. If Android asks, allow **"Install unknown apps"** for your browser
   or file manager.

Every later push to `main` builds a fresh APK automatically.

## Known limitations (v1)

- The filter you see in the preview is an approximation — the real
  filter is applied during export, so the exported video can look
  slightly different from the preview.
- With the **Fade** transition, text / sticker timings can be off by up
  to ~0.5 seconds per clip boundary in the exported video.
- Export speed depends on your phone; long 1080p videos take a few
  minutes. Keep the app open while exporting.
- Minimum Android version is 7.0 (API 24).
- The APK is large (~229 MB) because FFmpeg's Full-GPL build ships
  native libraries for three CPU architectures (arm64, armv7, x86_64).
  A future version can split the APK per architecture to shrink it.

## Build notes

- The release build was verified end-to-end with
  `flutter build apk --release` (Flutter 3.50.1, AGP 9.3.1) — it
  produces a working `app-release.apk` (package `com.edivison.app`,
  version 1.0.0).
- Two build fixes live in the Android config, both with comments in
  the code:
  - `android/build.gradle.kts` forces every module (app + plugins) to
    compile against SDK 36 — some plugins pin SDK 34, which AGP 9
    refuses to mix with plugins that require 36+.
  - `android/app/build.gradle.kts` disables Lint on release builds —
    Lint's CommentDetector crashes with an internal
    `NoSuchMethodError` under AGP 9.3.1 (a toolchain bug, not an app
    issue). `flutter analyze` already covers static checks.
- Binary files are deliberately not in this repo: the launcher icon
  PNGs and `gradle-wrapper.jar` are generated/downloaded by the
  "Prepare Android build files" step in
  `.github/workflows/build-apk.yml` before every CI build (tan
  #9C7B54 icon with a white "E"). If you clone this repo to build
  locally, run `flutter pub get` first and make sure those files
  exist (they are part of a normal `flutter create` project).

## Build locally (optional)

```bash
flutter pub get
flutter analyze
flutter build apk --release
```

Requires Flutter 3.50.1 and Java 17.
