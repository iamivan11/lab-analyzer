# Lab Analyzer

macOS desktop app for analyzing medical lab reports with local LLMs.

The app is built for private, on-device processing: profile data, medical documents, chats, generated reports, biomarkers are stored locally.

## Features

- **My Profile**: stores basic user context used in prompts.

  ![My Profile](demo/my_profile.png)

- **Models**: downloads and runs supported local LLMs.

  ![Models](demo/models_mymodels.png)

- **Medical Documents**: allows for PDF, PNG, and JPEG reports to be uploaded and saves them in a LLM-understandable format locally on your device.

  ![Medical Documents](demo/medical_documents.png)

- **Chat with Documents**: retrieves relevant data from your uploaded documents and answers questions with the local model.

  ![Chat with Documents](demo/chat_with_documents.png)

- **Health Report**: generates a concise medical summary report from parsed documents. Helpful for getting your doctor acquainted with your medical history.

  ![Health Report](demo/health_report.png)

- **Trends**: extracts numeric biomarkers and displays their dynamics over time with interactive informative charts.

  ![Trends](demo/trends.png)

- **Settings**: provides greater control to user, including advanced privacy measures.

  ![Settings](demo/settings.png)

## Datasets

The open synthetic dataset used for evaluation (30 reports across 6 panels and 5 timepoints, with ground-truth biomarker values and chat Q&A pairs) is available at:
https://drive.google.com/drive/folders/1mQY7hP6vl4UkyA5q8l4BlnCi0QMSXxhn?usp=sharing

## Local-first Approach

### LLMs

- Runtime: llama.cpp `llama-server`, bundled in `bin/` (no external service).
- Acceleration: Metal on Apple Silicon, CPU fallback on Intel Macs.
- Downloads: restricted to a curated allowlist of HuggingFace repos; anything else is refused.
- Vision: multimodal models add an `mmproj` projector to parse report images.
- Supported models (GGUF, `Q4_K_M`):
  - `Qwen3.5-9B` — vision, ~6.6 GB — default chat model
  - `Qwen3.6-35B-A3B` — vision, ~23 GB — selectable as chat default
  - `GPT-OSS-20B` — text-only, ~11.6 GB
  - `MedGemma-4B-IT` — vision, ~2.5 GB — document parsing

### RAG

- Embedding model: `jinaai/jina-embeddings-v5-text-small`
- Chunk size: `500`
- Chunk overlap: `100`
- Retrieval count: `top_k = 15`
- Stored metadata per chunk:
  - `source`
  - `report_date`
  - `report_type`
  - `chunk_index`
- Retrieved chunks are compressed before final answer generation.

### User Data

Runtime data is stored outside the repository:

```text
~/Library/Application Support/Lab Analyzer/
  models/
  documents/
  parsing_output/
  filtering_output/
  reports/
  logs/
  settings.json
  profile.json
```

## Setup

### Requirements

- macOS 13.0 (Ventura) or newer
- Apple Silicon (Metal acceleration) or Intel Mac (CPU fallback)
- Python 3.12+
- [uv](https://docs.astral.sh/uv/) package manager

### Installation

```bash
uv sync                                                    # create env + install deps
uv run lab-analyzer                                        # run the app from source
./.venv/bin/python lab_test_analysis_with_llm_rag/main.py  # alternative: run directly
```

## Tests

```bash
./.venv/bin/python -m pytest
```

## Build macOS App

```bash
packaging/build_macos.sh
```

Output: `dist/Lab Analyzer.dmg`.

The DMG is not notarized, so macOS Gatekeeper may warn external users.

### macOS refuses to open the app ("damaged" / "cannot be opened")

Because the DMG isn't notarized, macOS quarantines the `.app` on download and Gatekeeper refuses to launch it. After dragging `Lab Analyzer.app` into `/Applications`, strip the quarantine attribute:

```bash
xattr -dr com.apple.quarantine "/Applications/Lab Analyzer.app"
```

Then open the app normally.

## Structure

```text
.
├── lab_test_analysis_with_llm_rag/   # main package
│   ├── main.py                       #   app entrypoint
│   ├── config/                       #   paths, model catalog, typed settings
│   ├── core/                         #   non-UI logic: RAG, LLM/VLM, biomarkers, security
│   └── ui/                           #   PySide6 screens (chat, documents, models, biomarkers)
├── assets/                           # in-app icons + macOS bundle icon
├── bin/                              # bundled llama-server binary + dylibs
├── packaging/                        # macOS PyInstaller spec + build script
├── eval/                             # evaluation datasets
├── tests/                            # automated tests
└── report/                           # thesis/report sources
```

## Tech Stack

The stack favors fully local, on-device inference — each concern handled by a focused tool.

| Layer            | Choice                           | Why this over alternatives                                |
| ---------------- | -------------------------------- | --------------------------------------------------------- |
| Language         | **Python 3.12**                  | Mature ML/PDF ecosystem; matches the bundled tooling      |
| Desktop UI       | **PySide6 (Qt)**                 | Native widgets; QThread keeps inference off the UI thread |
| LLM/VLM runtime  | **llama.cpp `llama-server`**     | Local GGUF inference with Metal acceleration, no cloud    |
| Models           | **GGUF**                         | Quantized models that run fully on-device                 |
| Vector DB        | **ChromaDB**                     | Embedded, serverless, local persistence                   |
| Embeddings       | **sentence-transformers · Jina** | On-device chunk embeddings                                |
| Config/settings  | **pydantic**                     | Typed validation of settings/config                       |
| Packaging        | **PyInstaller**                  | Self-contained macOS `.app`/`.dmg`                        |
| Env & deps       | **uv**                           | Fast installs with a real lockfile                        |
