//
//  GettingStarted.swift
//  Thomas
//
//  The welcome on first launch, the steps that set up the hand, and the one-time nudge (Mark,
//  2026-12-16). Two people who tried Thomas didn't take in the eye and the hand, and didn't expect to
//  download more: "I can tell you exactly where they got stuck." So: say what the three frames are, say
//  plainly that the hand is a download, and walk through the download, the license, the one-time
//  preparation and turning drawing on, in order. No videos (they go stale). Mark, 2026-12-17: "let's
//  just build it and we can iterate."
//
//  Every piece here already existed (the license sheet, `startModelDownload`, `HandPreparation`, the
//  drawing switch); these screens only put them in order and explain each one.
//

// ==== LEGO START: 45 Getting Started (Welcome, Setting Up The Hand, The Nudge) ====

import SwiftUI

/// What the getting-started screens remember, and the facts they show.
@MainActor
enum GettingStarted {
    private static let welcomeSeenKey = "gettingStarted.welcomeSeen"
    private static let nudgeShownKey = "gettingStarted.nudgeShown"

    /// The hand the setup offers: SD-2.1 on the Neural Engine, the smallest download (1.1 GB) and the
    /// lightest on memory, so it suits every device Thomas runs on. The others are in the Model Library.
    static let hand = ModelCatalog.coreMLSD21

    static var welcomeSeen: Bool { UserDefaults.standard.bool(forKey: welcomeSeenKey) }
    static var nudgeShown: Bool { UserDefaults.standard.bool(forKey: nudgeShownKey) }

    static var anyHandInstalled: Bool { ModelCatalog.models(for: .drawing).contains { $0.isInstalled } }

    /// The eye the setup offers when Apple's can't look: SmolVLM2, the lightest downloaded eye (1.0 GB), which
    /// suits the small devices where Apple's eye is missing (Mark, 2026-12-18: under 8 GB "I don't think there
    /// will be a built-in eye", so suggest both a small eye and a small hand).
    static let smallEye = ModelCatalog.smolVLM2

    /// Apple's eye as this device reports it. DEBUG: a pretend small device has none, as a real one wouldn't
    /// (Apple Intelligence needs 8 GB), so the eye-less path can be walked on a phone or simulator that has it.
    static var appleEye: Readiness {
        #if DEBUG
        if UserDefaults.standard.double(forKey: "debug.pretendMemoryGB") > 0 && underRecommendedMemory {
            return .deviceNotEligible
        }
        #endif
        return Readiness.current
    }

    static var anyDownloadedEyeInstalled: Bool {
        ModelCatalog.models(for: .seeing).contains { !$0.isBuiltIn && $0.isInstalled }
    }

    /// No eye at all: Apple's can't look on this device (or is switched off), and no downloaded eye is here.
    /// Then the welcome says the eye is a download too, and the setup starts with it.
    static var needsEye: Bool { !appleEye.isReady && !anyDownloadedEyeInstalled }

    /// The selected eye, when it is a downloaded one that isn't on this device. Settings come back on a new
    /// phone (iCloud); the models don't, so shots wait on an eye that isn't there (Mark's new phone,
    /// 2026-12-17: "1 needs a model", with Qwen still selected).
    static var missingEye: CameraModel? {
        guard case .mlx(let repo) = Settings.shared.seer, let model = ModelCatalog.model(id: repo),
              !model.isInstalled else { return nil }
        return model
    }

    /// Show the welcome? Once, and only to someone without a hand: whoever already has one is past
    /// what it explains (and is marked as having seen it). Includes people updating from 2.0, who
    /// are exactly the ones who got stuck.
    static var shouldWelcome: Bool {
        if welcomeSeen { return false }
        if anyHandInstalled { markWelcomeSeen(); return false }
        return true
    }

    static func markWelcomeSeen() { UserDefaults.standard.set(true, forKey: welcomeSeenKey) }

