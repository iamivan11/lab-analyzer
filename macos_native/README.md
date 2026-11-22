# Lab Analyzer — native macOS rewrite

Native SwiftUI rewrite of the Lab Analyzer desktop app. The Python/Qt
version under the repo root stays the reference implementation and is
**not** modified; this directory is a parallel, from-scratch port.

## Stack

- Swift + SwiftUI (macOS-only)
- `llama.cpp` for local LLM/VLM inference (added in a later iteration)
- Apple-native frameworks: PDFKit (report render), Vision/PDFKit
  (document → image), Charts (biomarker trends)

## Status

Scaffold only:

- Sidebar navigation with all 7 sections (Chat, Documents, Trends,
  Health Report, Models, Profile, Settings).
- Placeholder detail panes.
- Catppuccin Mocha dark palette (`Theme.swift`), matching the Qt app.

Inference, RAG, parsing, and per-section UIs are not implemented yet.

## Build & Run

Open in Xcode (16+):

```
open "Lab Analyzer/Lab Analyzer.xcodeproj"
```

Then Run (Cmd+R), or use the SwiftUI Canvas preview for individual
views.

The project uses Xcode 16 synchronized file groups, so new `.swift`
files added on disk are picked up automatically — no manual project
membership step.
