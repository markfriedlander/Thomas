//
//  CameraView.swift
//  AI Camera
//
//  The capture screen. Viewfinder, shutter. That is the whole app.
//
//  ⚠️ THIS SCREEN IS SACRED AND DUMB (CLAUDE.md, "The Shape of the App"). A viewfinder
//  and a shutter and nothing else, ever. No prompt field, no model picker, no settings,
//  no results. An SLR in AUTO: everything hectic lives behind Preferences.
//
//  You do not see the outcome here. Press the shutter, keep shooting; the developed
//  frame surfaces in Photos like a print in a chemical bath. On-device inference takes
//  real seconds, and rather than hide that latency — **the latency is the film
//  developing.**
//
//  The shot is atomic: you never prompt per-shot. The interpretation was loaded before
//  you raised the camera, and is out of your hands at the decisive moment. That absence
//  of control is what makes this a camera and not an image editor. Protect it.
//

import AVFoundation
import Photos
import SwiftUI
import Accessibility   // the pronunciation attribute for "Live" (spokenLive)
import UIKit

// ==== LEGO START: 17 Viewfinder ====

/// The live preview. A thin wrapper over AVFoundation's preview layer — SwiftUI has no
/// native equivalent, so this is the one place UIKit shows through.
struct Viewfinder: UIViewRepresentable {
    let lens: Lens

    func makeUIView(context: Context) -> ViewfinderView {
        let view = ViewfinderView()
        // Hand the layers their session just AFTER this view update, never inside it. On a Mac,
        // setting `session` starts the capture graph synchronously and AVFoundation spins the run
        // loop while it waits; events handled during that spin re-entered SwiftUI's view update
        // until AttributeGraph aborted (Thomas 1.0 crash on launch, MacBook Air M2, 2026-11-06).
        // An iPhone doesn't block there, but the deferred hand-off is just as correct for it.
        DispatchQueue.main.async {
            view.picture.layer.session = lens.session
            // The coordinator needs the layer to compute a preview angle at all — with no
            // layer it reports 0 forever, which is exactly the sideways bug.
            lens.attach(previewLayer: view.picture.layer)
        }
        return view
    }

    func updateUIView(_ uiView: ViewfinderView, context: Context) {}

    /// The viewfinder: the camera's WHOLE picture, fitted, so everything captured is visible (Mark's
    /// rule, 2026-11-13: a full-screen preview hid up to 46% of every photo off the edges). Where the
    /// screen is another shape the bands are plain black (Mark: "if we're just gonna have a backdrop, it
    /// should be black"). A live blur of the scene was tried: a second preview layer on the same session
    /// got no frames on a Mac, and blurring the camera's own frames wasn't worth the cost (Mark: "It's
    /// not worth half an hour").
    final class ViewfinderView: UIView {
        let picture = PreviewView()

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            picture.layer.videoGravity = .resizeAspect
            picture.backgroundColor = .clear
            picture.frame = bounds
            picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(picture)
        }
        required init?(coder: NSCoder) { fatalError("Viewfinder is made in code") }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        override var layer: AVCaptureVideoPreviewLayer {
            super.layer as! AVCaptureVideoPreviewLayer
        }
    }
}

// ==== LEGO END: 17 Viewfinder ====

// ==== LEGO START: 18 CameraView (The Sacred Screen) ====

struct CameraView: View {

    @State private var lens = Lens()
    @State private var place = Place()

    /// The dark room queue's worker. The shutter no longer develops inline — it enqueues and
    /// returns instantly, and this develops in the background, surviving crash/background/call.
    /// Observed here only so the toast and the Photos-glyph pulse can read the queue's depth and
    /// completions; the capture screen knows nothing else about how it works.
    @State private var worker = DarkRoomWorker.shared