    /// A shot has finished developing (called beside `ReviewAsk.shotDeveloped`). The first time one
    /// finishes with no hand installed, say once, in the status corner, that Thomas can also draw.
    /// It stays half a minute or until tapped, and never comes back.
    static func shotDeveloped() {
        guard !nudgeShown, !anyHandInstalled else { return }
        UserDefaults.standard.set(true, forKey: nudgeShownKey)
        StatusFeed.shared.publish(.nudge)
        Task {
            try? await Task.sleep(for: .seconds(30))
            StatusFeed.shared.clear(.nudge)
        }
    }

    /// This device's memory in bytes. DEBUG builds can pretend to be a smaller device (`POST /getting-started`
    /// X-Action pretend-memory), so the small-device notes can be seen on a phone or simulator that isn't small.
    private static var physicalBytes: UInt64 {
        #if DEBUG
        let pretend = UserDefaults.standard.double(forKey: "debug.pretendMemoryGB")
        if pretend > 0 { return UInt64(pretend * 1_073_741_824) }
        #endif
        return ProcessInfo.processInfo.physicalMemory
    }

    /// This device's memory, in whole gigabytes as Apple sells it (an "8 GB" iPhone reports about 7.5).
    static var memoryGB: Int { Int((Double(physicalBytes) / 1_073_741_824).rounded()) }

    /// Under the 8 GB Thomas recommends (Mark, 2026-12-16: warn, don't hide). Measured in raw bytes, under
    /// 7 GiB, so an "8 GB" device that reports a little less isn't caught.
    static var underRecommendedMemory: Bool {
        !ProcessInfo.processInfo.isiOSAppOnMac && physicalBytes < 7 * 1_073_741_824
    }

    static var memoryNote: String {
        "This device has \(memoryGB) GB of memory. Thomas recommends 8 GB or more: the downloaded eyes and hands "
            + "may be slow here, or stop. SmolVLM2 is the lightest downloaded eye and SD-2.1 the lightest hand: they're the ones to try."
    }

    /// The Model Library's standing line (Mark, 2026-12-16: "make clear minimum suggested requirements are 8 GB").
    static var memoryLine: String {
        underRecommendedMemory ? memoryNote
            : "The downloaded eyes and hands need room to work: Thomas recommends 8 GB of memory or more. This device has \(memoryGB) GB."
    }

    #if DEBUG
    /// The antenna's reading (`GET /getting-started`), and its reset, so the first-launch path can be
    /// walked again without reinstalling.
    static var report: [String: Any] {
        ["welcomeSeen": welcomeSeen, "nudgeShown": nudgeShown, "anyHandInstalled": anyHandInstalled,
         "memoryGB": memoryGB, "underRecommendedMemory": underRecommendedMemory,
         "eyeReady": appleEye.isReady, "needsEye": needsEye, "hand": hand.id, "smallEye": smallEye.id]
    }

    static func pretendMemory(gb: Double) {
        if gb > 0 { UserDefaults.standard.set(gb, forKey: "debug.pretendMemoryGB") }
        else { UserDefaults.standard.removeObject(forKey: "debug.pretendMemoryGB") }
    }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: welcomeSeenKey)
        UserDefaults.standard.removeObject(forKey: nudgeShownKey)
    }
    #endif
}

extension StatusMessage {
    /// The one-time nudge: Thomas can draw too. Tapping it opens the hand's setup.
    static let nudge = StatusMessage(kind: .nudge, icon: "paintbrush.pointed",
                                     text: "Thomas can also draw what he saw", tap: .openHandSetup)
}

// MARK: - The welcome

