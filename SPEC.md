# Skra — Product & Technical Specification

> *Skrá* (Old Norse / Icelandic): parchment scroll, written document, file.

Skra is a free, native macOS PDF reader built to match Apple Preview's startup speed and quiet default window while giving heavy readers deep tools behind a command palette, keyboard shortcuts, and optional panels. Normal users see an open page with almost no toolbars; super users unlock fast research, reading, and page workflows without visual clutter.

---

## 1. Platform, Stack, and Boundaries

### Target platform and distribution
- **OS:** macOS 14+ (Sonoma and newer), Apple Silicon first (Universal binary optional).
- **Distribution:** Free via GitHub Releases and Homebrew Cask as a signed, notarized DMG (non-sandboxed so resuming moved files and indexing watched folders work cleanly without repeated permission prompts).
- **Scope:** macOS only (no iPad or cross-platform target for now).

### Tech stack
- **UI shell:** Swift and AppKit (`NSWindow` native tabs, `PDFView`, `NSSplitViewController`, `NSPanel`) for native scrolling physics, trackpad pinch-to-zoom inertia, 120Hz ProMotion smoothness, and reliable keyboard handling.
- **Overlays and panels:** SwiftUI embedded via `NSHostingView` for the command palette (`Cmd + K`), floating text-selection popover, "Continue Reading" launcher, notes sidebar, and settings window.
- **PDF engine:** Apple `PDFKit` (built-in rendering, forms, outlines, and standard annotations with zero external runtime binaries).
- **Color themes:** Core Image and Metal (`CIColorKernel`) single-pass GPU shaders.
- **Local OCR (v2):** Apple `Vision` (`VNRecognizeTextRequest`), offline on Apple Silicon.
- **Local state and index:** SQLite (via `GRDB.swift`) stored in `~/Library/Application Support/Skra/`.

### Design principles
- **Quiet by default:** Minimal auto-hiding top bar, sidebars closed until toggled, annotation controls appear only when text is selected.
- **No lock-in:** PDFs remain regular files in their original folders. Annotations write into the PDF using standard PDF annotation formats so files open cleanly in Preview and other readers.
- **Safe saves:** Every save writes atomically (write to temporary file, then swap) and restores any temporary display `cropBox` bounds before writing so view settings never alter the underlying PDF geometry.

### Explicit non-goals
- No AI chat sidebars, summarization gimmicks, or external LLM calls.
- No required sign-ins, accounts, telemetry nags, or upsell prompts.
- No proprietary cloud library that copies or traps user PDFs.
- No word-processor paragraph reflow editing inside PDFs.
- No Office file (Word, Excel, PowerPoint) format converters.

---

## 2. v1 Requirements: Daily-Driver Preview Replacement

### 2.1 Window, Tabs, and Session Resume
- Native macOS window tabs (`NSWindow` tabbing) with drag-to-reorder, tear-off windows, and automatic restoration of open tab groups on relaunch.
- File identification via a fast content fingerprint (SHA-256 of the first 64 KB + last 64 KB + total byte size, with file path fallback) so moving or renaming a PDF in Finder keeps your saved reading position and bookmarks intact.
- Per-file reading state saved to SQLite (debounced ~300ms during scrolling):
  - Page index and exact top-left PDF page coordinate (`pdfView.convert(point, to: page)`)
  - Zoom scale (`scaleFactor`) and `autoScales` flag
  - Display mode (Continuous Scroll, Single Page, Book Mode) and "First page is cover" flag
  - Per-file color theme override and margin-trim toggle
- Scroll coordinate restoration executes after initial window layout finishes so PDFKit does not reset the offset back to page top.
- Simple "Continue Reading" start window (shown only when launching Skra directly without opening a file) listing recent files with cover thumbnails, reading progress percentages, and quick fuzzy filtering.

### 2.2 Color Modes and Smart Dark Rendering
- Four presets:
  - **Light:** Original document colors.
  - **Dark:** Charcoal background (`#1A1A1E`) and soft light text (`#E5E5E7`).
  - **Sepia:** Warm cream background (`#F4ECD8`) with soft dark ink.
  - **Soft Paper:** Low-glare warm off-white (`#FAF8F5`).
