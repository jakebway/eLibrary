import SwiftUI

/// The Aa sheet: themes and brightness, fonts and size, spacing and layout. Changes show on the page behind it straight away.
struct FormatSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: ReaderModel
    @EnvironmentObject var fonts: FontStore
    @State private var tab: Tab = .theme
    @State private var showFonts = false
    @State private var brightness = Double(UIScreen.main.brightness)

    enum Tab: String, CaseIterable, Identifiable { case theme = "Theme", font = "Font", layout = "Layout"; var id: String { rawValue } }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                SheetHeader(title: "Appearance", close: { dismiss() })
                Picker("Section", selection: $tab) { ForEach(Tab.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented)
            }
            .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    switch tab {
                    case .theme: themeTab
                    case .font: fontTab
                    case .layout: layoutTab
                    }
                    Button { model.prefs.resetText(); model.applyPrefs() } label: {
                        Label("Reset text to the book's own formatting", systemImage: "arrow.counterclockwise")
                            .font(.footnote.weight(.semibold)).foregroundStyle(model.prefs.overridesBook || model.prefs.margins != 1 ? Theme.accent : Theme.text3)
                    }
                    .buttonStyle(.plain)
                    .disabled(!(model.prefs.overridesBook || model.prefs.margins != 1 || model.prefs.columns != nil))
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 24).padding(.top, 6).padding(.bottom, 30)
            }
            .scrollIndicators(.hidden)
        }
        .tint(Theme.accent)
        .onChange(of: model.prefs) { _, _ in model.applyPrefs() }
        .sheet(isPresented: $showFonts) {
            FontsView().environmentObject(fonts).presentationDetents([.large]).presentationBackground(Theme.bg)
        }
    }

    // MARK: Theme

    private var themeTab: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) {
                ForEach(ReaderPrefs.Look.allCases) { l in
                    Button { model.prefs.look = l } label: {
                        VStack(spacing: 6) {
                            Text("Aa").font(.system(size: 22, weight: .semibold, design: .serif)).foregroundStyle(Color(l.fg))
                                .frame(maxWidth: .infinity, minHeight: 64)
                                .background(Color(l.bg), in: RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous).stroke(model.prefs.look == l ? Theme.accent : Theme.line, lineWidth: model.prefs.look == l ? 2.5 : 1))
                            Text(l.name).font(.caption).foregroundStyle(Theme.text2)
                        }
                    }.buttonStyle(.plain)
                }
            }
            labeled("Brightness", value: "\(Int(brightness * 100))%") {
                HStack(spacing: 12) {
                    Image(systemName: "sun.min").foregroundStyle(Theme.text2)
                    Slider(value: $brightness, in: 0.02...1).onChange(of: brightness) { _, v in UIScreen.main.brightness = CGFloat(v) }
                    Image(systemName: "sun.max.fill").foregroundStyle(.white)
                }
            }
            segmented("Page turn", selection: Binding(get: { model.prefs.pageTurn }, set: { model.prefs.turn = $0 }),
                      options: ReaderPrefs.Turn.allCases.map { ($0, $0.rawValue) })
            segmented("Columns", selection: Binding(get: { model.prefs.columns ?? .auto }, set: { model.prefs.columns = $0 == .auto ? nil : $0 }),
                      options: [(.auto, "Auto"), (.one, "One"), (.two, "Two")])
            Text("Two columns only show when the screen is wide enough, such as unfolded or in landscape.").font(.caption).foregroundStyle(Theme.text3)
        }
    }

    // MARK: Font

    private var fontTab: some View {
        VStack(alignment: .leading, spacing: 22) {
            labeled("Text size", value: "\(Int(model.prefs.fontSize * 100))%") {
                HStack(spacing: 14) {
                    Button { model.prefs.fontSize = max(0.5, (model.prefs.fontSize - 0.05).rounded(toPlaces: 2)) } label: {
                        Text("A").font(.system(size: 15, weight: .semibold)).frame(width: 44, height: 40).background(Theme.cardHi, in: Capsule())
                    }.buttonStyle(.plain)
                    Slider(value: $model.prefs.fontSize, in: 0.5...3.0, step: 0.05)
                    Button { model.prefs.fontSize = min(3.0, (model.prefs.fontSize + 0.05).rounded(toPlaces: 2)) } label: {
                        Text("A").font(.system(size: 24, weight: .semibold)).frame(width: 44, height: 40).background(Theme.cardHi, in: Capsule())
                    }.buttonStyle(.plain)
                }
            }
            optionalSlider("Boldness", $model.prefs.weight, 0.5...2.0, step: 0.1, fallback: ReaderPrefs.defaultWeight) { String(format: "%.1f×", $0) }

            VStack(alignment: .leading, spacing: 10) {
                Text("Typeface").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                VStack(spacing: 0) {
                    ForEach(fontChoices, id: \.self) { name in
                        Button { model.prefs.font = name } label: {
                            HStack {
                                Text(name == "Original" ? "Book's own font" : name)
                                    .font(name == "Original" ? .body : .custom(name, size: 19)).foregroundStyle(.white)
                                Spacer()
                                if fonts.isInstalled(name) { Text("Installed").font(.caption2).foregroundStyle(Theme.text3) }
                                if model.prefs.font == name { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                            }
                            .padding(.vertical, 12).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Divider().overlay(Theme.line)
                    }
                }
                Button { showFonts = true } label: { Label("Find and install more fonts", systemImage: "arrow.down.circle") }
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
    }

    private var fontChoices: [String] { ReaderPrefs.builtInFonts + fonts.installed.map(\.family) }

    // MARK: Layout

    private var layoutTab: some View {
        VStack(alignment: .leading, spacing: 22) {
            optionalSlider("Line spacing", $model.prefs.line, 1.0...2.0, step: 0.05, fallback: ReaderPrefs.defaultLine) { String(format: "%.2f", $0) }
            optionalSlider("Paragraph spacing", $model.prefs.paragraphSpacing, 0...2.0, step: 0.1, fallback: ReaderPrefs.defaultParagraphSpacing) { String(format: "%.1f", $0) }
            optionalSlider("First-line indent", $model.prefs.paragraphIndent, 0...3.0, step: 0.1, fallback: 0) { String(format: "%.1f", $0) }
            optionalSlider("Word spacing", $model.prefs.wordSpacing, 0...1.0, step: 0.05, fallback: 0) { String(format: "%.2f", $0) }
            optionalSlider("Letter spacing", $model.prefs.letterSpacing, 0...1.0, step: 0.02, fallback: 0) { String(format: "%.2f", $0) }
            labeled("Page margins", value: String(format: "%.1f×", model.prefs.margins)) {
                fineSlider($model.prefs.margins, 0...4, step: 0.1)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Alignment").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                Picker("Alignment", selection: Binding(get: { model.prefs.align?.rawValue ?? "book" }, set: { model.prefs.align = ReaderPrefs.Align(rawValue: $0) })) {
                    Text("Book").tag("book"); Text("Left").tag("start"); Text("Justified").tag("justify"); Text("Centre").tag("center")
                }.pickerStyle(.segmented)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Hyphenation").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                Picker("Hyphenation", selection: Binding(get: { model.prefs.hyphens == nil ? "book" : (model.prefs.hyphens! ? "on" : "off") },
                                                         set: { model.prefs.hyphens = $0 == "book" ? nil : $0 == "on" })) {
                    Text("Book").tag("book"); Text("On").tag("on"); Text("Off").tag("off")
                }.pickerStyle(.segmented)
            }
        }
    }

    // MARK: Building blocks

    private func labeled<C: View>(_ title: String, value: String? = nil, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.white); Spacer(); if let value { Text(value).font(.subheadline.monospacedDigit()).foregroundStyle(Theme.text2) } }
            content()
        }
    }

    /// A slider for a setting that starts as "the book's own". Moving it takes over; the arrow puts it back.
    private func optionalSlider(_ title: String, _ value: Binding<Double?>, _ range: ClosedRange<Double>, step: Double,
                                fallback: Double, format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                Spacer()
                Text(value.wrappedValue.map(format) ?? "Book's own").font(.subheadline.monospacedDigit()).foregroundStyle(value.wrappedValue == nil ? Theme.text3 : Theme.accent)
                if value.wrappedValue != nil {
                    Button { value.wrappedValue = nil } label: { Image(systemName: "arrow.uturn.backward.circle.fill").foregroundStyle(Theme.text2) }.buttonStyle(.plain)
                }
            }
            fineSlider(Binding(get: { value.wrappedValue ?? fallback }, set: { value.wrappedValue = $0 }), range, step: step)
                .opacity(value.wrappedValue == nil ? 0.55 : 1)
        }
    }

    /// A slider with a minus and a plus at its ends for fine tuning, one step at a time.
    private func fineSlider(_ value: Binding<Double>, _ range: ClosedRange<Double>, step: Double) -> some View {
        func nudge(_ d: Double) {
            let v = (value.wrappedValue + d).rounded(toPlaces: 3)
            value.wrappedValue = min(range.upperBound, max(range.lowerBound, v))
        }
        return HStack(spacing: 12) {
            Button { nudge(-step) } label: {
                Image(systemName: "minus").font(.system(size: 14, weight: .bold)).frame(width: 40, height: 36).background(Theme.cardHi, in: Capsule())
            }.buttonStyle(.plain).accessibilityLabel("Decrease")
            Slider(value: value, in: range, step: step)
            Button { nudge(step) } label: {
                Image(systemName: "plus").font(.system(size: 14, weight: .bold)).frame(width: 40, height: 36).background(Theme.cardHi, in: Capsule())
            }.buttonStyle(.plain).accessibilityLabel("Increase")
        }
    }

    private func segmented<T: Hashable>(_ title: String, selection: Binding<T>, options: [(T, String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
            Picker(title, selection: selection) { ForEach(options, id: \.1) { Text($0.1).tag($0.0) } }.pickerStyle(.segmented)
        }
    }
}

private extension Double {
    func rounded(toPlaces p: Int) -> Double { let m = pow(10.0, Double(p)); return (self * m).rounded() / m }
}