/// First launch, once: the three frames, which part is built in and which is a download, and two ways on.
struct WelcomeView: View {
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("THOMAS").font(.largeTitle.weight(.heavy)).tracking(3)
                            .accessibilityAddTraits(.isHeader)   // VoiceOver users jump by headings
                        Text("A camera whose film is language.").font(.title3).foregroundStyle(.secondary)
                    }
                    Image("WelcomeTriptych")
                        .resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("One Thomas shot: a photograph of a sunset over the sea, Thomas's words about it, and the painting he made from those words.")
                    Text("Every shot makes three frames:").font(.headline).accessibilityAddTraits(.isHeader)
                    VStack(alignment: .leading, spacing: 16) {
                        frameRow(1, "The photograph", "What the lens saw.")
                        frameRow(2, "The words", GettingStarted.appleEye.isReady
                                 ? "What Thomas's eye says it sees. The eye is built in: it works now."
                                 : "What Thomas's eye says it sees. Apple's built-in eye can't look on this device right now, so the eye is a download too: \(GettingStarted.smallEye.displayName), about \(Self.size(GettingStarted.smallEye)).")
                        frameRow(3, "The drawing", "What Thomas's hand draws from his own words. The hand is a download, about \(Self.size(GettingStarted.hand)).")
                    }
                    if !GettingStarted.appleEye.isReady {
                        note(GettingStarted.appleEye.explanation)
                    }
                    MissingEyeNote()
                    if GettingStarted.underRecommendedMemory {
                        note(GettingStarted.memoryNote)
                    }
                    VStack(spacing: 12) {
                        NavigationLink {
                            HandSetupView(onClose: onClose)
                        } label: {
                            Text(GettingStarted.needsEye ? "Set up the eye and hand" : "Set up the hand").primaryButton()
                        }
                        .buttonStyle(.plain)
                        Button { onClose() } label: {
                            Text("Start shooting").secondaryButton()
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 6)
                }
                .padding(24)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .background(Color.black.ignoresSafeArea())
        }
        .preferredColorScheme(.dark)
        .tint(.white)
        // Closed only by its two buttons, never by a stray swipe: on a fresh install it once vanished unseen
        // and counted as seen (simulator, 2026-12-17).
        .interactiveDismissDisabled()
        // Seen once it is CLOSED (a button), not the instant it appears: on a simulator's first launch after
        // starting up, Thomas was launched twice in quick succession, the first launch marked it seen on
        // appearing, and the second skipped it, so it was never actually seen (2026-12-17, twice). A launch
        // that ends before it is closed runs no onDisappear, so the welcome comes back next time.
        .onDisappear { GettingStarted.markWelcomeSeen() }
    }

    private func frameRow(_ n: Int, _ title: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("\(n)").font(.title3.weight(.heavy)).monospacedDigit().frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(text).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func size(_ model: CameraModel) -> String {
        model.sizeGB.map { String(format: "%.1f GB", $0) } ?? "a few GB"
    }
}

/// A plain fact the person should know before going on (Apple Intelligence off, or a small device).
private func note(_ text: String) -> some View {
    Label {
        Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
    } icon: {
        Image(systemName: "info.circle")
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14))
}

private extension Text {
    func primaryButton() -> some View {
        self.font(.headline).foregroundStyle(.black)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(.white, in: Capsule())
            .contentShape(Capsule())
    }

    func secondaryButton() -> some View {
        self.font(.headline).foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 50)
            .overlay(Capsule().strokeBorder(.white.opacity(0.5), lineWidth: 1))
            .contentShape(Capsule())
    }
}

/// The selected eye isn't on this device: say so, and offer Apple's eye, which always is. Shown on the welcome
/// and the setup's last step; nothing at all when the eye is fine.
struct MissingEyeNote: View {
    @State private var settings = Settings.shared
    @ObservedObject private var downloader = MLXModelDownloader.shared

