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

/// The change check: the score against the line, the two thumbnails, and the latest decisions.
struct SignalsCard: View {
    let live: LiveEye
    var onOpenDiary: () -> Void

    private var score: Double? {
        guard let a = live.nowPrint, let b = live.spokenPrint else { return nil }
        let d = LiveEye.difference(a, b)
        return d.isFinite ? d : nil
    }

    private var verdict: String {
        guard let score else { return "Nothing to compare yet: his first look" }
        return score < LiveEye.stillBelow ? "under the line, so he doesn't look" : "over the line, so he looks"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("THOMAS'S CHANGE CHECK")
                .font(.caption2.weight(.bold)).tracking(1.2).foregroundStyle(.white.opacity(0.75))
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(score.map { String(format: "%.1f", $0) } ?? "–")
                            .font(.system(size: 34, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                        Text(verdict)
                            .font(.footnote).foregroundStyle(.white.opacity(0.85))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    meter
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(score.map {
                    "Change \(String(format: "%.1f", $0)) against a line of \(Int(LiveEye.stillBelow)), \(verdict)."
                } ?? verdict)
                Spacer(minLength: 0)
                thumbnails
            }
            recent
        }
        .padding(14)
        .frame(maxWidth: 600)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 14))
    }

    /// 0 (still) to 40 (new), the line at 20, a mark at the score (past 40 it sits at the end).
    private var meter: some View {
        VStack(spacing: 3) {
            GeometryReader { geo in
                let w = geo.size.width
                let line = w * LiveEye.stillBelow / 40
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.18)).frame(height: 6)
                    Rectangle().fill(.white).frame(width: 2, height: 14).offset(x: line - 1)
                    if let score {
                        Circle().fill(score < LiveEye.stillBelow ? Color.white : Color.orange)
                            .frame(width: 12, height: 12)
                            .offset(x: min(w, w * score / 40) - 6)
                    }
                }
                .frame(height: 14)
            }
            .frame(height: 14)
            HStack {
                Text("0 still"); Spacer(); Text("line \(Int(LiveEye.stillBelow))"); Spacer(); Text("40 new")
            }
            .font(.caption2).foregroundStyle(.white.opacity(0.75))
        }
    }

    private var thumbnails: some View {
        HStack(spacing: 8) {
            thumbnail(live.spokenPrint, "when he last spoke")
            thumbnail(live.nowPrint, "now")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("The two tiny gray pictures he compares: when he last spoke, and now.")
    }

    private func thumbnail(_ bytes: [UInt8]?, _ caption: String) -> some View {
        VStack(spacing: 4) {
            Group {
                if let bytes, let image = liveThumbnailImage(bytes) {
                    image.resizable()
                } else {
                    Rectangle().fill(.white.opacity(0.08))
                }
            }
            .frame(width: 56, height: 56)
            .overlay(Rectangle().stroke(.white.opacity(0.3), lineWidth: 0.5))
            Text(caption).font(.caption2).foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center).frame(width: 64)
        }
    }

    /// The last three decisions, and the way into the whole Diary.
    private var recent: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(live.diary.filter { $0.kind != .liveOn && $0.kind != .liveOff }.prefix(3)) { entry in
                HStack(spacing: 6) {
                    Text(DiaryText.title(entry)).font(.caption.weight(.semibold)).foregroundStyle(.white)
                    Text(DiaryText.tags(entry)).font(.caption).foregroundStyle(.white.opacity(0.75)).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            Button(action: onOpenDiary) {
                Text("Diary").font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.white.opacity(0.15), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Every decision Thomas made, newest first")
        }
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

    static func time(_ e: LiveEye.DiaryEntry) -> String {
        let f = Date.FormatStyle(date: .omitted, time: .standard)
        if e.kind == .skipped, e.count > 1 { return e.at.formatted(f) + " to " + e.until.formatted(f) }
        return e.at.formatted(f)
    }
}

/// The whole Diary, newest first. It fills as Thomas keeps looking.
struct DiaryView: View {
    let live: LiveEye
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(live.diary) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(DiaryText.title(entry)).font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(DiaryText.time(entry)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                            let tags = DiaryText.tags(entry)
                            if !tags.isEmpty { Text(tags).font(.caption).foregroundStyle(.secondary) }
                            let detail = DiaryText.detail(entry)
                            if !detail.isEmpty { Text(detail).font(.callout) }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Every time Thomas checked, newest first, including the times he decided to say nothing, and why. Kept while Thomas is open.")
                        .textCase(nil)
                }
            }
            .overlay {
                if live.diary.isEmpty {
                    Text("Nothing yet. Turn on Live and point the camera.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Diary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

// ==== LEGO END: 46 Signals And The Diary (The Live Eye, Curtain Open) ====
