<div align="center">
  <img src="docs/icon.png" width="128" alt="eLibrary icon">

# eLibrary

A sleek iPhone ebook reader with Z-Library built in. Search, download and read EPUB and PDF books in one place.
</div>

## What it does

- **Discover**: search Z-Library by title, author or ISBN; browse popular and recommended books; filter by format, language and sort order.
- **Download**: one tap puts the book on your shelf, with live progress and your daily quota in Settings.
- **Read**: full-screen reader (Readium) for EPUB and PDF. Themes (OLED, Slate, Sepia, Paper), fonts, size, margins, pages or scroll, table of contents, and your place saved per book.
- **Library**: continue-reading card, covers, progress, press and hold for options. Books live in the **eLibrary** folder in the Files app, so you can drop files in too.
- **Add from Files**: uses the same UIKit document picker as the other apps (copies the file in).
- Built for **iPhone Duo** (nothing tappable under the top-right camera, controls on the leading side, adaptive grid when unfolded) with iOS 27 Liquid Glass styling.

## Install (no computer)

1. GitHub app or website → this repo → **Actions** → **Build IPA** → **Run workflow** (it also builds on every push).
2. When it finishes (about 5-8 minutes) open **Releases** and download `eLibrary.ipa`.
3. Open it with FlareStore (or any sideloader) to sign and install. Only the newest build is kept in Releases.

## How the Z-Library part works

eLibrary talks to the same unofficial app API as the [zlibrary.koplugin](https://github.com/ZlibraryKO/zlibrary.koplugin) KOReader plugin: sign-in (`/rpc.php`, falling back to `/eapi/user/login`), `/eapi/book/search`, `/eapi/book/{id}/{hash}/file` for the download link, and so on. It finds a working mirror automatically (health-checking `/eapi/info/ok`), follows mirror moves, and skips bot-check pages. Z-Library can change or switch off any of this at any time.

## Notes

- EPUB and PDF open in the built-in reader. Other formats (MOBI, FB2, ...) can be downloaded and shared to another app; the search format filter defaults to EPUB.
- Your Z-Library login is stored in the device Keychain and only sent to Z-Library.
- For educational purposes. Please respect copyright and use it responsibly.

## Project layout

```
eLibrary/App       app entry + theme (Liquid Glass helpers)
eLibrary/Core      Z-Library client, account, library store, downloads, file picker
eLibrary/Views     Library, Discover, book detail, sign-in, settings
eLibrary/Reader    Readium wrapper, reader screen, appearance sheet
Scripts            build-ipa.sh (used by the workflow), make_icon.py
```

See [ARCHITECTURE.md](ARCHITECTURE.md) for how the code is organised.
