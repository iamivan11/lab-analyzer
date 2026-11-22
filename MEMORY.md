# MEMORY

Agent notes for Lab Analyzer. Keep this file current after every task.

## Project

Native SwiftUI macOS app (5.0.0). Local, private analysis of lab reports: parsing, chat over documents, trends, health report. The Python/PySide6 app (4.1.1) is retired. It lives in git history and the v4.1.1 GitHub release.

Source: `macos_native/Lab Analyzer/Lab Analyzer/`. Runtime script: `macos_native/scripts/build-llama-runtime.sh`.

## Architecture

- Stores (`ModelStore`, `DocumentStore`, `ChatStore`, `BiomarkerStore`, `HealthReportStore`, `SettingsStore`, `SecurityStore`) own the data under `AppPaths.dataDir`.
- `LlamaServer` runs the bundled `llama-server` as a subprocess on a free `127.0.0.1` port. It polls `/health`, records the real `n_ctx` and starts one model at a time.
- `Embedder` runs a second `llama-server` with `--embeddings` for the retrieval model.
- `LLMGate` is a single-slot gate. The chat server runs with `--parallel 1`, so one section uses it at a time.
- `TokenCounter` asks the server `/tokenize` and caches per server. It falls back to an estimate when the server is down. All budgets (chat, RAG, summarizer, health report) use it and the server's `n_ctx`.
- `DocumentIndex` is an on-device vector index. It builds when a parse batch ends. Vectors are packed Float32. Ranking uses vDSP.
- `SecureFile` encrypts user-data files transparently (AES-GCM, header `LAENC1`) when a session key is set. `Crypto` derives the key (PBKDF2-SHA256, 600k iterations) and wraps a random data key.
- The `llama-server` binary ships in `Contents/Helpers`, signed by an Xcode build phase.

## Decisions

- llama.cpp, not MLX (decided 2026-11-22 after two independent reviews). MLX Swift supports the same models and features, so it adds no capability. It is not faster across the board (llama.cpp decodes faster on Qwen3.6-35B-A3B). A GPU out-of-memory error in mlx-swift ends in `fatalError` and kills the app, while the `llama-server` subprocess isolates crashes. MLX also adds about 11 SwiftPM packages.
- Apple Silicon and macOS 14+ only. No Intel build.
- Fresh data start. No migration from the Python app.
- Static runtime: pinned llama.cpp commit, arm64, no OpenSSL, no rpath. The build script fails on any non-system dependency or a `minos` other than 14.0.
- The app is unsigned and not notarized for now. The DMG needs the `xattr -dr com.apple.quarantine` step.

## Conventions

- Change at most 5 files per task. Split larger work first.
- Unit tests use Swift Testing. UI tests use XCTest.
- Tests never touch the real data folder, which holds medical data. `AppPaths.dataDir` reads `LAB_ANALYZER_DATA_DIR`, and falls back to a temp folder under XCTest. UI tests set a temp folder. When you run tests from `xcodebuild`, pass the variable as `TEST_RUNNER_LAB_ANALYZER_DATA_DIR`.
- Never read, move or delete `~/Library/Application Support/Lab Analyzer`. Use synthetic data in tests.
- Git-ignored local folders (`tmp/`, `eval/`, `tests/`, `report/`, `unreleased/`, `build/`, `dist/`, `bin/`, `data/`) belong to the owner. Some hold real medical data. List names only.
- Conventional commits: feat, fix, refactor, docs, test, chore, ci, perf, build, style.

## TODO

- Refresh the model catalog (`Model.swift`).
- Test manually with real PDFs.
- Releases stay ad-hoc signed: the owner has no Apple Developer ID (paid) and will not get one soon. `make-dmg.sh` keeps the notarize path for later.
