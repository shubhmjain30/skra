<img src="Resources/icon.png" width="128" alt="Skra app icon">

# Skra

A free, native PDF reader for macOS. It opens fast and stays out of the way, with deeper tools a shortcut away when you want them.

*Skrá* is Old Norse and Icelandic for a parchment scroll or written document.

<img src="docs/images/dark.png" alt="A PDF in Dark mode, with its contents in the sidebar and a photo in its original colors">

- No account, no telemetry, no AI. Skra goes online only when you choose **Check for Updates…**, to ask GitHub for the latest version.
- Your PDFs stay ordinary files where you left them. Highlights and notes are saved as standard PDF annotations.

## Features

**Reading**
- Light, Dark, Sepia and Soft Paper themes. Dark mode keeps photos in their original colors.
- Continuous, single-page and book layouts, with automatic margin trimming.
- Tabs, and every PDF reopens where you stopped, even if the file was moved or renamed.
- Split view, pinned regions, and previews when you hover over a link inside a PDF.

**Finding things**
- Search with regular expressions, a command palette, bookmarks, and back and forward navigation.
- A library that searches the text of every PDF in the folders you choose.
- Text recognition for scanned PDFs, done on your Mac.

**Editing**
- Highlights, notes, form filling and signatures.
- Export of notes to Markdown or plain text.
- A page organizer to reorder, rotate, delete, extract and merge pages.
- Compressed copies with a choice of quality.

| Split view, in Sepia | Command palette, in Light |
|---|---|
| <img src="docs/images/split.png" alt="Two parts of the same PDF side by side, with highlights"> | <img src="docs/images/palette.png" alt="The command palette open over a PDF, listing actions and their shortcuts"> |

<sub>The photo in the screenshots is *Earthrise* by Bill Anders, NASA (public domain).</sub>

## Install

Skra needs macOS 14 or later. It is built for Apple Silicon and Intel. The tests run on macOS 15 and 26, but the app has only been used by hand on Apple Silicon.

1. Download `Skra.dmg` from the [Releases page](../../releases) and drag Skra to Applications.
2. Open Skra. macOS will say that it cannot verify the app. Dismiss the message.
3. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to Skra.

macOS shows this warning because the app is not notarized by Apple, which requires a paid developer membership. You may see it again after an update. If you would rather not skip the check, build Skra yourself.

## Build from source

You need Swift 6, which comes with Xcode 16 or its Command Line Tools (`xcode-select --install`). There are no other dependencies. In the source folder, run:

```sh
./scripts/bundle_app.sh
open build/Skra.app
```

Run the tests with `swift test`. They briefly open windows on your screen. On Xcode 26, run `swift test --filter SkraCoreTests` and `swift test --filter SkraTests` separately.

## Shortcuts

| Key | Action |
|---|---|
| `⌘K` | Command palette, which lists every action |
| `⌘F` or `/` | Search |
| `⇧⌘L` | Library |
| `⌃⌘O` | Organize pages |
| `⌃⌘\` | Split side by side |
| `j` / `k` | Scroll down / up |
| `h` / `l` | Previous / next page |
| `g` | Go to page |
| `b` | Bookmark the page |
| `m` or `'`, then a key | Set a mark, or jump back to it |
| `t` | Next theme |
| `z` | Distraction-free fullscreen |

The single-key shortcuts can be changed in Settings.

## Known limits

- Page organizer changes and recognized text cannot be undone once saved. Try them on a copy first.
- The second half of a split view is for reading only.
- The library looks for changed files when Skra starts, when you return to it and when you open the library, not continuously.
- Updates are not automatic. Choose **Skra → Check for Updates…** to see if there is a new version.

## Your data

Reading positions, bookmarks and the library index are kept in `~/Library/Application Support/Skra/`. Delete that folder to remove them.

## Contributing

Bug reports and pull requests are welcome. Please run `swift test` first, and add a test for new behavior. [SPEC.md](SPEC.md) describes what Skra aims to be, and what it will not do. When reporting a crash or a display problem, include your macOS version and, if you can share it, a PDF that shows it.

## License

Copyright © 2027 shubhmjain30

Skra is free software under the [GNU General Public License, version 3](LICENSE). You may use, change and share it, but versions you distribute must come with their source code under the same license. It comes with no warranty.