    var body: some View {
        // Read through `settings.seer` so the note goes away the moment the eye changes.
        if case .mlx = settings.seer, let eye = GettingStarted.missingEye {
            // Already on its way: say so, rather than "download it again" (seen on Mark's phone, 2026-12-17).
            let arriving = downloader.downloadStates[eye.id]?.isDownloading == true
            // Offer Apple's eye only where it can look (not on a device without Apple Intelligence).
            let appleWorks = GettingStarted.appleEye.isReady
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    Text(arriving
                         ? "Your eye, \(eye.displayName), is downloading. Your shots will wait for it" + (appleWorks ? ", or use Apple's eye, which is built in." : ".")
                         : "Your eye, \(eye.displayName), isn't on this device, so your shots will wait for it. " + (appleWorks ? "Use Apple's eye, which is built in, or download \(eye.displayName) again in the Model Library." : "Download it again in the Model Library."))
                        .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "eye.slash")
                }
                if appleWorks {
                    Button { settings.seer = .apple } label: {
                        Text("Use Apple's eye").font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .overlay(Capsule().strokeBorder(.white.opacity(0.5), lineWidth: 1))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14))
        }
    }
}

// MARK: - Setting up the hand

/// The hand's setup, step by step: what it is and its size, the download (after its license), the
/// one-time preparation, then ready. The step is read from the hand's real state, never stored, so
/// closing halfway and coming back (from the nudge, or Preferences) always lands on the right step.
struct HandSetupView: View {
    /// What closing does: the welcome closes itself and this; pushed from Preferences, nil pops back.
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var downloader = MLXModelDownloader.shared
    @State private var catalog = ModelCatalogService.shared
    @State private var prep = HandPreparation.shared
    @State private var settings = Settings.shared
    @State private var showingLicense = false
    /// Accepted, and the download hasn't reported in yet (it first fetches the file list, a few seconds). Without
    /// this the first step and its Download button stayed up meanwhile, inviting a second tap (simulator, 2026-12-17).
    @State private var starting = false
    /// Whether this setup begins with the eye: decided when it opens (Apple's eye can't look here and no
    /// downloaded eye is installed), so the dots don't change count halfway (Mark, 2026-12-18: "I like your
    /// wizard addition").
    @State private var includesEye = GettingStarted.needsEye
    @State private var showingEyeLicense = false
    @State private var eyeStarting = false
    /// Past the eye: its download goes on, the hand comes next; or skipped (Apple Intelligence only switched off).
    @State private var pastEye = false
    #if DEBUG
    @State private var bridge = AntennaUIBridge.shared
    #endif

    private let hand = GettingStarted.hand
    private let eye = GettingStarted.smallEye

    enum Step: Int, CaseIterable { case eye, eyeDownloading, hand, downloading, preparing, ready }

    private var eyeDownload: MLXModelDownloader.DownloadState? { downloader.downloadStates[eye.id] }
    private var eyeInstalled: Bool {
        (catalog.model(id: eye.id)?.isDownloaded ?? false) || GettingStarted.anyDownloadedEyeInstalled
    }

    private var download: MLXModelDownloader.DownloadState? { downloader.downloadStates[hand.id] }

    /// Installed, read through the catalog service so the view refreshes when a download lands.
    private var installed: Bool { (catalog.model(id: hand.id)?.isDownloaded ?? false) || hand.isInstalled }

