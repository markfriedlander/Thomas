//
//  LiveSignals.swift
//  Thomas
//
//  Signals and the Diary: the live eye with its curtain open (mockup "Thomas live, behind the curtain",
//  2026-12-17; Mark: "This is what I want!"; named 2026-12-18: "Signals... Thomas is kind of an instrument",
//  and the "Diary", "the coolest part... a diary basically of everything that was seen").
//
//  REAL DATA ONLY (the Developer Tray's rule). Every number and picture here is what the live eye actually used:
//  the two 16 x 16 gray thumbnails it compared, the change score it computed and the line it held it against
//  (`LiveEye.stillBelow`), and the decision it made. Nothing is illustrated or estimated. These are THOMAS'S
//  signals, his check before he asks the eye to look; they are not the eye's sight (that is the heat map, later,
//  and only for an eye that can show it).
//
//  The grid over the viewfinder lies on the whole picture as Apple places it on screen
//  (`Lens.pictureRectInPreview`), mirrored when the preview is (the front camera), so each glowing square is over
//  the part of the picture that changed.
//

import SwiftUI
import UniformTypeIdentifiers

// ==== LEGO START: 46 Signals And The Diary (The Live Eye, Curtain Open) ====

/// A 16 x 16 gray thumbnail (`LiveEye.thumbnail`) as an image, square by square, with no smoothing: exactly what
/// Thomas compares.
func liveThumbnailImage(_ bytes: [UInt8]) -> Image? {
    let side = 16
    guard bytes.count == side * side,
          let provider = CGDataProvider(data: Data(bytes) as CFData),
          let cg = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side,
                           space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { return nil }
    return Image(decorative: cg, scale: 1).interpolation(.none)
}

/// The squares that changed, glowing over the viewfinder. Each square's own change on the same terms as the
/// score (`LiveEye.squareChanges`); a square at 60 or more glows fully. Decoration for sight: the card says
/// the same in words, so VoiceOver skips this.
struct SignalsGrid: View {
    let changes: [Double]
    let rect: CGRect
    let mirrored: Bool