- Single-pass Metal `CIColorKernel` attached to the inner document view inside `PDFView`'s scroll view, inverting brightness while keeping color hues intact (equivalent to luminance inversion + 180-degree hue preservation) so charts and colored diagrams stay readable at 120Hz.
- Automatic dark-page detection (sampling median brightness of a 32x32 page thumbnail) so already-dark PDFs (such as dark slide decks) are not inverted by mistake, with a per-file manual override.
- Photo preservation toggle: scan each page once with `CGPDFScanner` (tracking `Do` raster image draw operators and transform matrices), cache image bounding rectangles per page index, and exclude those rectangles from inversion so photographs stay in their original colors.

### 2.3 Reading Modes and Book Mode
- Three view layouts:
  - **Continuous Scroll**
  - **Single Page**
  - **Book Mode** (two-page spread using `displayMode = .twoUp` and `displaysAsBook = true`, paired with a quick "First page is cover" toggle for PDFs that begin straight on page 1)
- Automatic white-margin trimming:
  - Render fast low-resolution grayscale thumbnails (~72 DPI) across a sample of odd pages and even pages separately.
  - Compute ink edges while ignoring small scanner dust speckles, then union bounding boxes per side (odd vs. even) with 5% comfortable padding so facing pages in a book spread stay evenly sized and aligned.
  - Apply in memory via `page.setBounds(rect, for: .cropBox)` and always restore original crop boxes before writing any saved edits to disk.
- Distraction-free fullscreen mode with an auto-hiding top bar (filename, search trigger, theme toggle, page count) and an optional thin bottom progress line showing current chapter, page X of Y, and rough reading time remaining.
- Crisp page turning via arrow keys, spacebar, and horizontal trackpad swipes in Single Page and Book Mode.

### 2.4 Navigation, Command Palette, and Keyboard Controls
- Command palette (`Cmd + K`) to run any action, jump to any table-of-contents heading, jump to a page number, toggle reading modes or themes, and switch recent documents without adding toolbar buttons.
- Collapsible left sidebar (closed by default) with four clean views: Table of Contents, Page Thumbnails, Bookmarks, and Annotations.
- Customizable single-key and Vim-style shortcuts:
  - `j` / `k` smooth scroll, `h` / `l` or arrow keys for page turns
  - `/` or `Cmd + F` search
  - `g` jump to page
  - `b` toggle bookmark
  - `m` + key to set a temporary jump mark, `'` + key to jump back
  - `t` cycle color theme
  - `z` toggle distraction-free mode
- Custom exact back/forward navigation stack (`Cmd + [` and `Cmd + ]`) recording `(pageIndex, exactPoint)` before every internal link click, outline jump, search hit, or `Cmd + K` jump so jumping back always lands on the exact line you left.

### 2.5 Annotations, Forms, and Markdown Export
- Small floating selection bar appearing only when text is selected: four highlight colors, underline, strikethrough, attach sticky note, copy plain text, and macOS system dictionary lookup.
- Annotations sidebar with color filters, instant text filtering inside notes, and click-to-jump.
- Rectangular diagram snip tool to copy a high-DPI cropped image to the clipboard or attach it as an excerpt in the notes list.
- One-click export of all highlights, sticky notes, and clipped diagrams to clean Markdown (grouped by chapter and page) or plain text.
- Built-in PDF form filling and saved signature stamping via PDFKit, saved atomically in standard PDF format.

### 2.6 Single-File Search
- Fast search bar (`Cmd + F` or `/`) with match counts, next/previous navigation, surrounding line previews in the sidebar, and an optional pattern-search (regex) toggle.

---

## 3. v2 Requirements: Super-User Upgrades

### 3.1 Same-Document Split View and Pinned Reference Pane
- Vertical or horizontal split inside the same window using `NSSplitViewController`.
- Each split pane loads its own lazy `PDFDocument(url:)` instance pointing to the same file to avoid PDFKit shared-document rendering and selection bugs.
- Shared lightweight Swift coordinator keeps annotations synced across panes and serializes file saves safely.
- "Pin region" action to lock a specific chart, table, or formula into a side pane while continuing to scroll the main document.

