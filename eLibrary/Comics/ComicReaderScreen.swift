import SwiftUI
import UIKit

/// Opens a comic (the cover stays up while it opens), then shows the comic reader.
/// The reader itself is PanelSnap's, dressed in eLibrary's look: the same glass close button and title at the top left,
/// the same glass panel with a page bar at the bottom, and nothing at all over the page while you read.
struct ComicReaderScreen: View {
    let book: LocalBook
    let library: LibraryStore
    let close: () -> Void
    @State private var model: ComicReaderModel?
    @State private var failure: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model {
                ComicReaderView(model: model, library: library, close: close)
            } else if let failure {
                VStack(spacing: 14) {
                    EmptyState(icon: "exclamationmark.triangle", title: "Can't open comic", message: failure)
                    Button("Close", action: close).buttonStyle(SecondaryButtonStyle()).frame(maxWidth: 220)
                }
            } else {
                if let img = library.cover(for: book) {
                    Image(uiImage: img).resizable().scaledToFit().opacity(0.45).ignoresSafeArea()
                }
                ProgressView().tint(.white).scaleEffect(1.3)
            }
        }
        .preferredColorScheme(.dark)
        .task { await open() }
    }

    private func open() async {
        library.openID = book.id
        let url = library.fileURL(for: book)
        let name = url.lastPathComponent
        let result = await Task.detached(priority: .userInitiated) { () -> Result<(ComicSource, Bool), Error> in
            do {
                let s = try ComicOpener.open(url: url)
                return .success((s, ComicIdentity.make(fileName: name, source: s).rtl))
            } catch { return .failure(error) }
        }.value
        switch result {
        case .success(let (source, rtl)):
            let snap = book.snapPanels ?? (UserDefaults.standard.object(forKey: "comicSnapPanels") as? Bool ?? true)
            model = ComicReaderModel(book: book, source: source, rtl: book.rightToLeft ?? rtl, snap: snap)
        case .failure(let e):
            failure = e.localizedDescription
        }
    }
}

struct ComicReaderView: View {
    @ObservedObject var model: ComicReaderModel
    @ObservedObject var library: LibraryStore
    let close: () -> Void

    @State private var chrome = true
    @State private var zoom = ZoomState()          // not observed here: zooming redraws the page only
    @State private var lastTap: (time: Date, point: CGPoint)?
    @State private var pendingTap: Task<Void, Never>?
    @State private var scrub: Double = 0
    @State private var scrubbing = false
    @State private var hideTask: Task<Void, Never>?
    @State private var started = false
    @State private var scrollTarget: Int?
    @Environment(\.scenePhase) private var scenePhase
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    // This comic's own reading choices (the Settings value is only the starting point for a comic that has none yet).
    private var current: LocalBook { library.books.first { $0.id == model.book.id } ?? model.book }
    private var vertical: Bool { current.verticalScroll ?? false }
    private var snap: Bool { current.snapPanels ?? (UserDefaults.standard.object(forKey: "comicSnapPanels") as? Bool ?? true) }

    var body: some View {
        ZStack {
            GeometryReader { geo in stage(size: geo.size) }.ignoresSafeArea()
            if chrome {
                // The Duo's side bar shrinks the safe area, but the page runs edge to edge, so the controls do too.
                controls.ignoresSafeArea(.container, edges: .horizontal).transition(.opacity)
            }
            if model.reachedEnd { endCard.transition(.scale(scale: 0.95).combined(with: .opacity)) }
        }
        .animation(.easeInOut(duration: 0.2), value: chrome)
        .animation(.snappy, value: model.reachedEnd)
        .statusBarHidden(!chrome)
        .persistentSystemOverlays(chrome ? .automatic : .hidden)
        .onAppear {
            if !started { started = true; model.start() }
            UIApplication.shared.isIdleTimerDisabled = true
            haptic.prepare()
            syncSlider()
            scheduleHide()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            saveProgress()
            model.finish()
            if library.openID == model.book.id { library.openID = nil }
        }
        .onChange(of: model.panelIndex) { _, _ in
            haptic.impactOccurred(intensity: 0.5)
            saveProgress()
            if !zoom.converting { zoom.reset() }
        }
        .onChange(of: model.pageIndex) { _, p in
            if !scrubbing { scrub = Double(p) }
            saveProgress()
            zoom.reset()
        }
        .onChange(of: chrome) { _, shown in if shown { syncSlider() } }
        .onChange(of: scenePhase) { _, phase in if phase == .active { syncSlider() } }
        .onChange(of: vertical) { _, on in if on { chrome = false } else { model.reloadCurrent() } }
        .onChange(of: snap) { _, s in model.updateSettings(snap: s) }
    }