    /// What the camera is loaded with. Read at the moment of the press and not before —
    /// but chosen in Preferences, never here. The capture screen stays sacred.
    @State private var settings = Settings.shared
    @State private var showingPreferences = false
    /// The one Dark Room sheet: opened by the Dark Room button, the status pill and the antenna alike.
    @State private var showingDarkRoom = false
    /// The live eye (LiveEye.swift), and its warning, shown each time it is turned on (Mark, 2026-12-16).
    @State private var live = LiveEye.shared
    @State private var showingLiveWarning = false
    /// Getting started (GettingStarted.swift): the first-launch welcome, and the hand's setup on its own
    /// (from the one-time nudge).
    @State private var showingWelcome = false
    @State private var showingHandSetup = false
    @State private var showingDiary = false
#if DEBUG
    /// Lets the antenna drive the Download → license → Accept flow: when it sets a model here, this
    /// screen presents that model's license sheet (see `AntennaUIBridge`). DEBUG-only: the bridge is
    /// antenna plumbing that does not exist in Release, so this @State and its sheets below are gated too.
    @State private var bridge = AntennaUIBridge.shared
#endif
    /// The zoom at the instant the pinch began. A gesture reports magnification relative
    /// to its own start, so without an anchor each update would compound the last.
    @State private var zoomAnchor: CGFloat?
    /// The one-finger touch on the viewfinder (Apple's Camera gestures): where it began, whether a
    /// pinch joined it, whether it became a press and hold, and the brightness when a drag began.
    @State private var touchStart: CGPoint?
    @State private var pinching = false
    @State private var held = false
    @State private var holdTask: Task<Void, Never>?
    @State private var biasAtDragStart: Float?
    /// The yellow square shows for a moment after a tap or a drag, and stays while locked.
    @State private var focusSquareVisible = false
    @State private var focusSquareFade: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if lens.isAuthorized {
                Viewfinder(lens: lens)
                    .ignoresSafeArea()
#if DEBUG
                    // Screenshot still (see `AntennaUIBridge.viewfinderStill`). Under the square guide and
                    // all chrome, exactly where the live preview sits, so the screenshot is the real screen.
                    // GeometryReader + ignoresSafeArea so the still fills edge to edge; a bare Image
                    // here stopped short of the top edge and let the live sensor show through.
                    .overlay {
                        if let still = bridge.viewfinderStill {
                            GeometryReader { geo in
                                Image(uiImage: still).resizable().scaledToFit()
                                    .frame(width: geo.size.width, height: geo.size.height)
                                    .clipped()
                            }
                            .ignoresSafeArea()
                        }
                    }
#endif
                    // The square framing guide, only for the square-format layouts (Triptych,
                    // Separate — square). It shows the centred square the shot will be cropped
                    // to, so you frame for it — see `squareGuide`.
                    .overlay { squareGuide }
                    .overlay { focusSquare }
                    .overlay { signalsGrid }
                    // Pinch to zoom, like every camera. The lens swap is the system's
                    // job, not ours — see `configure()`.
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                pinching = true
                                holdTask?.cancel()
                                if zoomAnchor == nil { zoomAnchor = lens.zoom }
                                lens.zoom(by: value.magnification, from: zoomAnchor ?? 1)
                            }
                            .onEnded { _ in zoomAnchor = nil }
                    )
                    // Tap to focus and expose there; press and hold to lock both; drag up or down
                    // while the square shows for brighter or darker. Apple's Camera gestures (Mark,
                    // 2026-11-13: "Tap to focus and drag for exposure would be awesome"). Gestures,
                    // not buttons: the capture screen stays viewfinder and shutter.
                    .simultaneousGesture(focusGesture)
                    // The gestures, for VoiceOver (accessibility review, 2026-11-15): swipe up or down to
                    // zoom, and actions to focus on the middle or hand focus back to the camera. One element, not a
                    // container: as a container ("contain") VoiceOver never stopped on it, so the zoom and the focus
                    // actions were out of reach (the VoiceOver walk, 2026-12-18).
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Viewfinder")
                    .accessibilityValue("Zoom \(Self.appleZoomLabel(lens.displayZoom))")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: lens.zoom(by: 1.25, from: lens.zoom)
                        case .decrement: lens.zoom(by: 0.8, from: lens.zoom)
                        @unknown default: break
                        }
                    }
                    .accessibilityAction(named: "Focus on the middle") { lens.focusOnMiddle() }
                    .accessibilityAction(named: "Let the camera focus") { lens.resetFocus() }
                    // VoiceOver's order, higher first: Viewfinder, Shutter, Live, Photos, Dark Room, Preferences; the
                    // rest after (VoiceOver walk, 2026-12-18: the viewfinder was last). The layout is unchanged.
                    .accessibilitySortPriority(60)
                    .onChange(of: settings.pictureShape) { _, shape in lens.use(shape) }   // item 17
                    .onChange(of: lens.focusPoint) { _, point in
                        if point != nil { showFocusSquare() } else { focusSquareVisible = false }
                    }
                    .onChange(of: lens.exposureBias) { _, _ in
                        if lens.focusPoint != nil { showFocusSquare() }
                    }
            } else {
                Text("The camera needs permission to see.")
                    .foregroundStyle(.white.opacity(0.7))
            }

            // The corners (Mark, 2026-07-20), the shutter alone at bottom-centre. Top: the status
            // panel (the annunciator) upper-LEFT, where the eye lands first; Preferences
            // upper-RIGHT (Mark's habit across his apps). Bottom: flip the lens lower-LEFT
            // (thumb-reachable from the shutter), view what came OUT in Photos lower-RIGHT.
            //
            // The "feed a picture IN" door is gone from here on purpose: it belongs on the coming
            // Dark Room screen, not the capture screen (its machinery stays intact below, just
            // unhooked from the UI). The developing/cooling toast is gone too: it moved into the
            // status panel as the "developing" and "thermal" messages.
            VStack {
                HStack(alignment: .top) {
                    // Upper left, where the privacy lock was (Mark, 2026-12-16), on its own line above the status
                    // pills so they keep their width (beside it, "Preparing" wrapped to four lines). Not on a Mac
                    // yet: see LiveEye.swift.
                    VStack(alignment: .leading, spacing: 6) {
                        if !ProcessInfo.processInfo.isiOSAppOnMac { liveEyeButton }
                        StatusFeedView(onOpenDarkRoom: { showingDarkRoom = true },
                                       onSetUpHand: { showingHandSetup = true })
                    }
                    Spacer()
                    darkRoomButton
                    preferencesButton
                }
                Spacer()
                // Above the shutter, not at the top: the top row carries the status line.
                if live.isOn && live.showsSignals { SignalsCard(live: live, onOpenDiary: { showingDiary = true }).padding(.bottom, 8) }
                if live.isOn { liveWords }
                if lens.focusLocked { focusLockBanner }
                zoomReadout
                HStack(alignment: .bottom) {
                    flipButton
                    Spacer()
                    shutterButton
                    Spacer()
                    photosButton
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .task {
            // First launch: the welcome first, then the camera and location questions once it closes. Started
            // together, the two system questions covered the welcome the moment it appeared (simulator, fresh
            // install, 2026-12-17).
            if GettingStarted.shouldWelcome {
                showingWelcome = true
                while showingWelcome { try? await Task.sleep(for: .milliseconds(200)) }
            }
            await lens.start()
            place.start()
            // After an install or update, prepare the Core ML hand once the camera has settled, so
            // the wait is announced up front rather than met mid-shot (HandPreparation).
            Task { await HandPreparation.shared.prepareAfterLaunchIfNeeded() }
        }
        .onDisappear { live.stop(); lens.stop(); place.stop() }
        // The live eye describes the camera screen; leaving it for Preferences or the Dark Room stops it.
        .onChange(of: showingPreferences) { _, open in if open { live.stop() } }
        .onChange(of: showingDarkRoom) { _, open in if open { live.stop() } }
        .onChange(of: showingWelcome) { _, open in if open { live.stop() } }
        .onChange(of: showingHandSetup) { _, open in if open { live.stop() } }
        .macResizablePresentation(isPresented: $showingWelcome) {
            WelcomeView(onClose: { showingWelcome = false })
        }
        .sheet(isPresented: $showingDiary) { DiaryView(live: live) }
        .macResizablePresentation(isPresented: $showingHandSetup) {
            NavigationStack { HandSetupView(onClose: { showingHandSetup = false }) }
        }
        // "Before you start", not "Live eye": an alert's title ignores pronunciation hints, and VoiceOver read it as
        // "liv eye" (Mark, 2026-12-17, who chose to keep LIVE and retitle the warning; its text is unchanged).
        .alert("Before you start", isPresented: $showingLiveWarning) {
            Button("Start") { live.start(with: lens) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.liveWarning)
        }
        // VoiceOver's "magic tap" (a two-finger double tap anywhere) is the screen's main play/pause: here it
        // turns the live eye on (through the same warning) or off, so no one has to find the switch first
        // (VoiceOver pass, 2026-12-17). Not on a Mac, where the live eye isn't offered yet.
        .accessibilityAction(.magicTap) {
            guard !ProcessInfo.processInfo.isiOSAppOnMac else { return }
            if live.isOn { live.stop() } else { showingLiveWarning = true }
        }
        .statusBarHidden()
        .macResizablePresentation(isPresented: $showingPreferences) { PreferencesView() }
        .macResizablePresentation(isPresented: $showingDarkRoom) { DarkRoomView() }
#if DEBUG
        // Antenna-driven license sheet: the same `ModelLicenseSheet` the Model Library shows, presented
        // from the capture screen so the antenna can walk (and screenshot) the Download → license →
        // Accept flow. Accept takes the identical `startModelDownload` path the button's Accept takes.
        // DEBUG-only: driven solely by the DEBUG antenna via AntennaUIBridge; real users reach the
        // license sheet through the Model Library's own `$modelForLicense` path, so this ships in no build.
        .macResizablePresentation(item: $bridge.licenseModel) { model in
            ModelLicenseSheet(
                model: model,
                onAccept: { bridge.licenseModel = nil; startModelDownload(model) },
                onCancel: { bridge.licenseModel = nil }
            )
        }
        // Human-parity "open a screen": the antenna flips the SAME state a finger flips, never a
        // parallel presenter. The gear = `showingPreferences`. The Model Library lives INSIDE
        // Preferences, so that request opens Preferences and Preferences pushes the library itself
        // (see its `navigationDestination`). The dark-room pill lives on the status panel, so that
        // request is honored by `StatusFeedView`, not here.
        // Human-parity: the antenna's dark-room verb flips the same state the Dark Room button and the
        // status pill flip.
        .onChange(of: bridge.tapDarkRoom) { _, want in
            if want { showingDarkRoom = true; bridge.tapDarkRoom = false }
        }
        .onChange(of: bridge.tapPreferences) { _, want in
            if want { showingPreferences = true; bridge.tapPreferences = false }
        }
        .onChange(of: bridge.tapModelLibrary) { _, want in
            // Open Preferences; leave the flag set so Preferences pushes the library and clears it.
            if want { showingPreferences = true }
        }
        .onChange(of: bridge.tapAbout) { _, want in
            // Open Preferences; leave the flag set so Preferences pushes About and clears it.
            if want { showingPreferences = true }
        }
        .onChange(of: bridge.tapGuide) { _, want in
            // Open Preferences; leave the flag set so Preferences opens the guide and clears it.
            if want { showingPreferences = true }
        }
        // When Preferences closes for ANY reason (Done, or the antenna's return-to-capture), reset the
        // interior-push flags. Dismissing the sheet does NOT pop its nav stack, so the navigationDestination
        // isPresented bindings never clear on their own — a stuck `tapAbout`/`tapModelLibrary` would then
        // re-push the wrong screen the next time Preferences opens (device-found 2026-08-01).
        .onChange(of: showingPreferences) { _, isShowing in
            if !isShowing { bridge.tapModelLibrary = false; bridge.tapAbout = false }
        }
        // Human-parity "return to capture": dropping `showingPreferences` dismisses Preferences and any
        // Model Library pushed inside it, landing on the bare capture screen — exactly what tapping Done
        // does, and drops the Dark Room sheet too. Cleared here (the always-present root); the guarded `want`
        // means the clear can't re-trigger. Open popovers (privacy, Preparing) are closed by `StatusFeedView`
        // on the bridge's `closePopovers` counter, which the same route bumps.
        .onChange(of: bridge.dismissToCapture) { _, want in
            if want { showingPreferences = false; showingDarkRoom = false; bridge.dismissToCapture = false }
        }
        // Human-parity: the live eye's button and its warning's two buttons, the same state a finger flips.
        .onChange(of: bridge.tapLiveEye) { _, want in
            if want { if live.isOn { live.stop() } else { showingLiveWarning = true }; bridge.tapLiveEye = false }
        }
        .onChange(of: bridge.answerLiveWarning) { _, answer in
            guard let answer else { return }
            showingLiveWarning = false
            if answer == "start" { live.start(with: lens) }
            bridge.answerLiveWarning = nil
        }
        // Human-parity: the getting-started screens, opened through the same state the welcome and the nudge use.
        .onChange(of: bridge.tapWelcome) { _, want in
            if want { showingWelcome = true; bridge.tapWelcome = false }
        }
        .onChange(of: bridge.tapDiary) { _, want in
            if want { showingDiary = true; bridge.tapDiary = false }
        }
        .onChange(of: bridge.tapHandSetup) { _, want in
            if want { showingHandSetup = true; bridge.tapHandSetup = false }
        }
        // Human-parity: the antenna's photos verb taps the Photos glyph — the same `openPhotos()`.
        .onChange(of: bridge.tapPhotos) { _, want in
            if want { openPhotos(); bridge.tapPhotos = false }
        }
#endif
    }

    // MARK: - The shutter

    /// The shutter. Centred, alone, unlabelled — you already know what it does.
    private var shutterButton: some View {
        Button {
            Task { await shoot() }
        } label: {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 74, height: 74)
                Circle().fill(.white).frame(width: 62, height: 62)
            }
        }
        .buttonStyle(.plain)
        .disabled(!lens.isAuthorized)
        // Unlabelled to the eye on purpose, but VoiceOver needs a name (it had none, 2026-11-13).
        .accessibilityLabel("Shutter")
        .accessibilitySortPriority(50)   // second, after the Viewfinder (VoiceOver walk, 2026-12-18)
    }

    /// The corner glyphs — quiet, one to a corner. They lose every fight with the shutter; they are
    /// doors out of the sacred screen, not part of it. Each wears `CaptureControlCircle` (defined by
    /// the status feed) so the three read as one family — a uniform disc, identical size regardless of
    /// glyph width. (Status capsules keep their own shape; they belong to the status stack.)
    private func cornerGlyph(_ name: String) -> some View {
        Image(systemName: name).modifier(CaptureControlCircle())
    }

    /// The door to the Dark Room, always there (Mark, 2026-11-13: "I keep finding myself wanting to go
    /// into the dark room when I'm on that screen"). Beside Preferences, between it and the status panel's
    /// lock, wearing the tray glyph Preferences uses for the same room. The status pill still opens it
    /// while something is developing; this door is there for every shot, including long-finished ones.
    private var darkRoomButton: some View {
        Button { showingDarkRoom = true } label: { cornerGlyph("tray.full") }
            .accessibilityLabel("Dark Room")
            .accessibilitySortPriority(20)   // after Photos (VoiceOver walk, 2026-12-18)
            // The long-press large view on the BUTTON, where the finger is: on the glyph inside the label it never
            // appeared (held 10 s at the largest text size on the phone, 2026-11-15; last night's review, item 9).
            .accessibilityShowsLargeContentViewer { Label("Dark Room", systemImage: "tray.full") }
    }

    /// The live eye's switch: a word, not a symbol (Mark, 2026-12-16: "LIVE" says what it does, and can't be
    /// mistaken for Thomas's eye). Two states told apart by more than color (Apple: "Convey information with
    /// more than color alone"): OFF is an outlined capsule, ON a filled red one with a dot, "● LIVE", like a
    /// recording light. A faint dark fill under the outline keeps it readable over a bright scene.
    private var liveEyeButton: some View {
        Button {
            if live.isOn { live.stop() } else { showingLiveWarning = true }
        } label: {
            HStack(spacing: 5) {
                if live.isOn { Circle().fill(.white).frame(width: 8, height: 8) }
                // Semibold, softly outlined: the heaviest weight and a bright outline made it the loudest thing
                // in the corner even when off (Mark, 2026-12-16, looking at it on the phone).
                Text("LIVE").font(.subheadline.weight(.semibold)).tracking(0.4)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background {
                Capsule().fill(live.isOn ? Self.liveRed : Color.black.opacity(0.35))
            }
            .overlay {
                if !live.isOn { Capsule().strokeBorder(.white.opacity(0.5), lineWidth: 1) }
            }
            .frame(minHeight: 44).contentShape(Rectangle())
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)   // as the corner buttons: stops growing here
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.spokenLive)
        .accessibilitySortPriority(40)   // after the Shutter (VoiceOver walk, 2026-12-18)
        .accessibilityValue(live.isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .accessibilityHint(live.isOn ? "Stops Thomas describing. A two-finger double tap anywhere also stops him."
                           : "Thomas describes what the camera sees, as you point it. A two-finger double tap anywhere also starts him.")
        .accessibilityShowsLargeContentViewer { Text(live.isOn ? "Live, on" : "Live, off") }
    }

    /// "Live" as VoiceOver should say it: rhymes with "five", not "give" (Mark, 2026-12-17: it read the switch
    /// as "to be alive"; with this, he heard it right). The pronunciation rides along as IPA; a braille display
    /// still shows "Live". One piece of text: joining a second (empty) piece made VoiceOver's item list show
    /// "Live," with a comma. That list ignores the hint and says "liv"; Mark accepted that to keep the name.
    static var spokenLive: Text {
        var word = AttributedString("Live")
        word.accessibilitySpeechPhoneticNotation = "laɪv"
        return Text(word)
    }

    /// The live switch's red: the Dark Room's safelight family.
    static let liveRed = Color(red: 0.86, green: 0.18, blue: 0.14)

    /// Said each time the live eye is turned on (Mark, 2026-12-16: "Thomas is wrong" at times; say so when
    /// this is activated). Wording approved by Mark, 2026-12-16 ("I thought it was perfect").
    static let liveWarning = "Thomas will say what the camera sees, out loud, as you point it. He is sometimes wrong, and he sounds just as sure when he is. Don't rely on him where a mistake could hurt you, such as crossing a street, reading a medicine label, or finding your way."

    /// The live eye's newest words, above the shutter, large, with the speaker switch beside them (Mark,
    /// 2026-12-16: spoken by default; words only for quiet places, switchable without stopping). VoiceOver can
    /// always reach them, to hear the last description again (they were hidden while Thomas spoke, which left
    /// no way back to them: VoiceOver pass, 2026-12-17). VoiceOver doesn't read them as they change: with speech
    /// on Thomas says them, and with speech off silence is what was asked for (Mark, 2026-12-17).
    private var liveWords: some View {
        VStack(spacing: 2) {
        HStack(alignment: .center, spacing: 10) {
            Text(live.words.isEmpty ? (live.phase == .cooling ? "Too hot: paused until it cools" : "Looking…") : live.words)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .animation(.easeOut(duration: 0.2), value: live.words)
            Button { live.speaks.toggle() } label: {
                Image(systemName: live.speaks ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Speak the words")
            .accessibilityValue(live.speaks ? "On" : "Off")
            .accessibilityAddTraits(.isToggle)
        }
        // Signals: open the curtain on what Thomas checks before he looks (off by default; Mark named it 2026-12-18).
        Button { live.showsSignals.toggle() } label: {
            Label("Signals", systemImage: live.showsSignals ? "waveform.path.ecg.rectangle.fill" : "waveform.path.ecg.rectangle")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(live.showsSignals ? 1 : 0.8))
                .padding(.horizontal, 12).frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Signals")
        .accessibilityValue(live.showsSignals ? "On" : "Off")
        .accessibilityHint("Shows what Thomas checks before he looks")
        .accessibilityAddTraits(.isToggle)
        }
        .accessibilitySortPriority(35)   // the live words and their switch, right after Live (VoiceOver walk, 2026-12-18)
        .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 8)
        .frame(maxWidth: 600)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
        .padding(.bottom, 14)
    }

    /// Signals' grid: the squares that changed since Thomas last spoke, over the part of the picture they cover.
    @ViewBuilder
    private var signalsGrid: some View {
        if live.isOn, live.showsSignals, let now = live.nowPrint, let then = live.spokenPrint,
           let rect = lens.pictureRectInPreview {
            SignalsGrid(changes: LiveEye.squareChanges(now, then), rect: rect, mirrored: lens.previewMirrored)
        }
    }

    private var preferencesButton: some View {
        Button { showingPreferences = true } label: { cornerGlyph("slider.horizontal.3") }
            .accessibilityLabel("Preferences")   // the glyph's own name read "Edit"
            .accessibilitySortPriority(10)   // after the Dark Room (VoiceOver walk, 2026-12-18)
            .accessibilityShowsLargeContentViewer { Label("Preferences", systemImage: "slider.horizontal.3") }
    }

    /// Selfie flip — the standard camera-flip loop (its preview mirrors, its photo doesn't; see
    /// `Lens.applyMirroring`). Shown only when there is a second camera to flip to.
    ///
    /// (Tried and taken out, 2026-11-13: on a Mac this corner chose a wide or tall picture by switching
    /// the camera's format, and square layouts used the square format, which shows the most of the
    /// room. Switching formats shortly after launch left the preview black, though photos still came;
    /// the same switch triggered later by hand worked. Not understood yet; see NEXT.md.)
    @ViewBuilder
    private var flipButton: some View {
        // Only when there is a second camera (a Mac's built-in camera is the only one). Without one, an
        // empty space of the same size keeps the shutter centred between the corners. (It used to be the
        // button at opacity 0 with accessibilityHidden, but the accessibility walk of 2026-11-15 still
        // found an invisible "Switch Camera" button in the tree; removing it is the sure way.)
        if lens.canFlip {
            Button { lens.flip() } label: { cornerGlyph("arrow.triangle.2.circlepath.camera") }
                .accessibilityLabel("Switch Camera")
                .accessibilityShowsLargeContentViewer { Label("Switch Camera", systemImage: "arrow.triangle.2.circlepath.camera") }
        } else {
            cornerGlyph("arrow.triangle.2.circlepath.camera").hidden().accessibilityHidden(true)
        }
    }

    /// See what came OUT — opens the Photos app to the shots you've developed. A *stack* of
    /// photos, deliberately different from the single-photo input glyph. It pulses when a shot
    /// lands (`worker.arrivals`), so you learn there's something new to see.
    private var photosButton: some View {
        Button { openPhotos() } label: {
            Image(systemName: "photo.stack")
                .symbolEffect(.bounce, value: worker.arrivals)
                .modifier(CaptureControlCircle())
        }
        .accessibilityLabel("Photos")
        .accessibilitySortPriority(30)   // after Live (VoiceOver walk, 2026-12-18)
        .accessibilityShowsLargeContentViewer { Label("Photos", systemImage: "photo.stack") }
    }

    /// Open the system Photos app. There is no official API for this; `photos-redirect://` is the
    /// long-standing way apps do it, and it's Mark's explicit call — the shots live in the user's
    /// own Photos, not in an in-app gallery that holds their pictures hostage.
    /// (App Review note: this is an undocumented scheme; widely used, but worth watching at
    /// submission.)
    private func openPhotos() {
        // On a Mac (this same app, "Designed for iPad") photos-redirect:// opens nothing; the Mac's
        // Photos app declares `photos` among its URL schemes (its Info.plist, checked 2026-11-13).
        let scheme = ProcessInfo.processInfo.isiOSAppOnMac ? "photos://" : "photos-redirect://"
        if let url = URL(string: scheme) {
            UIApplication.shared.open(url)
        }
    }

    /// The square framing guide — shown only for the square-format layouts (Triptych,
    /// Separate — square), where the photograph is centre-cropped to a square to match the
    /// drawer's shape. It dims everything outside the centred square and outlines it, so you
    /// compose *for the square the crop keeps* rather than being surprised by it later.
    ///
    /// Exact since 2026-11-13: the preview shows the whole picture (aspect-fit), and the square is
    /// drawn inside that picture, so it is the very centre square `Darkroom.centerCropSquare` keeps.
    /// (Before, the preview filled the screen and the guide only approximated the crop.)
    @ViewBuilder
    private var squareGuide: some View {
        // The picture on screen: the camera's whole frame, fitted (aspect-fit, like the preview layer).
        // For the square layouts the part outside the saved square is dimmed INSIDE the picture, so
        // the clear square is exactly the photo's centre square that Darkroom.centerCropSquare keeps
        // (Mark, 2026-11-13: you must always know exactly what is captured).
        if settings.layout.isSquareFormat {
            GeometryReader { geo in
                let picture = AVMakeRect(aspectRatio: CGSize(width: lens.pictureAspect, height: 1),
                                         insideRect: CGRect(origin: .zero, size: geo.size))
                let side = min(picture.width, picture.height)
                let square = CGRect(x: picture.midX - side / 2, y: picture.midY - side / 2,
                                    width: side, height: side)
                ZStack {
                    // Dim the picture outside the square (even-odd: the picture minus the square).
                    Path { p in
                        p.addRect(picture)
                        p.addRect(square)
                    }
                    .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
                    // Outline the square itself, quietly, drawn just INSIDE its edge. Centred on the edge,
                    // half the line fell outside the content: on a Mac (wider than tall, so the square runs
                    // the full height) that half sat in the title bar's strip and showed as a stray line
                    // above every full-window screen (Mark spotted it, 2026-11-13).
                    Path { p in p.addRect(square.insetBy(dx: 0.5, dy: 0.5)) }
                        .stroke(Color.white.opacity(0.55), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
            .ignoresSafeArea()
        }
    }

    /// The zoom factor, said plainly. Principle 2: a real number, not five dots.
    /// Only while it's changing — the capture screen owes you nothing at rest.
    /// One finger on the viewfinder: a tap, a press and hold, or (while the square shows) a drag
    /// for brightness. A pinch's fingers also arrive here; any touch a pinch joined does nothing.
    private var focusGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if touchStart == nil {
                    touchStart = value.startLocation
                    held = false
                    let start = value.startLocation
                    holdTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(600))
                        guard !Task.isCancelled, !pinching else { return }
                        held = true
                        focusUnderFinger(atWindowPoint: start, lock: true)
                    }
                }
                let t = value.translation
                if hypot(t.width, t.height) > 10 { holdTask?.cancel() }
                guard !pinching else { return }
                // Brightness: a mostly vertical drag while the square is up. Up is brighter.
                if focusSquareVisible, lens.focusPoint != nil, abs(t.height) > 10, abs(t.height) > abs(t.width) {
                    if biasAtDragStart == nil { biasAtDragStart = lens.exposureBias }
                    lens.setExposureBias((biasAtDragStart ?? 0) - Float(t.height) / 120)
                }
            }
            .onEnded { value in
                holdTask?.cancel()
                let t = value.translation
                if !pinching, !held, biasAtDragStart == nil, hypot(t.width, t.height) <= 10 {
                    focusUnderFinger(atWindowPoint: value.startLocation, lock: false)
                }
                touchStart = nil
                biasAtDragStart = nil
                pinching = false
            }
    }

    /// The finger is measured in window points and the preview converts them (see
    /// `Lens.previewPoint(fromWindowPoint:)`), so focus and the square land under the fingertip.
    private func focusUnderFinger(atWindowPoint w: CGPoint, lock: Bool) {
        guard let p = lens.previewPoint(fromWindowPoint: w) else { return }
        let accepted = lens.focus(atScreenPoint: p, lock: lock)
#if DEBUG
        lens.lastTouch = ["window": [Double(w.x), Double(w.y)], "preview": [Double(p.x), Double(p.y)],
                          "lock": lock, "accepted": accepted]
#endif
        _ = accepted
    }

    /// Show the square, and let it go after a moment unless focus is locked.
    private func showFocusSquare() {
        focusSquareVisible = true
        focusSquareFade?.cancel()
        focusSquareFade = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, !lens.focusLocked else { return }
            withAnimation(.easeOut(duration: 0.4)) { focusSquareVisible = false }
        }
    }

    /// Apple's yellow square where you tapped, with the sun beside it riding up and down with the
    /// brightness when this camera can change it. Drawn in an edge-to-edge frame, like the square
    /// guide: inside the safe area it landed ~58 points off on a landscape iPhone (measured
    /// 2026-11-13, the Dynamic Island side's inset).
    @ViewBuilder
    private var focusSquare: some View {
        if let p = lens.focusPoint, focusSquareVisible {
            GeometryReader { _ in focusSquareMark.position(p) }
                .allowsHitTesting(false)
                .ignoresSafeArea()
                .accessibilityHidden(true)
        }
    }

    private var focusSquareMark: some View {
        ZStack {
            Rectangle()
                .stroke(Color.yellow, lineWidth: 1.5)
                .frame(width: 76, height: 76)
            if lens.canAdjustExposure {
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.yellow)
                    .offset(x: 54, y: CGFloat(-lens.exposureBias) * 18)
            }
        }
    }

    /// Apple's banner for a press and hold. The next tap clears it.
    private var focusLockBanner: some View {
        Text("AE/AF LOCK")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color.yellow, in: RoundedRectangle(cornerRadius: 4))
            .padding(.bottom, 10)
            .accessibilityLabel("Focus and exposure locked")
    }

    /// Apple's way of writing a zoom: "1x", "2x", "0.5x", "2.4x" (a whole number has no
    /// decimal). The number is already in Apple's scale (`Lens.displayZoom`).
    static func appleZoomLabel(_ z: CGFloat) -> String {
        let tenths = (z * 10).rounded() / 10
        return tenths == tenths.rounded() ? String(format: "%.0f×", tenths) : String(format: "%.1f×", tenths)
    }

    @ViewBuilder
    private var zoomReadout: some View {
        if zoomAnchor != nil {
            Text(Self.appleZoomLabel(lens.displayZoom))
                .font(.footnote.monospacedDigit().weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.black.opacity(0.35), in: Capsule())
                .padding(.bottom, 14)
        }
    }

    // MARK: - Pressing it

    private func shoot() async {
        guard let photograph = await lens.capture() else {
            DarkRoomWorker.shared.noteCouldNotKeepShot()   // said, not silently dropped (review, 2026-11-14)
            AccessibilityNotification.Announcement("Couldn't keep that shot").post()
            return
        }
        // The shutter makes no sound and shows no flash; VoiceOver hears that the shot was taken.
        AccessibilityNotification.Announcement("Shot taken").post()
        await develop(photograph)
    }

    /// The shutter's whole job now: **freeze this shot and hand it to the dark room queue.**
    ///
    /// Reality → perception → re-imagining → Photos still happens — but it happens in the
    /// worker (`DarkRoomWorker`), not here. This function only captures the reality frame to
    /// durable disk, along with a frozen copy of every setting that shapes the result, then
    /// returns instantly. That is the whole point:
    ///
    /// ⭐ THE INVARIANT (Mark, 2026-07-19): *once the shutter fires, nothing you shot is lost
    /// until it is safely in Photos.* The moment `enqueue` returns, the shot survives a crash, a
    /// background, a phone call, a thermal backoff, a memory kill — because it is on disk, and
    /// the worker re-develops anything it finds there. A shot's only exit is a successful save.
    ///
    /// The old inline pipeline (see → draw → composite → save, all through `ModelLane`) moved
    /// wholesale into the worker; the serialization and never-two-heavy-ops-at-once guarantee it
    /// gave are unchanged, because the worker runs through the very same lane.
    private func develop(_ photograph: CGImage) async {
        // Freeze this shot's settings and its capture place, write it to durable disk, and wake the
        // worker — all through the one shared intake (`DarkRoomWorker.enqueue`), which the Dark
        // Room's "load a picture" uses too, so both doors develop a shot identically. The place is
        // stamped now so the footer testifies to where it was taken even if it develops hours later.
        await worker.enqueue(photograph, place: place.placeStamp)
    }
}

