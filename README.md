<div align="center">
  <img src="docs/icon.png" width="128" alt="eLibrary icon">

# eLibrary

### The KOReader Z-Library plugin experience, as a native iPhone app with its own reader and comic support.

Search Z-Library, download in one tap, and read EPUB and PDF with page curl, Kindle-style text controls and a Liquid Glass interface, with a trailing side tab bar on the iPhone Duo. Everything the [zlibrary.koplugin](https://github.com/ZlibraryKO/zlibrary.koplugin) does inside KOReader, on iOS, plus comics, which KOReader has never really done well.

[Install](#install-no-computer-needed) •
[Features](#features) •
[How it works](#how-it-works) •
[Building](#building) •
[Disclaimer](#disclaimer)

</div>

## About

[KOReader](https://github.com/koreader/koreader) has a popular plugin that lets you search Z-Library and send books straight to your e-reader. There is nothing like it on iPhone. eLibrary is that idea rebuilt as an iOS app: the same unofficial Z-Library API, plus a reader of its own, so finding a book and opening it is one flow.

KOReader is great for books but weak for comics. eLibrary keeps the KOReader-and-Z-Library way of working and adds a proper comic reader (CBZ, CBR, CB7 and PDF comics, with panel-by-panel reading) on the same shelf.

It is not KOReader and does not contain any KOReader code. It is built in SwiftUI and sideloaded as an unsigned IPA from GitHub Actions, so you do not need a Mac to build or install it.

## Features

- **Z-Library search**: by title, author or ISBN, with filters for format, language and sort order. Browse popular and recommended books, and see a book's details before downloading.
- **Server finder**: keeps its server list in step with the zlibrary KOReader plugin by itself, picks the fastest Z-Library server when the app opens, checks it when you open Discover and changes only if it has stopped working. A button in Settings tests every server, and you can enter your own address.
- **Format converter**: tap a book's format to pick another. If Z-Library has that format as its own file you get that one; otherwise it's converted on your iPhone (EPUB ↔ PDF, PDF → CBZ, FB2/TXT → EPUB, CBR/CB7 → CBZ and more). Anything already on your shelf, comics included, can be converted too: press and hold it in the Library and pick Convert.
- **One-tap download**: live progress, your daily download quota, and books land on your shelf ready to read.
- **Readest cloud (optional)**: connect a [Readest](https://github.com/readest/readest) account as a second source and download the books in your cloud library.
- **Reader built for iPhone**
  - Page curl or slide page turns, or continuous scroll
  - Tap the edges to turn, tap the middle for menus, pinch to change text size, swipe the left edge for brightness
  - Highlights and notes: press and hold, drag, then Highlight or Note; four colours, a Notes list, and Share all
  - Bookmarks, search inside the book (jumps to the exact match and marks it), and Look Up for any word
  - Folding, unfolding or turning the phone keeps the same first word on the page, and the words glide to their new places
  - Time left in the chapter or book, learned from your own reading speed (tap the readout to switch, like Kindle)
  - Kindle-style format sheet: fonts, size, spacing, margins, themes (OLED, Slate, Sepia, Paper)
  - Scrubber with a page preview, and a "Back to page" button after following a footnote
  - Tappable links, with your place saved per book
- **Comics, from [PanelSnap](https://github.com/jakebway/PanelSnap)**: CBZ, CBR and CB7 live on the same shelf as your books.
  - Panel Zoom: a neural network ([Inkwell](https://huggingface.co/cedarrapidsboy/inkwell-panel-models) panel models) finds each panel and tap moves panel to panel
  - Vertical scroll and right-to-left (manga) modes, pinch and double-tap zoom
  - Space Saver (always on): comics are stored as HEIC pages sized for your device's biggest screen, usually a third of the size
  - Ad-free browser (the compass on Discover, home is GetComics): downloaded comics are shrunk and added to your shelf
- **Fonts**: search and install fonts from Google Fonts for use in the reader.
- **Downloads**: a small pill on every tab shows what's downloading; tap it for the list.
- **Library**: Files and Cloud (Z-Library, Readest) buttons beside the title, search, sort (recent, added, title, author, progress), Books and Comics filters, a continue-reading shelf (press and hold a card to remove it) with time left, reading stats in Settings, and your choice of storage: the default folder or any folder you pick in Files. New files in that folder are picked up automatically.
- **Built for iPhone Duo**: nothing tappable under the camera cut-out, full-width controls, and an adaptive grid when unfolded.

Formats: EPUB, PDF and TXT open in the book reader; CBZ, CBR and CB7 (and any PDF you mark "Read as Comic") open in the comic reader. Other formats (MOBI, FB2 and so on) can be downloaded and shared to another app.

## Install (no computer needed)

1. On GitHub (website or app), open this repo, then **Actions**, then **Build IPA**, then **Run workflow**. It also runs on every push.
2. When it finishes (about 5 to 8 minutes), open **Releases** and download `eLibrary.ipa`.
3. Open the file in FlareStore or any sideloader to sign and install it. Only the newest build is kept in Releases.

Requires iOS 17 or later.

## How it works

**Z-Library.** eLibrary talks to the same app API as zlibrary.koplugin: sign-in, `/eapi/book/search`, `/eapi/book/{id}/{hash}/file` for the download link, and so on. It finds a working mirror automatically, follows mirror moves and skips bot-check pages. Your login is stored in the device Keychain and only sent to Z-Library.

**Reader.** Books are opened with [Readium Swift Toolkit](https://github.com/readium/swift-toolkit). Pages are then laid out by our own engine and shown as page images, which is what makes a real page curl possible. See [ARCHITECTURE.md](ARCHITECTURE.md) for details.

Because Z-Library does not document or support this API, it can change or stop working at any time.

## Building

The workflow in `.github/workflows` builds an unsigned IPA with XcodeGen and `xcodebuild` on a macOS runner (`Scripts/build-ipa.sh`). A separate manual workflow, **UI test (simulator)**, runs the app in an iOS simulator and publishes screenshots to the `ci-report` branch.

On a Mac you can also run `xcodegen` and open the generated project in Xcode.

```
eLibrary/App       app entry, theme and Liquid Glass helpers
eLibrary/Core      Z-Library client, account, library store, downloads, file picker
eLibrary/Views     Library, Discover, book detail, settings
eLibrary/Reader    reader screen and model, format sheet
eLibrary/Reader/Engine   page layout, page curl, scroll mode, links
Scripts            build-ipa.sh, icon and test-book generators
Tests/UI           simulator UI tests
```

## Credits

- [zlibrary.koplugin](https://github.com/ZlibraryKO/zlibrary.koplugin) for the API groundwork and the idea
- [KOReader](https://github.com/koreader/koreader), for the reading experience this aims to bring to iPhone
- [Readium Swift Toolkit](https://github.com/readium/swift-toolkit) for opening books
- [Readest](https://github.com/readest/readest) for the optional cloud library

## Disclaimer

This project is for educational purposes only and is not affiliated with Z-Library, KOReader or Readest. It hosts no content. Please respect copyright law and use it responsibly.