### 3.2 Footnote, Citation, and Internal Link Hover Previews
- `NSTrackingArea` on the `PDFView` subclass hit-testing `page.annotation(at: point)` for `.link` annotations targeting an internal `PDFDestination` or `PDFActionGoTo`.
- After a ~250ms hover delay, renders a sharp cropped preview around the target coordinates on the destination page inside a floating `NSPanel` near the cursor.
- Option to click the preview to open that destination directly in the split pane without losing your spot.

### 3.3 Full-Window Page Organizer and Smart Compression
- On-demand full-window thumbnail grid (opened via `Cmd + K` or menu, never cluttering the main reading toolbar) supporting drag-and-drop page reordering, rotation, deletion, extracting page ranges, inserting blank or lined note pages, and merging two PDFs.
- Predictable file-size compression presets (Screen, Balanced, Print) with explicit DPI and JPEG quality settings instead of destructive default Quartz filters.

### 3.4 Local OCR via Apple Vision
- Background text recognition (`VNRecognizeTextRequest`) runnable on a single scanned page or an entire PDF, completely offline on Apple Silicon.
- Embeds an invisible, standard searchable text layer back into the PDF so Finder, Spotlight, Skra, and other PDF readers can search and select text.

### 3.5 Folder-Wide Search and Minimal Library Shelf
- Optional watched folders indexed locally into SQLite FTS5 (full-text search) for fast search across large PDF collections, with surrounding line snippets and regex support.
- Optional minimal shelf view showing reading progress, simple tags, and last-opened sorting without moving or copying files out of user folders.

---

## 4. Local SQLite Data Model (Sketch)

```sql
CREATE TABLE documents (
    fingerprint TEXT PRIMARY KEY,      -- SHA-256(first 64KB + last 64KB + byte_size)
    last_path TEXT NOT NULL,
    title TEXT,
    page_count INTEGER NOT NULL,
    last_opened_at INTEGER NOT NULL
);

CREATE TABLE reading_state (
    fingerprint TEXT PRIMARY KEY REFERENCES documents(fingerprint) ON DELETE CASCADE,
    page_index INTEGER NOT NULL DEFAULT 0,
    point_x REAL NOT NULL DEFAULT 0,
    point_y REAL NOT NULL DEFAULT 0,
    scale_factor REAL NOT NULL DEFAULT 1.0,
    auto_scales INTEGER NOT NULL DEFAULT 1,
    display_mode TEXT NOT NULL DEFAULT 'continuous', -- continuous | single | book
    first_page_is_cover INTEGER NOT NULL DEFAULT 1,
    margin_crop_enabled INTEGER NOT NULL DEFAULT 0,
    theme_override TEXT                              -- NULL = follow app default
);

CREATE TABLE bookmarks (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    fingerprint TEXT NOT NULL REFERENCES documents(fingerprint) ON DELETE CASCADE,
    page_index INTEGER NOT NULL,
    point_y REAL,
    label TEXT,
    created_at INTEGER NOT NULL
);

CREATE TABLE jump_marks (
    fingerprint TEXT NOT NULL REFERENCES documents(fingerprint) ON DELETE CASCADE,
    mark_key TEXT NOT NULL,            -- single char, e.g. 'a'..'z'
    page_index INTEGER NOT NULL,
    point_x REAL NOT NULL,
    point_y REAL NOT NULL,
    PRIMARY KEY (fingerprint, mark_key)
);

-- v2: folder-wide search index
CREATE VIRTUAL TABLE fts_pages USING fts5(
    fingerprint UNINDEXED,
    page_index UNINDEXED,
    content
);
```

---

## 5. Performance and Quality Targets

- **Cold launch:** Under 300ms to first painted page on Apple Silicon.
- **Scrolling and zoom:** Steady 60/120 FPS (ProMotion) on 500+ page documents, including with Dark or Sepia Metal shaders enabled.
- **File safety:** Atomic writes on every save, with original page `cropBox` geometry verified intact before writing.
- **App size:** Final `.app` bundle under 15 MB with zero external runtime dependencies beyond statically linked GRDB/SQLite.