// Copied verbatim from Hal (Hal Universal/ChatViews.swift, 2026-11-13) at Mark's request: on the Mac the
// Preferences and Dark Room cards were small fixed cards in a big window; Hal solved it this way.
extension View {
    /// Full screen on a Mac AND on an iPad. On the iPad a sheet is a small card floating in the middle of a big
    /// black screen (seen on the iPad Pro 13-inch, 2026-11-15; Mark: "They look small on the iPad"), so the iPad
    /// opens these screens filling the screen, as the Mac does. Constant for the process, so the presentation
    /// never flips. iPhone keeps the sheet.
    var fillsTheScreen: Bool {
        ProcessInfo.processInfo.isiOSAppOnMac || UIDevice.current.userInterfaceIdiom == .pad
    }

    /// Presents `content` as a sheet on iPhone/iPad, but as a window-filling full-screen cover on a
    /// "Designed for iPad" Mac (2026-08-05 Mac resizability). On Mac a `.sheet` is a fixed-size
    /// floating card that ignores the window; a `.fullScreenCover` fills the window and resizes
    /// with it, giving a modal container the same resizability as the main window. The
    /// isiOSAppOnMac value is constant for the process, so this `if` picks one presentation once at
    /// view-build time and never flips — the presentation identity stays stable. Same binding and
    /// onDismiss in both cases; each container keeps its own dismiss control (Done, or Cancel/Save).
    @ViewBuilder
    func macResizablePresentation<PresentedContent: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> PresentedContent
    ) -> some View {
        if fillsTheScreen {
            self.fullScreenCover(isPresented: isPresented, onDismiss: onDismiss, content: content)
        } else {
            self.sheet(isPresented: isPresented, onDismiss: onDismiss, content: content)
        }
    }
}

