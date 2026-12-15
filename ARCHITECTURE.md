# eLibrary: how the code is laid out

SwiftUI app, iOS 17+ (Liquid Glass on iOS 26+ with a material fallback). No Mac needed: GitHub Actions builds an unsigned IPA
(`.github/workflows/build.yml`, `Scripts/build-ipa.sh`) from `project.yml` (XcodeGen) and you sideload it.

## Folders (`eLibrary/`)

| Folder | What lives there |
| --- | --- |
| `App/` | `eLibraryApp.swift` (entry point; creates the shared stores; scans the library and picks the fastest server at launch), `Theme.swift` (colors, `glass()` helper, button styles) |
| `Core/` | Everything that isn't a screen. One class per job, each an `ObservableObject` injected as an environment object |
| `Views/` | The three tabs (`LibraryView`, `DiscoverView`, `SettingsView`), their sheets, and shared pieces in `Components.swift` |
| `Reader/` | The reader: `ReaderScreen` (UI), `ReaderModel` (page numbers, scrubber, progress), `ReaderPrefs` (all appearance settings), `FormatSheet` (the Aa editor) |
| `Reader/Engine/` | Our own page engine (below) |
| `Comics/` | The comic reader from PanelSnap: panel detection, Panel Zoom, vertical scroll, Space Saver (below) |
| `Browser/` | The ad-free browser from PanelSnap (compass button on Discover; home is GetComics) |
| `Resources/` | Assets and `domains.json` (the Z-Library mirror list) |

## Core classes, one line each

- `Account` : Z-Library sign-in, search filters, server choice and speed test. `keepFastest(maxAge:)` re-tests all servers at launch, on returning to the app (10 min), every 15 min, after any failover and after a slow answer. `ZAPI.send` fails over on timeouts (12 s), 5xx, 429 and non-JSON answers.
- `ZAPI` : the Z-Library app API client (mirror failover, login, search, download links). Only `Account`, `Downloads`, `DiscoverStore` and a few views call it.
- `LibraryStore` : the books on the shelf, covers, progress, and where files are stored (default folder or a user-picked one).
- `Downloads` : Z-Library downloads into the library (optionally converted first; a network failure fails over to another server and retries once).
- `Converter` : on-device format conversion (EPUB→PDF/TXT, PDF→EPUB/CBZ/TXT, TXT→EPUB/PDF, FB2→EPUB/PDF/TXT, comics→CBZ/PDF). Picked from the Format chip on a book's page.
- `Readest` : Readest cloud sign-in, library listing and downloads (a second source of books).
- `DiscoverStore` : remembers Discover shelves and the last search, merges new books in; also `CoverCache`.
- `FontStore` : Google Fonts search/install and the CSS font declarations handed to the reader.
- `FilePicker` : the one UIKit document picker that works when sideloaded. **Never use SwiftUI `fileImporter`.**
- `ReadiumEnv` : shared Readium objects (asset retriever, publication opener).

## Conventions