    var body: some View {
        Canvas { context, _ in
            guard changes.count == 256, rect.width > 0, rect.height > 0 else { return }
            let w = rect.width / 16, h = rect.height / 16
            for row in 0..<16 {
                for col in 0..<16 {
                    let shownCol = mirrored ? 15 - col : col
                    let cell = CGRect(x: rect.minX + CGFloat(shownCol) * w, y: rect.minY + CGFloat(row) * h,
                                      width: w, height: h)
                    let glow = min(1, changes[row * 16 + col] / 60)
                    if glow > 0.08 {
                        context.fill(Path(cell), with: .color(.orange.opacity(0.55 * glow)))
                    }
                    context.stroke(Path(cell), with: .color(.white.opacity(0.12)), lineWidth: 0.5)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Where a downloaded eye looked during its last look, over the picture: cool blue beside Thomas's orange (his
/// check is not the eye's sight). Each square by its share of the eye's attention to the picture, the brightest
/// being where it looked most (shown relative to that look's most-looked-at square, so a look is readable whatever
/// its overall share). It is the look's frame, not the moving view: it stays put until the next look. VoiceOver
/// skips it; it is the same attention the Developer Tray shows for a shot.
struct SignalsGaze: View {
    let gaze: LiveGaze
    let rect: CGRect
    let mirrored: Bool

    var body: some View {
        Canvas { context, _ in
            guard gaze.rows > 0, gaze.cols > 0, gaze.values.count == gaze.rows * gaze.cols,
                  let top = gaze.values.max(), top > 0, rect.width > 0 else { return }
            let w = rect.width / CGFloat(gaze.cols), h = rect.height / CGFloat(gaze.rows)
            // Only the squares that together hold half the eye's attention to the picture (Mark, 2026-12-18: "the
            // higher scoring boxes... slightly fewer"): the eye's own numbers set the cutoff, so a fixed stare is a
            // handful of boxes and a spread-out look more.
            let sorted = gaze.values.sorted(by: >)
            let half = sorted.reduce(0, +) / 2
            var running: Float = 0, cutoff: Float = top
            for v in sorted { running += v; cutoff = v; if running >= half { break } }
            for row in 0..<gaze.rows {
                for col in 0..<gaze.cols {
                    let raw = gaze.values[row * gaze.cols + col]
                    guard raw >= cutoff else { continue }
                    let v = CGFloat(raw / top)
                    let shownCol = mirrored ? gaze.cols - 1 - col : col
                    let cell = CGRect(x: rect.minX + CGFloat(shownCol) * w, y: rect.minY + CGFloat(row) * h,
                                      width: w, height: h)
                    // Outlines (Mark, 2026-12-18, seen on the phone): the gaze reads as its own layer over the orange.
                    context.stroke(Path(roundedRect: cell.insetBy(dx: 1.5, dy: 1.5), cornerRadius: 3),
                                   with: .color(MapSwitches.gazeColor.opacity(0.35 + 0.65 * v)),
                                   lineWidth: 1 + 2.5 * v)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The live card, above the shutter: the newest words, with the speaker and Signals switches. With Signals on, the
/// same one card also carries Thomas's change check (one card, not two, so the viewfinder and its glowing squares
/// stay in view: Mark, 2026-12-18, "we definitely wanna make sure that people could see the glow"). The words
/// scroll, following the newest as they arrive, once they outgrow the card. In landscape the card keeps to one
/// side, so the viewfinder isn't covered.
struct LiveCard: View {
    let live: LiveEye
    var onOpenDiary: () -> Void
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var landscape: Bool { verticalSizeClass == .compact }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if live.showsSignals {
                MapSwitches(live: live)
                SignalsCheck(live: live, compact: landscape)
            }
            if live.showsWords { words }
            controls
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
        .frame(maxWidth: landscape ? 400 : 600)
        // As light as stays readable over a white scene (Mark, 2026-12-18: "a little bit lighter... let's not
        // sacrifice readability"): white on 62% black over white is about 6:1, on 55% about 4.9:1 (Apple: 4.5:1).
        .background(.black.opacity(live.showsSignals ? 0.62 : 0.55), in: RoundedRectangle(cornerRadius: 14))
        .frame(maxWidth: .infinity, alignment: landscape ? .trailing : .center)
        .padding(.bottom, 10)
    }

    /// With Thomas's own voice on, the sentence being said (in time with the speech); otherwise the whole words.
    private var shown: String {
        if live.speaks, !UIAccessibility.isVoiceOverRunning, let line = live.speakingLine, live.phase != .cooling {
            return line
        }
        return live.words.isEmpty ? (live.phase == .cooling ? "Too hot: paused until it cools" : "Looking…") : live.words
    }

    private var wordsMaxHeight: CGFloat {
        // Landscape: the card has the height of the side it keeps to (walk, 2026-12-18: two lines were too few).
        if landscape { return live.showsSignals ? 130 : 180 }
        return live.showsSignals ? 160 : 190   // portrait has room: a four-line sentence ran past 110 (walk, 2026-12-18)
    }

    /// The words: as they are when they fit, scrolling (to the newest) when they don't.
    private var words: some View {
        let text = Text(shown)
            // A size smaller in landscape, where the card already has the side's full height (walk, 2026-12-18).
            .font(landscape ? .subheadline.weight(.semibold)
                  : live.showsSignals ? .body.weight(.semibold) : .title3.weight(.semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
        return ViewThatFits(in: .vertical) {
            text
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 1).id("start")
                        text
                        Color.clear.frame(height: 1).id("newest")
                    }
                }
                .scrollIndicators(.visible)
                .onAppear { follow(proxy) }
                .onChange(of: shown) { _, _ in follow(proxy) }
            }
        }
        .frame(maxHeight: wordsMaxHeight)
    }

    /// One spoken sentence: show its start, in step with the voice (a long one was cut off at the top, landscape
    /// walk 2026-12-18). The whole words as they stream: follow the newest.
    private func follow(_ proxy: ScrollViewProxy) {
        if live.speaks, !UIAccessibility.isVoiceOverRunning, live.speakingLine != nil {
            proxy.scrollTo("start", anchor: .top)
        } else {
            proxy.scrollTo("newest", anchor: .bottom)
        }
    }

    /// The button row: words and icons, or, when they don't fit across (the largest text sizes: the row pushed
    /// the whole camera screen off its edges, 2026-12-18), the icons alone, bigger. A long press on an icon shows its
    /// name in large type (Apple's large content viewer, made for this); VoiceOver reads the full names either way.
    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            controlRow(iconsOnly: false)
            controlRow(iconsOnly: true)
        }
    }

    private func controlRow(iconsOnly: Bool) -> some View {
        HStack(spacing: 4) {
            Button { live.showsSignals.toggle() } label: {
                control("Signals", live.showsSignals ? "waveform.path.ecg.rectangle.fill" : "waveform.path.ecg.rectangle",
                        on: live.showsSignals, iconsOnly: iconsOnly)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Signals")
            .accessibilityValue(live.showsSignals ? "On" : "Off")
            .accessibilityHint("Shows what Thomas checks before he looks")
            .accessibilityAddTraits(.isToggle)
            .accessibilityShowsLargeContentViewer { Label("Signals", systemImage: "waveform.path.ecg.rectangle") }
            Button { live.showsWords.toggle() } label: {
                control("Text", "text.alignleft", on: live.showsWords, iconsOnly: iconsOnly)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show the words")
            .accessibilityValue(live.showsWords ? "On" : "Off")
            .accessibilityHint("Hide them to see more of the picture; Thomas still speaks")
            .accessibilityAddTraits(.isToggle)
            .accessibilityShowsLargeContentViewer { Label("Text", systemImage: "text.alignleft") }
            if live.showsSignals {
                Button(action: onOpenDiary) {
                    control("Diary", "book.pages", on: true, iconsOnly: iconsOnly)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Diary")
                .accessibilityHint("Every decision Thomas made, newest first")
                .accessibilityShowsLargeContentViewer { Label("Diary", systemImage: "book.pages") }
            }
            Spacer(minLength: 0)
            Button { live.speaks.toggle() } label: {
                Image(systemName: live.speaks ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Speak the words")
            .accessibilityValue(live.speaks ? "On" : "Off")
            .accessibilityAddTraits(.isToggle)
            .accessibilityShowsLargeContentViewer { Label("Speak the words", systemImage: "speaker.wave.2.fill") }
        }
    }

    private func control(_ title: String, _ icon: String, on: Bool, iconsOnly: Bool) -> some View {
        Group {
            if iconsOnly {
                Image(systemName: icon).font(.title3)
            } else {
                Label(title, systemImage: icon).font(.footnote.weight(.semibold))
                    .lineLimit(1).fixedSize()   // one line each: "Sig-nals" wrapped once Text joined the row
            }
        }
        .foregroundStyle(.white.opacity(on ? 1 : 0.6))
        .padding(.horizontal, 6).frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

}

/// Which maps show over the viewfinder, each a switch that is also the colors' key: ● Change (orange, Thomas's own
/// check) and ● Gaze (blue, where a downloaded eye looked; not offered for Apple's eye, which doesn't reveal it).
struct MapSwitches: View {
    let live: LiveEye

    static let changeColor = Color.orange
    static let gazeColor = Color(red: 0.35, green: 0.8, blue: 1)

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { chips; Spacer(minLength: 0) }
            VStack(alignment: .leading, spacing: 4) { chips }   // the largest text sizes
        }
    }

    @ViewBuilder
    private var chips: some View {
            chip("Change", color: Self.changeColor, on: live.showsChange,
                 hint: "Squares that changed since he last spoke, in orange") { live.showsChange.toggle() }
            if case .mlx(let repoID) = Settings.shared.seer {
                // The cost said where it is paid (Mark, 2026-12-18): with SmolVLM2, Gaze doubles a look.
                let slow = repoID.contains("SmolVLM") ? ". With this eye, each look takes about twice as long" : ""
                chip("Gaze", color: Self.gazeColor, on: live.showsGaze,
                     hint: "Where the eye looked as it wrote, in blue" + slow) { live.showsGaze.toggle() }
            }
    }

    private func chip(_ title: String, color: Color, on: Bool, hint: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle().fill(on ? color : .clear)
                    .overlay(Circle().stroke(color, lineWidth: 1.5))
                    .frame(width: 10, height: 10)
                Text(title).font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(on ? 1 : 0.6))
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.white.opacity(on ? 0.16 : 0.06), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityHint(hint)
        .accessibilityAddTraits(.isToggle)
    }
}

/// Thomas's change check, compact: the score and his verdict, the meter against the line, and the two gray
/// squares he compares ("last" and "now": Mark, 2026-12-18).
struct SignalsCheck: View {
    let live: LiveEye
    var compact = false   // landscape: the verdict keeps to one line

    private var score: Double? {
        guard let a = live.nowPrint, let b = live.spokenPrint else { return nil }
        let d = LiveEye.difference(a, b)
        return d.isFinite ? d : nil
    }

    private var verdict: String {
        guard let score else { return "first look: nothing to compare yet" }
        return score < LiveEye.stillBelow ? "under the line: he waits" : "over the line: he looks"
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    /// Side by side; at the accessibility text sizes, stacked (the row pushed the camera screen off its edges,
    /// 2026-12-18): the score and verdict, the meter, then the two gray squares. Normal sizes are unchanged.
    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                check(wraps: true)
                HStack(spacing: 12) {
                    thumbnail(live.spokenPrint, "last")
                    thumbnail(live.nowPrint, "now")
                }
            }
        } else {
            HStack(alignment: .center, spacing: 12) {
                check(wraps: false)
                thumbnail(live.spokenPrint, "last")
                thumbnail(live.nowPrint, "now")
            }
        }
    }

    private func check(wraps: Bool) -> some View {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // No number before there is one: the verdict says why (a thin "–" failed the contrast check).
                    if let score {
                        Text(String(format: "%.1f", score))
                            .font(.title.weight(.bold).monospacedDigit())   // follows the reader's text size (audit)
                            .foregroundStyle(.white)
                    }
                    Text(verdict)
                        .font(.caption).foregroundStyle(.white.opacity(0.85))
                        .lineLimit(wraps ? nil : (compact ? 1 : 2)).minimumScaleFactor(wraps ? 1 : 0.8)
                        .fixedSize(horizontal: false, vertical: wraps || !compact)
                }
                meter
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(score.map {
                "Change \(String(format: "%.1f", $0)) against a line of \(Int(LiveEye.stillBelow)), \(verdict)."
            } ?? verdict)
    }

    /// 0 (still) to 40 (new), the line at 20, a mark at the score (past 40 it sits at the end).
    private var meter: some View {
        VStack(spacing: 2) {
            GeometryReader { geo in
                let w = geo.size.width
                let line = w * LiveEye.stillBelow / 40
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.18)).frame(height: 5)
                    Rectangle().fill(.white).frame(width: 2, height: 12).offset(x: line - 1)
                    if let score {
                        Circle().fill(score < LiveEye.stillBelow ? Color.white : Color.orange)
                            .frame(width: 11, height: 11)
                            .offset(x: min(w, w * score / 40) - 5.5)
                    }
                }
                .frame(height: 12)
            }
            .frame(height: 12)
            Group {
                if typeSize.isAccessibilitySize {   // one above another when they can't share a line
                    VStack(alignment: .leading, spacing: 0) {
                        Text("0 still"); Text("line \(Int(LiveEye.stillBelow))"); Text("40 new")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack {
                        Text("0 still"); Spacer(); Text("line \(Int(LiveEye.stillBelow))"); Spacer(); Text("40 new")
                    }
                }
            }
            .font(.caption2).foregroundStyle(.white.opacity(0.75))
        }
    }

    private func thumbnail(_ bytes: [UInt8]?, _ caption: String) -> some View {
        VStack(spacing: 2) {
            Group {
                if let bytes, let image = liveThumbnailImage(bytes) {
                    image.resizable()
                } else {
                    Rectangle().fill(.white.opacity(0.08))
                }
            }
            .frame(width: 44, height: 44)
            .overlay(Rectangle().stroke(.white.opacity(0.3), lineWidth: 0.5))
            Text(caption).font(.caption2).foregroundStyle(.white.opacity(0.75))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caption == "last" ? "The tiny gray picture from when he last spoke" : "The tiny gray picture of now")
    }
}

/// How a Diary entry reads: a title, short tags with its numbers, and its words.
enum DiaryText {
    static func title(_ e: LiveEye.DiaryEntry) -> String {
        switch e.kind {
        case .liveOn:   return "Live on"
        case .liveOff:  return "Live off"
        case .first:    return "First look"
        case .spoke:    return "Spoke"
        case .skipped:  return e.count == 1 ? "Skipped" : "Skipped \(e.count) times"
        case .heldBack: return "Held back"
        case .problem:  return "Couldn't look"
        case .cooling:  return "Too hot"
        }
    }

    static func tags(_ e: LiveEye.DiaryEntry) -> String {
        var parts: [String] = []
        if let c = e.change, c.isFinite { parts.append("change " + String(format: "%.1f", c)) }
        switch e.kind {
        case .skipped:  parts.append("the view hadn't moved")
        case .heldBack: if let a = e.alike { parts.append("words \(Int((a * 100).rounded()))% alike") }
        default: break
        }
        if let s = e.lookSeconds { parts.append("look " + String(format: "%.1f", s) + " s") }
        if e.heardUpTo != nil { parts.append("cut short: the view moved") }
        return parts.joined(separator: " · ")
    }

    static func detail(_ e: LiveEye.DiaryEntry) -> String {
        switch e.kind {
        case .skipped:  return "The view hadn't moved enough since he last spoke, so Thomas didn't look."
        case .heldBack: return "He looked, and wrote: \(e.words) Too close to what he'd just said, so he stayed quiet."
        case .liveOn:   return "The eye: \(e.eye)."
        case .liveOff:  return ""
        default:        return e.words
        }
    }

    /// The entry's words. Cut short (the view moved on while he spoke): every word is kept, the part heard, then a
    /// scissors (Hal's mark for a cut), then the rest, dimmed (Mark, 2026-12-18).
    static func words(_ e: LiveEye.DiaryEntry) -> Text {
        let all = detail(e)
        guard let heard = e.heardUpTo, e.kind == .spoke || e.kind == .first, heard < e.words.count else {
            return Text(all)
        }
        let chars = Array(e.words)
        let said = Text(verbatim: String(chars[..<heard]))
        let cut = Text(Image(systemName: "scissors"))
            .foregroundStyle(.orange)
            .accessibilityLabel("cut short here, the view moved")
        let rest = Text(verbatim: String(chars[heard...])).foregroundStyle(.secondary)
        // Joined by interpolation: Text + Text is deprecated since iOS 26 (warnings are errors here).
        return Text("\(said) \(cut) \(rest)")
    }

    static func time(_ e: LiveEye.DiaryEntry) -> String {
        let f = Date.FormatStyle(date: .omitted, time: .standard)
        if e.kind == .skipped, e.count > 1 { return e.at.formatted(f) + " to " + e.until.formatted(f) }
        return e.at.formatted(f)
    }
}

/// The whole Diary, newest first. It fills as Thomas keeps looking. A sheet from the Signals card (`standalone`,
/// with its own Done), or a page pushed from the Preferences front.
struct DiaryView: View {
    let live: LiveEye
    var standalone = true
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingStopKeeping = false
    @State private var confirmingClear = false
    @State private var savingFile = false

    var body: some View {
        if standalone {
            NavigationStack {
                list.toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
        } else {
            list
        }
    }

    private var list: some View {
        List {
            Section {
                Toggle("Keep the diary", isOn: Binding(
                    get: { live.keepsDiary },
                    set: { on in if on { live.keepsDiary = true } else { confirmingStopKeeping = true } }))
                    .tint(.green)   // as every switch in Preferences: its white tint hid the knob (Mark, 2026-12-18)
                if !live.diary.isEmpty {
                    // Two buttons, each one thing (Mark, 2026-12-18: offered a file as well, Notes took the file as an
                    // attachment): Share hands over the words only; Save as a file asks where, in Files.
                    ShareLink(item: DiaryExport(entries: live.diary).text, preview: SharePreview("Thomas's diary")) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    Button { savingFile = true } label: {
                        Label("Save as a file", systemImage: "folder")
                    }
                    Button("Clear the diary", role: .destructive) { confirmingClear = true }
                }
            } footer: {
                Text(live.keepsDiary
                     ? "Kept on this phone, and nowhere else. Share sends the words; Save as a file puts a text file in Files."
                     : "Kept while Thomas is open. Turn on Keep to save it on this phone.")
            }
            Section {
                // In the list, not floating over it: VoiceOver read it before the Keep switch (audit, 2026-12-18).
                if live.diary.isEmpty {
                    Text("Nothing yet. Turn on Live and point the camera.").foregroundStyle(.secondary)
                }
                ForEach(live.diary) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(DiaryText.title(entry)).font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(DiaryText.time(entry)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        let tags = DiaryText.tags(entry)
                        if !tags.isEmpty { Text(tags).font(.caption).foregroundStyle(.secondary) }
                        DiaryText.words(entry).font(.callout)
                        if let place = entry.place, entry.kind == .liveOn {
                            Text(place).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Every time Thomas checked, newest first, including the times he decided to say nothing, and why.")
                    .textCase(nil)
            }
        }
        .navigationTitle("Diary")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented: $savingFile, document: DiaryFile(text: DiaryExport(entries: live.diary).text),
                      contentType: .plainText,
                      defaultFilename: "Thomas Diary " + Date().formatted(.iso8601.year().month().day())) { _ in }
        .confirmationDialog("Stop keeping the diary?", isPresented: $confirmingStopKeeping, titleVisibility: .visible) {
            Button("Stop keeping", role: .destructive) { live.keepsDiary = false }
        } message: {
            Text("What's saved on this phone is deleted. This session's entries stay until Thomas closes.")
        }
        .confirmationDialog("Clear the diary?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { live.clearDiary() }
        } message: {
            Text(live.keepsDiary ? "Every entry is deleted, including what's saved on this phone." : "Every entry is deleted.")
        }
    }
}

/// The Diary as plain text: oldest first, as a diary is read, a heading for each day, skips one line per run, the
/// numbers as short tags, the place when it changes, and a cut-short description whole, with ✂ where hearing
/// stopped. No pictures: live keeps none (Mark, 2026-12-18).
struct DiaryExport {
    let entries: [LiveEye.DiaryEntry]

    var text: String {
        var out = "Thomas's diary\nExported " + Date().formatted(date: .long, time: .shortened) + "\n"
        var day = ""
        var lastPlace: String?
        for e in entries.reversed() {
            let thisDay = e.at.formatted(date: .long, time: .omitted)
            if thisDay != day { day = thisDay; out += "\n" + day + "\n" }
            var line = DiaryText.time(e) + " · " + DiaryText.title(e)
            let tags = DiaryText.tags(e)
            if !tags.isEmpty { line += " · " + tags }
            if e.kind == .liveOn { line += " · the eye: " + e.eye }
            if let place = e.place, place != lastPlace { line += " · " + place; lastPlace = place }
            out += line + "\n"
            switch e.kind {
            case .first, .spoke, .heldBack, .problem, .cooling:
                if !e.words.isEmpty {
                    if let heard = e.heardUpTo, heard < e.words.count {
                        let chars = Array(e.words)
                        out += String(chars[..<heard]) + " ✂ " + String(chars[heard...]) + "\n"
                    } else {
                        out += e.words + "\n"
                    }
                }
            default: break
            }
        }
        return out
    }
}

/// The Diary's text as a document, for Save as a file.
struct DiaryFile: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

// ==== LEGO END: 46 Signals And The Diary (The Live Eye, Curtain Open) ====