// Thomas's addition, written to match Hal's modifier above: the same idea for a screen opened FOR an
// item (the license screen opens for one model). On the Mac the license card sized itself to its
// scrolling text; in a small window the card and the window kept re-measuring each other until macOS
// aborted ("more Layout Window passes than there are views in the window", reproduced twice,
// 2026-11-13); the square's numbers card did the same. A window-filling cover has no size to
// negotiate. iPhone keeps the sheet; iPad fills the screen too (see `fillsTheScreen`).
extension View {
    @ViewBuilder
    func macResizablePresentation<Item: Identifiable, PresentedContent: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> PresentedContent
    ) -> some View {
        if fillsTheScreen {
            self.fullScreenCover(item: item, onDismiss: onDismiss, content: content)
        } else {
            self.sheet(item: item, onDismiss: onDismiss, content: content)
        }
    }
}

/// What Thomas calls the device it runs on, in words people read ("your Mac", "this iPad"). Thomas runs
/// on iPhone, iPad and (as the same app) on a Mac, and its messages said "phone" everywhere (found on the
/// Mac, 2026-11-13). `deviceKind` is copied verbatim from Hal 4 (Sources/HalKit/BuildIdentity.swift).
nonisolated enum ThisDevice {
    /// WHICH KIND OF DEVICE THIS HAL IS RUNNING ON: "Mac", "iPhone" or "iPad". The one place that says it: the prompt's
    /// "Device:" line, the send's log line and every door's reply read it. It names the KIND, never the person's own name
    /// for the device, which is theirs. Hal runs on a Mac as an iPad app, so the Mac is asked first (an iPad app on a Mac
    /// reports an iPad's screen). The hardware name is read from the system without UIKit, which HalKit does not import;
    /// in the Simulator the system names the simulated device in its environment.
    public nonisolated static var deviceKind: String {
        if ProcessInfo.processInfo.isiOSAppOnMac { return "Mac" }
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var bytes = [UInt8](repeating: 0, count: size)
        sysctlbyname("hw.machine", &bytes, &size, nil, 0)
        let machine = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
            ?? String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        if machine.hasPrefix("iPad") { return "iPad" }
        return machine.hasPrefix("iPhone") ? "iPhone" : "Mac"
    }
}