- Screens read state from environment objects; they hold only view state (`@State`) themselves.
- Settings screens use `card(title) { … }` and `row(label, value)` in `SettingsView`.
- Controls that must be tappable never go in the top-right corner (the Duo's camera). Use the leading side or the bottom.
- Reader preferences are optional values: `nil` means "use the book's own formatting".
- Name clashes to qualify: `ReadiumShared.Link` vs `SwiftUI.Link`, `PDFKit.PDFDocument`, `ReadiumNavigator.Theme`.
- Nothing here is compiled by Claude's workspace; the GitHub Actions build is the compiler. Paste build errors back to fix them.

## The reader engine (`Reader/Engine/`)

Readium is used only to open books (parse, table of contents, positions). Pages are drawn by us:

- `PageSource` : the protocol every book type implements: "how many pages in this section, give me a picture of page N, where is this locator".
- `EPUBSource` : lays each chapter out in a hidden web view as CSS columns exactly one screen wide (`EPUBStyle` builds the CSS from `ReaderPrefs`), scrolls to page N and photographs it. Files are served to the web view by `EBSchemeHandler` as `eb://book/...`.
- `FlatSource` : PDFs (PDFKit) and comics (CBZ images); one section, every page already a picture.
- `PagedReaderViewController` : shows page pictures in a `UIPageViewController` (Apple's page curl, or a slide), prefetches neighbours, and owns the gestures (edge taps, centre tap for menus, pinch for text size, left-edge swipe for brightness).
- `ReaderSurface` : base class of both reading views. Holds the delegate (`ReaderSurfaceDelegate`), the pinch and brightness gestures, and `follow(_:)` for links (`BookLink`: inside the book or outside it).
- `ScrollReaderViewController` : the continuous-scroll mode (EPUB only). One chapter in a visible web view; pull past the end or top to change chapter. Text selection works here.
- `EPUBSource` keeps a small pool (3) of web views so neighbouring chapters stay laid out and prefetch never reloads one. Page N is shown with a CSS `translateX` (never `scrollLeft`, which clamps on the last page). While photographing a page it also records where each link is, so a tap is a rectangle lookup (`link(at:on:)`).
- `ReaderModel` is the delegate: it turns settled pages into Readium locators, saves progress, and drives the scrubber.

- Long press asks `PageSource.word(at:on:)` for the word under the finger (EPUB: `caretRangeFromPoint` in the hidden web view) and shows iOS's dictionary (`DictionaryView`). Scroll mode has real text selection, so iOS's own Look Up works there.
- `ReaderModel.search` reads each chapter's HTML off the main thread, strips it to text and turns each match into a locator (chapter + progression); PDFs use PDFKit's `findString`. Results, bookmarks (`PageMark` on `LocalBook`) and contents share `ReaderIndexSheet`.
- Time left: `ReaderModel` learns seconds per position from steady forward turns (shared by all books), adds capped reading time to `LocalBook.readSeconds`, and stores `secondsLeft` for the Library cards.

Not supported by this engine: highlights and notes on paged text (pages are pictures; selection only exists in scroll mode), and the Readium-bundled dyslexia fonts (install Atkinson Hyperlegible or Lexend from Fonts instead).

## Look and controls

`App/Theme.swift` holds the shared sizes, so every screen matches: `controlHeight` 44 (buttons, fields, round icon buttons, following Apple's minimum touch target), `smallControlHeight` 34 (pills inside rows), `tileRadius` 16, `cardRadius` 20, `panelRadius` 28 (reader glass panels). Use `PrimaryButtonStyle` / `SecondaryButtonStyle` (capsules), `GlassIconButton`, `SearchField`, `FieldIconButton`, `.fieldStyle()` and `SheetHeader` (close on the leading side) instead of one-off sizes. Nothing tappable in the top-right corner.

## Simulator UI test
`.github/workflows/uitest.yml` (run by hand, optional input `only` = one test) builds for the simulator, opens `Scripts/make-test-epub.py`'s book, drives `Tests/UI/ReaderUITests.swift` and publishes screenshots to the `ci-report` branch under `<branch>/ui/`. The app flag `-freshReaderPrefs` makes it start from default settings at page 1.

## Comics (`Comics/`, ported from PanelSnap)

Comics (`cbz`, `cbr`, `cb7`, and any PDF marked "Read as Comic") sit on the same shelf as books; `LocalBook.isComic` decides
which reader opens. `RootView` shows `ComicReaderScreen` for them.

- `ComicFiles.swift` : `ComicSource` (one picture per page), `ComicOpener` (sniffs the real file type), names from the file
  name and ComicInfo.xml (`ComicIdentity`), and `ComicArrival` (title, writer, cover, page count when a comic is added).
- `MiniZip.swift` : our own small ZIP reader/writer. Readium owns the ZIPFoundation package name, so PanelSnap's can't come along.
- `ComicSources.swift`, `RarComicSource.swift`, `SevenZipComicSource.swift` : CBZ / PDF, CBR (Unrar package), CB7 (SevenZip package).
  If those two packages ever fail to build, `Scripts/build-ipa.sh` retries without them (CBR/CB7 then show an error).
- `MLPanelDetector.swift` + `OrderModel.swift` : Inkwell's YOLO panel detector (Core ML, `Resources/InkwellPanels.mlmodel`) and
  reading-order trees (`InkwellOrder.json`). `PanelCache` saves results per book id.
- `ComicReaderModel` : current page image, its panels (0...1 coordinates) and `panelIndex` (-1 = whole page); prefetches neighbours.
- `ComicReaderScreen` : the UI (same glass close/title and bottom panel as the book reader). `PanelCanvas` flies the camera to
  a panel; `ZoomLayer` holds pinch/pan (window-level UIKit recognisers); `VerticalComicReader` is the continuous scroll mode.
- `ComicCompressor` / `ComicOptimizer` : Space Saver. Rewrites a comic as a CBZ of HEIC pages sized for the screen, biggest
  first, one at a time, never while it is open. Browser downloads are shrunk before they are added (`LibraryStore.addDownload`).
- Per-comic choices live on `LocalBook` (`snapPanels`, `verticalScroll`, `rightToLeft`); Settings → Comics holds the defaults.
