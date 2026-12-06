# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

MangaTL is a native macOS 26+ (Apple Silicon) SwiftUI/AppKit app that detects, OCRs, translates (Apple Translation framework, on-device) and re-letters manga pages. Swift 6 package, no Xcode project. `docs/ARCHITECTURE.md` is the authoritative design doc and `CONTRIBUTING.md` holds the ground rules; read them before non-trivial changes.

## Commands

```sh
tools/bundle.sh                 # release build → MangaTL.app (ad-hoc signed, sets MallocSpaceEfficient in Info.plist)
tools/bundle.sh debug           # debug build
open MangaTL.app

tools/test.sh                                   # all tests (swift test --no-parallel, MallocSpaceEfficient=1)
tools/test.sh --filter ProjectTests             # one suite
tools/test.sh --filter ProjectTests/reconcileAppendsNewFilesAndDropsMissingOnes   # one test
```

- Always run tests via `tools/test.sh`, not bare `swift test`: memory assertions need the allocator flag and serial execution.
- Tests use Swift Testing (`@Suite`/`@Test`), not XCTest.
- `PipelineTests` and `StageMemoryTests` skip silently unless models (`tools/export_models.py`, installed to `~/Library/Application Support/MangaTL/models`; override with `$MANGATL_MODELS`) and sample pages (`tools/fetch_samples.sh` → `spike/pages`, `spike/smoke`) exist.
- Smoke run / scroll benchmark exist only in `DEBUG` or `-DBENCH` builds (`Sources/MangaTL/ScrollBenchmark.swift`):
  ```sh
  SWIFT_FLAGS="-Xswiftc -DBENCH" tools/bundle.sh release
  MANGATL_SMOKE="$PWD/spike/smoke" ./MangaTL.app/Contents/MacOS/MangaTL | grep SMOKE   # snapshots → $TMPDIR/mangatl_*.png
  MANGATL_BENCH=/path/to/large/book ./MangaTL.app/Contents/MacOS/MangaTL | grep BENCH
  ```

## Architecture

Targets: **MangaTLCore** (all non-UI logic, tested), **MangaTL** (thin app layer over Core), **COnnxRuntime** (C shim exposing ONNX Runtime's C API — used instead of the ObjC wrapper because only the C API can disable the CPU memory arena).

- **Projects** are plain image folders; all app state lives in `<folder>/.mangatl/` (`project.json` = `ProjectFile`, `pages/<uuid>.json` = `PageDoc`, `layers/<uuid>/*.png` cropped image layers, `fonts/`). Pages are keyed by UUID so reordering never detaches work; `ProjectFile.reconcile` syncs with the folder on open. Never rename or delete the user's image files.
- `ProjectSource` (Core) reads/persists the project; `ProjectSession` (App) wraps it for the UI: page list, translation queue, export, state.
- **`PagePipeline`** (actor, one page at a time): decode ≤2400px (`PageDecoder`) → detect (`TextDetector`, RT-DETR) → OCR (`MangaOCR`/Baberu for ja/zh, `SystemOCR`/Vision otherwise) → `Translator` → erase (`Inpainter`: flat fill, `ToneFill` for screentone, AOT-GAN tiles otherwise; result is the "Text Clean-up" layer) → save `PageDoc`. Text stays live; re-translating replaces text and the clean-up layer but keeps user layers.
- **`PageRenderer`** composites page + visible layers + `Typesetter` text and is shared by reader, editor and exporter (WYSIWYG) — change rendering there, not per-view.

## Hard constraints

- **Memory budget: app process ≤ 250 MB peak.** Load one ML model at a time via `OnnxModel.withSession` and release it before the next stage; decode images only at the size displayed; add any new pipeline stage to `StageMemoryTests`. LaMa/LLM translation and larger detectors were rejected for this reason (see `docs/ARCHITECTURE.md`, `spike/PHASE0.md`).
- **Scrolling:** re-run the benchmark when touching `PageCollectionView`, `ReaderLayout`, `ThumbnailCache` or decoding (targets: 0 hitches in grid, <10 ms/s in reader). Reader pages are IOSurfaces and `ReaderLayout` uses prefix sums deliberately.
- Swift 6 strict concurrency: introduce no new warnings.
- Never commit models, sample images, fonts or `.mangatl/` folders.
- Commits: imperative subject ≤72 chars; add user-visible changes to `CHANGELOG.md` under **Unreleased**.