/// Asking for an App Store rating, Apple's way (Studio Analytics and Mark, 2026-11-15: none of the studio's apps
/// had ever asked, and a product page with no stars reads as untested). `requestReview` is Apple's own prompt: the
/// system shows it at most three times a year per person and decides itself whether to show it at all, and it tells
/// the app nothing back, so nothing here depends on whether it appeared. The rules:
/// - never at launch, never after an error, never beside anything that steers the answer;
/// - only after something has gone well, while the person is looking at results rather than about to shoot: at
///   least three shots have developed, and they have just closed the Developer Tray on a finished shot, or a shot
///   has just finished developing while they watch the Dark Room (`DarkRoomView` asks, if no shot is stuck). Not on
///   the way back to the camera: that is when someone is about to shoot (Studio Analytics, 2026-11-15);
/// - at most once per app version, on top of Apple's own limit.
enum ReviewAsk {
    private static let completedKey = "reviewAsk.completedShots"
    private static let askedVersionKey = "reviewAsk.askedVersion"
    private static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    /// Shots that have finished developing and landed in Photos, ever (counted by `DarkRoomWorker`).
    static var completedShots: Int { UserDefaults.standard.integer(forKey: completedKey) }

    static func shotDeveloped() { UserDefaults.standard.set(completedShots + 1, forKey: completedKey) }

