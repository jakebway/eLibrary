<div align="center">
  <img src="docs/icon.png" width="128" alt="eLibrary icon">
  <h1>eLibrary</h1>
  <p>A sleek iPhone e-book reader with Z-Library built in.<br>Search, download and read, all in one app.</p>
</div>

## What it does

- **Discover**: search Z-Library by title, author or ISBN, filter by format and language, browse popular and recommended books, see details and similar books.
- **Library**: your books as a cover grid, with Continue Reading, shelves (Reading, Unread, Finished), sort, search and long-press actions.
- **Reader**: EPUB, PDF, CBZ and TXT, powered by [Readium](https://github.com/readium/swift-toolkit). Themes (Paper, Sepia, Dusk, Black), fonts, text size, spacing, margins, contents, a progress scrubber, remembered position. Tap the edges to turn pages, tap the middle for controls.
- **Account**: sign in with email and password (or session keys), daily download quota, saved books and download history, and automatic mirror discovery when a server stops working.
- **Add your own books**: the **+** button uses the same UIKit document picker as iOXcode and PanelSnap. Books also appear in Files, under eLibrary, Books.
- Built for the iPhone Duo: full-screen layout, nothing tappable under the cover-screen camera, Liquid Glass controls.

The Z-Library part is a Swift port of the API layer of [zlibrary.koplugin](https://github.com/ZlibraryKO/zlibrary.koplugin) (two-endpoint sign-in, mirror moves, bot-check detection, quota handling).

## Get the app

1. GitHub, **Actions**, **Build IPA**, **Run workflow** (it also runs on every push).
2. After about 5 to 8 minutes open **Releases** and download `eLibrary.ipa`.
3. Open it with FlareStore (or any sideloader) to sign and install.

There is only ever one release: each build replaces the previous one.

## Notes

- Z-Library does not document or support this API for other apps. It can change at any time.
- Please respect copyright law in your country.
- Reader: Readium swift-toolkit (BSD-3-Clause). Z-Library port: based on zlibrary.koplugin (see its license).
