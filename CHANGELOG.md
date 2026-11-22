# Changelog

All notable changes to this project are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased] — 5.0.0

### Changed

- Rewrite the app as a native SwiftUI app. It needs Apple Silicon and macOS 14 or later.
- Bundle a static `llama-server` (llama.cpp, arm64). The app has no other runtime dependency.
- Start with fresh data. The app does not import data from 4.1.1.
- Load the installed default model at launch. Parsing uses a loaded vision model or switches to an installed one.
- Count tokens exactly with the server tokenizer. Chat, the health report and the summarizer fit the real context size.
- Build the document index when parsing ends. Store index vectors in a compact format.
- Parse pages, render PDFs and read parsed documents faster.
- Simplify the screens: shorter sidebar labels, fewer tips and placeholders.
- Ask for confirmation before the delete-all actions and before you disable protection.
- Reload the model when you change the context size.

### Fixed

- Verify model downloads before installing them. Resume dropped downloads. Install a vision model only when both files are valid.
- Fit the health report into the context window. Keep the newest documents and show how many the app left out.
- Correct the HbA1c, prolactin and urea conversions.
- Keep trends accurate after partial failures. Show a warning when some documents fail.
- Stop losing pages and trends on long documents.
- Never save partial output after a cancel or a truncated answer.
- Give every document its own parsed output, so `a.pdf` and `a.png` do not share a file.
- Remember the default model that you choose in Settings.
- Fix races in model start-up and in the chat history summary.

### Removed

- The Python/PySide6 app and its PyInstaller packaging. Version 4.1.1 stays in the git history and in its GitHub release.
- Intel Mac and macOS 13 support.