    /// Three shots developed, and not yet asked in this version.
    static var mayAsk: Bool {
        completedShots >= 3 && UserDefaults.standard.string(forKey: askedVersionKey) != version
    }

    static func markAsked() { UserDefaults.standard.set(version, forKey: askedVersionKey) }
}

// ==== LEGO END: 18 CameraView (The Sacred Screen) ====

// ==== LEGO START: 19 Seer (Which Eye Is Loaded) ====

/// Which machine is doing the seeing.
///
/// A camera has one film in it at a time. This is that — chosen before you raise the
/// camera, then out of your hands. There are two *kinds* of eye and they are genuinely
/// different animals: Apple's built-in model is obedient but nearly blind and has a filter
/// that stops images at the door; the MLX eyes (Qwen, and any other VLM you load) see far
/// more, have no filter at all, and largely ignore the system prompt. Preferences lets you
/// load any of them. None is "better" — that's not ours to say (Principle 3).
///
/// `.apple` is the one built-in special case; `.mlx(repoID:)` is any downloadable VLM,
/// named by its shared-store repo id — so the id rides *inside* the value and a shot frozen
/// with a given eye re-develops with that same eye, even if the live eye later changes.
nonisolated enum Seer: Hashable, Sendable {
    case apple
    case mlx(repoID: String)

    /// The canonical string spelling — one form used for persistence (`UserDefaults`), for
    /// the frozen `ShotConfig` (`Codable`), and for the antenna. `init(token:)` stays
    /// back-compatible: an install that saved the old `"qwen"`/`"afm"` raw values still
    /// decodes to the right eye.
    var token: String {
        switch self {
        case .apple:       return "apple"
        case .mlx(let id): return id
        }
    }

    init(token: String) {
        switch token {
        case "apple", "afm", "":  self = .apple
        case "qwen":              self = .mlx(repoID: Qwen.repo)   // legacy alias for the old rawValue
        default:                  self = .mlx(repoID: token)
        }
    }

    /// The catalog id this eye corresponds to — `"apple"`, or the MLX repo id. Used to line
    /// the selected eye up against a `CameraModel` in the library and the About screen.
    var modelID: String { token }

    var name: String {
        switch self {
        case .apple:       return "Apple Intelligence"
        case .mlx(let id): return ModelCatalog.model(id: id)?.displayName ?? id
        }
    }

    /// Whether this eye can be loaded right now.
    var isAvailable: Bool {
        switch self {
        case .apple:       return Readiness.current.isReady
        case .mlx(let id): return MLXEyeLoader.isAvailable(id)
        }
    }

    /// The image is already upright — see `uprighted`. No orientation to pass.
    ///
    /// The prompt and temperature come from Settings, so every eye is handed exactly the
    /// same instructions — the only variable is the machine.
    @MainActor
    func look(at image: CGImage, systemPrompt: String, temperature: Double) async -> Perception {
        switch self {
        case .apple:
            // Retry-on-block: the filter never saw the picture, so there's no perception
            // to respect — only a bouncer to get past. See `lookWithRetry`.
            var eye = Eye.plain
            eye.systemPrompt = systemPrompt
            eye.temperature = temperature
            return await eye.lookWithRetry(at: image).best
        case .mlx(let id):
            // No retry: there is no filter to get past.
            return await MLXVLMEye(repoID: id, systemPrompt: systemPrompt, temperature: temperature).look(at: image)
        }
    }

    /// The same eye that saw, restating its words in fewer of them — dispatched to whichever
    /// eye is loaded (purity of the chain: Mark, 2026-07-16, *"model who sees is the same model
    /// who condenses"*). Its own compression instruction, so the user's Layer 2 doesn't apply
    /// here. Returns nil on failure; `Shot` then hands the full words on under the hard cap.
    @MainActor
    func condense(_ text: String, toAtMostWords maxWords: Int, systemPrompt: String, temperature: Double) async -> String? {
        switch self {
        case .apple:
            var eye = Eye.plain
            eye.systemPrompt = systemPrompt
            eye.temperature = temperature
            return await eye.condense(text, toAtMostWords: maxWords)
        case .mlx(let id):
            return await MLXVLMEye(repoID: id, systemPrompt: systemPrompt, temperature: temperature).condense(text, toAtMostWords: maxWords)
        }
    }
}

/// Persisted as a single string (`token`) rather than by synthesized case-keys, so the
/// on-disk form is the stable, human-legible spelling shared with `UserDefaults` and the
/// antenna — and so an old `"qwen"` value survives the upgrade. Custom because `.mlx` carries
/// an associated value, so there is no free `String` raw value to lean on.
extension Seer: Codable {
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        self = Seer(token: try c.decode(String.self))
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(token)
    }
}

// ==== LEGO END: 19 Seer (Which Eye Is Loaded) ====
