# Lab Analyzer

Native macOS app that analyzes medical lab reports with local language models. Everything runs on your Mac. No data leaves the device.

Lab Analyzer is not a medical device. Ask a doctor about your results.

## Features

- **Parsing**: converts PDF, PNG and JPEG reports into text with a local vision model.
- **Chat**: answers questions about your documents. The app retrieves the relevant passages first.
- **Trends**: extracts numeric biomarkers and plots them over time.
- **Health report**: writes a summary of your history that you can show to your doctor.

## Requirements

- Apple Silicon Mac
- macOS 14 or later
- Xcode 16 or later (to build from source)
- CMake (to build the runtime)

## Build

Build the inference runtime once. The script downloads a pinned llama.cpp source and builds a static `llama-server` into `macos_native/Lab Analyzer/LlamaRuntime/`.

```bash
macos_native/scripts/build-llama-runtime.sh
```

Then open the project in Xcode and run it:

```bash
open "macos_native/Lab Analyzer/Lab Analyzer.xcodeproj"
```

Or build from the command line:

```bash
cd "macos_native/Lab Analyzer"
xcodebuild -project "Lab Analyzer.xcodeproj" -scheme "Lab Analyzer" -configuration Release build
```

To build a release DMG, run `macos_native/scripts/make-dmg.sh`. It builds the runtime if needed, builds the Release app into `build/xcode` and writes `dist/Lab Analyzer <version>.dmg`. Without `DEVELOPER_ID` the app is ad-hoc signed. With `DEVELOPER_ID="Developer ID Application: Name (TEAMID)"` and `NOTARY_PROFILE=<notarytool keychain profile>` the script signs, notarizes and staples the app and the DMG.

## Install the DMG

An ad-hoc signed DMG is not notarized. macOS blocks the app after download.

1. Open the DMG and drag `Lab Analyzer.app` to `/Applications`.
2. Remove the quarantine attribute:

   ```bash
   xattr -dr com.apple.quarantine "/Applications/Lab Analyzer.app"
   ```

3. Open the app.

## Data and privacy

The app stores all data in:

```text
~/Library/Application Support/Lab Analyzer/
```

- Models, documents, parsed text, chats, reports and settings stay in this folder.
- Inference runs in a local `llama-server` process on `127.0.0.1`.
- The app uses the network only to download models.
- You can protect your data with a password. The app then encrypts the files with AES-256-GCM.

## Project layout

```text
.
├── macos_native/
│   ├── scripts/build-llama-runtime.sh   # builds the static llama-server
│   ├── scripts/make-dmg.sh              # builds, signs and packs the DMG
│   └── Lab Analyzer/
│       ├── Lab Analyzer.xcodeproj
│       ├── Lab Analyzer/                # app sources (SwiftUI)
│       ├── Lab AnalyzerTests/           # unit tests
│       └── Lab AnalyzerUITests/         # UI tests
├── assets/                              # logo and icons
└── LICENSE
```

The earlier Python/PySide6 version (4.1.1) is available in the git history and in the v4.1.1 GitHub release.