    // MARK: The page

    private func stage(size: CGSize) -> some View {
        ZStack {
            Color.black
            if vertical {
                VerticalComicReader(model: model, size: size, scrollTarget: $scrollTarget, onTap: { toggleChrome() })
            } else if let img = model.image {
                ZoomedContent(zoom: zoom) {
                    PanelCanvas(image: img, panels: model.panels, panelIndex: model.panelIndex, size: size,
                                fill: 0.96, animated: !zoom.converting)
                        .id(model.pageIndex)
                        .transition(.opacity)
                        .animation(.easeInOut(duration: 0.3), value: model.pageIndex)
                }
            } else if model.isLoading {
                ProgressView().tint(.white).scaleEffect(1.3)
            }

            if let err = model.loadError {
                Text(err).font(.footnote).foregroundStyle(.white)
                    .padding(.horizontal, 16).frame(height: 40).glass(Capsule())
            }

            if !vertical {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { handleTap(at: $0.location, size: size) })
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 24).onEnded { v in
                            // Zoomed in, or just pinched: the drag belongs to the zoom, so it must not turn the page.
                            if zoom.isZoomed || Date().timeIntervalSince(zoom.lastPinch) < 0.45 { return }
                            handleDrag(v.translation)
                        }
                    )
                ZoomGestures(zoom: zoom, enabled: !scrubbing && !model.reachedEnd,
                             blockedBottom: chrome ? 170 : 0,
                             panelFocused: model.panelIndex >= 0,
                             onFlick: { handleDrag($0) },
                             onPinchedOut: { model.showOverview() },
                             onZoomedOut: { model.forgetPlace() },
                             onLeavePanel: { leavePanel(size: size) },
                             onEdgeSwipe: { swipedLeft in
                                 hideChrome()
                                 model.step(forward: model.rtl ? !swipedLeft : swipedLeft)
                             })
                    .allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: size.height)
        .animation(.easeOut(duration: 0.28), value: model.image == nil)
        .clipped()
    }

    // MARK: Gestures

    /// Edges turn the page (or step panels when you're on one); a tap on a panel flies to it; anywhere else shows or
    /// hides the controls. Double-tap zooms. The edges answer straight away; only the middle waits for a second tap.
    private func handleTap(at point: CGPoint, size: CGSize) {
        let f = point.x / max(size.width, 1)
        let edge: CGFloat = model.panelIndex < 0 ? 0.10 : 0.25    // whole page: slim edges so panels near them stay tappable
        if f < edge { hideChrome(); model.step(forward: model.rtl); return }
        if f > 1 - edge { hideChrome(); model.step(forward: !model.rtl); return }
        if chrome {
            pendingTap?.cancel()
            lastTap = (Date(), point)
            hideChrome()
            return
        }
        if let last = lastTap, Date().timeIntervalSince(last.time) < 0.3, hypot(point.x - last.point.x, point.y - last.point.y) < 60 {
            pendingTap?.cancel()
            lastTap = nil
            doubleTap(at: point, size: size)
            return
        }
        lastTap = (Date(), point)
        pendingTap?.cancel()
        pendingTap = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            lastTap = nil
            middleTap(at: point, size: size)
        }
    }

    private func middleTap(at point: CGPoint, size: CGSize) {
        if let img = model.image {
            // Undo any zoom so the tap lands on the panel that is really under the finger.
            let z = max(zoom.zoom, 0.01)
            let base = CGPoint(x: size.width / 2 + (point.x - size.width / 2 - zoom.offset.width) / z,
                               y: size.height / 2 + (point.y - size.height / 2 - zoom.offset.height) / z)
            if let hit = PanelCanvas.panel(at: base, image: img, panels: model.panels, panelIndex: model.panelIndex, size: size, fill: 0.96) {
                withAnimation(.spring(response: 0.46, dampingFraction: 0.9)) {
                    zoom.set(zoom: 1, offset: .zero)
                    if hit != model.panelIndex { model.focus(panel: hit) } else { model.showOverview() }
                }
                return
            }
        }
        if zoom.isZoomed { return }
        toggleChrome()
    }

    /// Pinching on a focused panel: show the whole page, keeping exactly what is on screen, so it can be explored.
    private func leavePanel(size: CGSize) {
        guard model.panelIndex >= 0, let img = model.image else { return }
        let cam = PanelCanvas.camera(image: img, panels: model.panels, panelIndex: model.panelIndex, size: size, fill: 0.96)
        let z = zoom.zoom
        zoom.converting = true
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            model.showOverview(keepingPlace: true)
            zoom.set(zoom: z * cam.zoom, offset: CGSize(width: z * cam.dx + zoom.offset.width, height: z * cam.dy + zoom.offset.height))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { zoom.converting = false }
    }

    private func doubleTap(at point: CGPoint, size: CGSize) {
        if zoom.isZoomed { zoom.reset(); return }
        let z: CGFloat = 2.5
        let off = CGSize(width: (point.x - size.width / 2) * (1 - z), height: (point.y - size.height / 2) * (1 - z))
        hideChrome()
        withAnimation(.easeOut(duration: 0.25)) { zoom.set(zoom: z, offset: zoom.clamp(off, zoom: z, size: size)) }
    }

    /// Swipe sideways to go on (a page on a whole page, a panel on a panel); swipe down for the controls.
    private func handleDrag(_ t: CGSize) {
        if abs(t.width) > 50 && abs(t.width) > abs(t.height) * 1.3 {
            let swipedLeft = t.width < 0
            hideChrome()
            model.step(forward: model.rtl ? !swipedLeft : swipedLeft)
        } else if t.height > 90 && abs(t.width) < 70 {
            chrome = true
            scheduleHide()
        }
    }

    private func toggleChrome() {
        chrome.toggle()
        if chrome { scheduleHide() }
    }

    private func hideChrome() { if chrome { chrome = false } }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled || scrubbing { return }
            chrome = false
        }
    }

    private func syncSlider() { scrubbing = false; scrub = Double(model.pageIndex) }

    private func saveProgress() {
        library.saveComicProgress(model.book.id, page: model.pageIndex, panel: model.panelIndex,
                                  pageCount: model.pageCount, finished: model.reachedEnd)
    }

    private func leave() {
        saveProgress()
        model.finish()
        close()
    }

    // MARK: Controls (same pieces as the book reader)

    private var controls: some View {
        ZStack {
            VStack {
                HStack(spacing: 10) {
                    GlassIconButton(icon: "xmark") { leave() }
                    Text(model.book.title)
                        .font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                        .padding(.horizontal, 14).frame(height: 36).glass(Capsule())
                        .frame(maxWidth: 260, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 26).padding(.trailing, 70)    // the Duo's camera sits in the top-right corner
                Spacer()
            }
            .padding(.top, 20)

            VStack {
                Spacer()
                bottomPanel
            }
            .padding(.horizontal, 14).padding(.bottom, 10)
        }
    }

    private var bottomPanel: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(panelLabel).font(.footnote.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                Spacer(minLength: 12)
                Text("Page \(Int(scrub) + 1) of \(model.pageCount)")
                    .font(.footnote.monospacedDigit().weight(.semibold)).foregroundStyle(Theme.accent)
            }
            if model.pageCount > 1 {
                ComicScrubber(value: $scrub, pageCount: model.pageCount,
                              thumbnail: { await model.thumbnail(page: $0) },
                              onActive: { active in
                                  scrubbing = active
                                  if active { hideTask?.cancel() } else { scheduleHide() }
                              },
                              onJump: { page in
                                  if vertical { scrollTarget = page; model.setVisiblePage(page) } else { model.jump(toPage: page) }
                              })
            }
            HStack(spacing: 8) {
                if !vertical && !model.panels.isEmpty {
                    barButton(model.panelIndex < 0 ? "viewfinder" : "rectangle.expand.vertical",
                              model.panelIndex < 0 ? "Zoom to panels" : "Whole page") { model.toggleOverview(); scheduleHide() }
                }
                readingMenu
                Spacer(minLength: 0)
                Text("\(Int(Double(Int(scrub) + 1) / Double(max(model.pageCount, 1)) * 100))%")
                    .font(.footnote.monospacedDigit().weight(.semibold)).foregroundStyle(Theme.text2)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .glass(RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous))
    }

    private var panelLabel: String {
        if vertical { return "Vertical scroll" }
        if model.panelIndex >= 0 && !model.panels.isEmpty { return "Panel \(model.panelIndex + 1) of \(model.panels.count)" }
        return snap ? "Whole page" : "Page view"
    }

    /// The three ways to read, in one small menu.
    private var readingMenu: some View {
        Menu {
            Toggle(isOn: Binding(get: { snap }, set: { library.setComicReading(model.book.id, snap: $0) })) {
                Label("Panel Zoom", systemImage: "rectangle.split.2x2")
            }
            .disabled(vertical)
            Toggle(isOn: Binding(get: { vertical }, set: { library.setComicReading(model.book.id, vertical: $0) })) {
                Label("Vertical Scroll", systemImage: "arrow.up.and.down.text.horizontal")
            }
            Toggle(isOn: Binding(get: { model.rtl }, set: { library.setComicReading(model.book.id, rtl: $0); model.setRightToLeft($0) })) {
                Label("Right to Left (Manga)", systemImage: "arrow.left")
            }
            Divider()
            Button { model.reachedEnd = true; leave() } label: { Label("Mark as Finished", systemImage: "checkmark.circle") }
        } label: {
            Image(systemName: "slider.horizontal.3").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 44, height: 40).background(Color.white.opacity(0.10), in: Capsule()).contentShape(Capsule())
        }
        .accessibilityLabel("Reading options")
    }

    private func barButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 44, height: 40).background(Color.white.opacity(0.10), in: Capsule()).contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var endCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.seal.fill").font(.system(size: 40)).foregroundStyle(Theme.accent)
            Text("The End").font(.title3.weight(.bold)).foregroundStyle(.white)
            Text(model.book.title).font(.subheadline).foregroundStyle(Theme.text2).lineLimit(2).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Keep Reading") { model.reachedEnd = false }.buttonStyle(SecondaryButtonStyle())
                Button("Done") { leave() }.buttonStyle(PrimaryButtonStyle())
            }
            .padding(.top, 4)
        }
        .padding(22)
        .frame(maxWidth: 340)
        .glass(RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous))
        .padding(30)
    }
}