    private var step: Step {
        if includesEye && !pastEye && !eyeInstalled {
            if eyeDownload?.isDownloading == true { return .eyeDownloading }
            return eyeStarting && eyeDownload?.error == nil ? .eyeDownloading : .eye
        }
        if !installed {
            if download?.isDownloading == true { return .downloading }
            return starting && download?.error == nil ? .downloading : .hand
        }
        if prep.isPreparing && prep.repoID == hand.id { return .preparing }
        return .ready
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                dots
                switch step {
                case .eye: eyeStep
                case .eyeDownloading: eyeDownloadingStep
                case .hand: handStep
                case .downloading: downloadingStep
                case .preparing: preparingStep
                case .ready: readyStep
                }
            }
            .padding(24)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
            .animation(.easeOut(duration: 0.2), value: step)
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(includesEye ? "SETTING UP THOMAS" : "SETTING UP THE HAND").font(.headline.weight(.heavy)).tracking(2)
                    .accessibilityAddTraits(.isHeader)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .close) { close() }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.white)
        .macResizablePresentation(isPresented: $showingLicense) {
            ModelLicenseSheet(model: hand, onAccept: { showingLicense = false; begin() },
                              onCancel: { showingLicense = false })
        }
        .macResizablePresentation(isPresented: $showingEyeLicense) {
            ModelLicenseSheet(model: eye, onAccept: { showingEyeLicense = false; beginEye() },
                              onCancel: { showingEyeLicense = false })
        }
        #if DEBUG
        // Human-parity: the antenna's /getting-started download verb taps Download, which shows the license.
        .onChange(of: bridge.tapHandDownload) { _, want in
            if want { showingLicense = true; bridge.tapHandDownload = false }
        }
        #endif
    }

    /// One dot per step (four, or six with the eye), the current one and those before it filled: where you
    /// are, without numbers to read.
    private var shownSteps: [Step] { includesEye ? Step.allCases : [.hand, .downloading, .preparing, .ready] }

    private var dots: some View {
        let position = (shownSteps.firstIndex(of: step) ?? 0) + 1
        return HStack(spacing: 8) {
            ForEach(Array(shownSteps.enumerated()), id: \.offset) { i, _ in
                Circle()
                    .fill(i < position ? Color.white : Color.white.opacity(0.25))
                    .frame(width: 8, height: 8)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Step \(position) of \(shownSteps.count)")
        .accessibilityAddTraits(.isStaticText)   // information, not a control (the audit read it as a tiny button)
    }

    // The eye, first, only where Apple's eye can't look (and no downloaded eye is here).
    private var eyeStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("The eye").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            Text("Thomas's eye looks at your photograph and says what it sees: the second frame. Apple's built-in eye can't look here. \(GettingStarted.appleEye.explanation)")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text(eye.displayName).font(.headline)
                Text("\(WelcomeView.size(eye)) · the lightest eye").font(.subheadline).foregroundStyle(.secondary)
                Text("Other eyes are in the Model Library.").font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityElement(children: .combine)   // one stop, not three (the VoiceOver walk, 2026-12-18)
            stepLine("wifi", "Best on Wi-Fi.")
            if case .appleIntelligenceNotEnabled = GettingStarted.appleEye {
                stepLine("gearshape", "Or turn on Apple Intelligence in Settings, and Thomas uses Apple's eye with nothing to download.")
            }
            if let error = eyeDownload?.error {
                note("The last download stopped: \(error)")
            }
            Button { showingEyeLicense = true } label: {
                Text("Download (\(WelcomeView.size(eye)))").primaryButton()
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            if case .appleIntelligenceNotEnabled = GettingStarted.appleEye {
                Button("Skip: I'll turn on Apple Intelligence") { pastEye = true }
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }

    // The eye downloading: the hand can come next while it finishes.
    private var eyeDownloadingStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Downloading the eye").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            let progress = eyeDownload?.progress ?? 0
            let message = eyeDownload?.isDownloading == true ? (eyeDownload?.message ?? "") : "Starting…"
            ProgressView(value: progress)
                .accessibilityValue("\(Int(progress * 100)) percent")
            HStack {
                Text(message).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                if !message.contains("%") {
                    Text("\(Int(progress * 100))%").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Text("It keeps downloading while you set up the hand.")
                .fixedSize(horizontal: false, vertical: true)
            Button { pastEye = true } label: { Text("Next: the hand").primaryButton() }
                .buttonStyle(.plain)
            Button("Cancel the download") { eyeStarting = false; MLXModelDownloader.shared.cancelDownload(modelID: eye.id) }
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    // Step 1: what the hand is, and what downloading it involves.
    private var handStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("The hand").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            Text("Thomas's hand draws a picture from his own words: the third frame of every shot. It's a separate download because it's big.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text(hand.displayName).font(.headline)
                Text("\(WelcomeView.size(hand)) · runs on the Neural Engine").font(.subheadline).foregroundStyle(.secondary)
                Text("Other hands are in the Model Library.").font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityElement(children: .combine)   // one stop, not three (the VoiceOver walk, 2026-12-18)
            stepLine("wifi", "Best on Wi-Fi.")
            stepLine("hourglass", "After it downloads, Thomas prepares it once, about a minute and a half. Keep Thomas open while he does.")
            stepLine("paintbrush.pointed", "Then drawing turns on, and every shot gets its third frame.")
            if GettingStarted.underRecommendedMemory { note(GettingStarted.memoryNote) }
            if let error = download?.error {
                note("The last download stopped: \(error)")
            }
            Button { showingLicense = true } label: {
                Text("Download (\(WelcomeView.size(hand)))").primaryButton()
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
    }

    // Step 2: the download, with its real progress.
    private var downloadingStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Downloading").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            let progress = download?.progress ?? 0
            ProgressView(value: progress)
                .accessibilityValue("\(Int(progress * 100)) percent")
            // The percentage once: the downloader's own message already says "Downloading 6%..." (Mark,
            // 2026-12-17: "that percentage is duplicated"), so it shows only when the message doesn't.
            let message = download?.isDownloading == true ? (download?.message ?? "") : "Starting…"
            HStack {
                Text(message).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                if !message.contains("%") {
                    Text("\(Int(progress * 100))%").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Text("You can close this and keep shooting. Your shots get their words now; the drawings start once the hand is ready.")
                .fixedSize(horizontal: false, vertical: true)
            Button { close() } label: { Text("Keep shooting").primaryButton() }
                .buttonStyle(.plain)
            Button("Cancel the download") { starting = false; MLXModelDownloader.shared.cancelDownload(modelID: hand.id) }
                .font(.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    // Step 3: the one-time preparation, shown by the same card the Model Library shows.
    private var preparingStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Preparing").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            Text("Thomas is getting the hand ready for this device's Neural Engine. It happens once.")
                .fixedSize(horizontal: false, vertical: true)
            HandPreparationCard(repoID: hand.id)
                .padding(14)
                .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    // Step 4: ready, and drawing on.
    private var readyStep: some View {
        // On only if a shot will really draw: the switch, this hand, and a layout with room for a drawing.
        let drawingOn = settings.drawsThirdFrame && settings.selectedDrawer == hand.id && settings.layout.usesDrawing
        return VStack(alignment: .leading, spacing: 16) {
            Text("Ready").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            Text(drawingOn ? "The hand is ready and drawing is on. Your next shot will be drawn."
                           : "The hand is ready. Turn drawing on, and your next shot will be drawn.")
                .fixedSize(horizontal: false, vertical: true)
            MissingEyeNote()
            if !HandPreparation.isPrepared(hand.id) && !prep.isPreparing {
                stepLine("hourglass", "Thomas still has to prepare it once, about a minute and a half. He'll do it before the first drawing.")
            }
            if drawingOn {
                Button { close() } label: { Text("Start shooting").primaryButton() }
                    .buttonStyle(.plain)
            } else {
                Button { turnOnDrawing(); close() } label: { Text("Turn on drawing").primaryButton() }
                    .buttonStyle(.plain)
            }
        }
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private func stepLine(_ icon: String, _ text: String) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: icon).foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }

    /// The license was accepted: choose this hand, turn drawing on (shots draw once it's ready; until then
    /// they develop with words, as before), and start the download on the Model Library's own path.
    private func begin() {
        starting = true
        turnOnDrawing()
        startModelDownload(hand)
    }

    /// The eye's license was accepted: choose it as the eye (shots wait for it until it lands, as Apple's can't
    /// look here anyway) and start its download on the Model Library's own path.
    private func beginEye() {
        eyeStarting = true
        settings.seer = .mlx(repoID: eye.id)
        startModelDownload(eye)
    }

    private func turnOnDrawing() {
        settings.turnOnDrawing(with: hand.id)
    }
}

// ==== LEGO END: 45 Getting Started (Welcome, Setting Up The Hand, The Nudge) ====