/// The comic page bar: the knob follows your finger, a small picture of the page under it floats above, and the
/// reader goes there when you let go. A plain drag rather than the system slider, so hiding controls can't swallow the end.
struct ComicScrubber: View {
    @Binding var value: Double
    var pageCount: Int
    var thumbnail: (Int) async -> UIImage?
    var onActive: (Bool) -> Void
    var onJump: (Int) -> Void

    @State private var dragging = false
    private let tick = UISelectionFeedbackGenerator()
    private var maxValue: Double { Double(max(1, pageCount - 1)) }

    var body: some View {
        GeometryReader { g in
            let knob: CGFloat = 22
            let span = max(1, g.size.width - knob)
            let fraction = CGFloat(min(max(value / maxValue, 0), 1))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.2)).frame(height: 4)
                Capsule().fill(Theme.accent).frame(width: knob / 2 + span * fraction, height: 4)
                Circle().fill(Color.white)
                    .frame(width: dragging ? knob + 6 : knob, height: dragging ? knob + 6 : knob)
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    .offset(x: span * fraction - (dragging ? 3 : 0))
                    .animation(.easeOut(duration: 0.12), value: dragging)
            }
            .frame(width: g.size.width, height: g.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if !dragging { dragging = true; onActive(true); tick.prepare() }
                        let f = min(max(Double((drag.location.x - knob / 2) / span), 0), 1)
                        let page = (f * maxValue).rounded()
                        if page != value { value = page; tick.selectionChanged() }
                    }
                    .onEnded { _ in
                        dragging = false
                        onJump(Int(value))
                        onActive(false)
                    }
            )
            .overlay(alignment: .topLeading) {
                if dragging {
                    let w: CGFloat = 128
                    ComicScrubPreview(page: Int(value), total: pageCount, load: thumbnail)
                        .frame(width: w)
                        .offset(x: min(max(knob / 2 + span * fraction - w / 2, 0), max(0, g.size.width - w)), y: -236)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
        }
        .frame(height: 30)
        .accessibilityElement()
        .accessibilityLabel("Page")
        .accessibilityValue("\(Int(value) + 1) of \(pageCount)")
        .accessibilityAdjustableAction { direction in
            let page = min(max(value + (direction == .increment ? 1 : -1), 0), maxValue)
            value = page
            onJump(Int(page))
        }
        .onDisappear { if dragging { onJump(Int(value)); onActive(false); dragging = false } }
    }
}

/// The floating picture of the page under your finger. The last picture stays until the next is ready, so it never flashes.
private struct ComicScrubPreview: View {
    let page: Int
    let total: Int
    let load: (Int) async -> UIImage?
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Color.black.opacity(0.4)
                if let image { Image(uiImage: image).resizable().scaledToFit() }
            }
            .frame(width: 108, height: 162)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            Text("Page \(page + 1)").font(.subheadline.weight(.bold)).foregroundStyle(.white)
        }
        .padding(10)
        .glass(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .task(id: page) {
            try? await Task.sleep(nanoseconds: 50_000_000)       // skip pages you are only passing over
            if Task.isCancelled { return }
            if let img = await load(page), !Task.isCancelled { image = img }
        }
    }
}
