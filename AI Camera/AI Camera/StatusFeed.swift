//
//  StatusFeed.swift
//  AI Camera
//
//  The annunciator: one place the whole app posts passive status to, one panel that renders it,
//  in the upper-left of the capture screen.
//
//  The name in code is plain (`StatusFeed`) so any open-source reader gets it at a glance. The
//  idea behind it is an *annunciator*, an instrument's panel of small labelled lights that come
//  on only when their condition holds (a camera is an instrument, so the metaphor fits). It's
//  kept as a comment rather than a class name because the likely readers of a SwiftUI camera repo
//  skew app-dev, and "annunciator" is aviation and industrial vocabulary.
//
//  WHY ONE FEED AND NOT THREE INDICATORS (Mark, 2026-07-20). Developing, thermal and (until
//  2026-12-16, when Mark removed it) the privacy lock all wanted the same corner of the same screen. Building three bespoke indicators that each reach for
//  that corner is three fragile things to keep from colliding. Instead there is ONE feed: a
//  producer publishes a small message under its own `kind`, the panel renders whatever is
//  currently active. Adding a fourth status later costs a `publish(...)` call, not a fourth
//  widget. It is growth-agnostic by construction (CLAUDE.md, "Constraints go in code").
//
//  "Only when relevant" is inherent, not a rule to remember: a message is on screen exactly while
//  its condition holds (a producer publishes when the condition starts and clears when it ends),
//  so the corner is quiet most of the time. Passive status, no controls: this honors the
//  sacred-and-dumb capture screen (the rule was never "nothing on screen," it is "no
//  configuration here").
//

import SwiftUI

// ==== LEGO START: 33 StatusFeed (The Annunciator) ====

/// One status light on the panel, a small value, deliberately free of behavior so the logic that
/// decides *whether* to show it can be reasoned about (and tested) apart from how it looks.
///
/// A message is keyed by its `kind`: a producer owns its kind and there is at most one message per
/// kind on the panel at a time (publishing again replaces it). The optional `tap` names an action
/// the *renderer* interprets, so the message stays a pure value and the view decides what a tap
/// does. That keeps `StatusMessage` `Equatable` (a stored closure would not be).
nonisolated struct StatusMessage: Identifiable, Equatable {

    /// The families. `rawValue` also fixes the panel's top-to-bottom order (lower first), so the
    /// order is stable no matter what sequence the producers happen to publish in.
    ///
    /// There is ONE dark-room family, not separate developing/thermal/blocked pills (Mark,
    /// 2026-07-21): a single pill speaks for the whole condition of the dark room, in five states —
    /// cooling down, paused, developing N, N blocked, or (nothing to report) gone. The worker decides
    /// which by precedence; see `DarkRoomWorker.syncStatusFeed`.
    enum Kind: Int, CaseIterable { case darkRoom = 1, hand = 2, nudge = 3 }

    /// What a tap does. An enum, not a closure, so the message stays a value; the renderer maps
    /// each case to a behavior (open the Dark Room, or explain the preparation).
    enum Tap: Equatable { case openDarkRoom, explainPreparation, openHandSetup }

    let kind: Kind
    /// An SF Symbol name, or `nil` when a spinner stands in for the icon.
    var icon: String?
    /// Show a small activity spinner instead of an icon. The developing message uses this, the
    /// same understated spinner the old developing toast had.
    var showsSpinner: Bool = false
    var text: String
    var tap: Tap? = nil

    var id: Kind { kind }

    // MARK: - Factories (each producer's message, in one place)

    // The one dark-room pill, in its states. All are `.darkRoom` and all open the Dark Room on tap;
    // the worker publishes exactly one at a time by precedence (cooling > developing > blocked),
    // and clears the family when there is nothing to report so the pill disappears.

    /// State 1 - cooling down: the queue is holding until the phone cools. A thermometer, not a
    /// spinner, because this is a deliberate pause, not active work; the thermometer (rather than a
    /// snowflake) keeps it consistent with Hal's thermal indicator across the studio. Highest
    /// precedence: when the phone is hot this is *why* nothing is progressing, so it speaks over the count.
    /// Photos access refused: shots wait, and the Dark Room shows how to allow it.
    static let photosRefused = StatusMessage(kind: .darkRoom,
                                             icon: "photo.badge.exclamationmark",
                                             text: "Can't save to Photos",
                                             tap: .openDarkRoom)

    /// A press that couldn't be kept (an empty frame, or no room to store it). Shown for a few seconds.
    static let couldNotKeep = StatusMessage(kind: .darkRoom,
                                            icon: "exclamationmark.circle",
                                            text: "Couldn't keep that shot",
                                            tap: .openDarkRoom)

    static let cooling = StatusMessage(kind: .darkRoom,
                                       icon: "thermometer.high",
                                       text: "Cooling down…",
                                       tap: .openDarkRoom)

    /// State 2 - mixing the developer: the hand is loading before the first draw step. On a normal
    /// shot this is a beat; on the FIRST-ever Core ML draw it is the one-time ~190 s Neural-Engine
    /// compile, which would otherwise sit under a plain "Developing" and read as a hang. A flask, in
    /// character with the darkroom metaphor, tells the user this is one-time setup, not a stall. It
    /// flips to "Developing" the instant the first denoising step fires. Ranks just under cooling and
    /// paused, above the plain developing count (it IS the develop, in its setup phase).
    static let mixing = StatusMessage(kind: .darkRoom,
                                      icon: "flask.fill",
                                      text: "Mixing the developer…",
                                      tap: .openDarkRoom)

    /// The next shot is waiting for the model lane (behind a preparation): not developing yet.
    static func waitingToDevelop(count: Int) -> StatusMessage {
        StatusMessage(kind: .darkRoom,
                      icon: "hourglass",
                      text: count == 1 ? "Waiting to develop" : "\(count) waiting to develop",
                      tap: .openDarkRoom)
    }

    /// State 3 — developing N: shots actively in the bath. A spinner, no icon, echoing the toast
    /// Mark called "beautiful and understated." Singular when there's one.
    static func developing(count: Int) -> StatusMessage {
        StatusMessage(kind: .darkRoom,
                      icon: nil,
                      showsSpinner: true,
                      text: count == 1 ? "Developing" : "Developing \(count)",
                      tap: .openDarkRoom)
    }

    /// State 3 — N blocked: shots held because a model they need isn't installed. A warning
    /// triangle. Shown only when nothing is developing (blocked shots are the whole story).
    static func blocked(count: Int) -> StatusMessage {
        StatusMessage(kind: .darkRoom,
                      icon: "exclamationmark.triangle.fill",
                      // Not "blocked": that is also the word for Apple's safety filter (review, 2026-11-14).
                      // Says what the number counts (Mark, 2026-12-17: "I'm also not sure what one means in that
                      // context").
                      text: count == 1 ? "1 shot waits for a model" : "\(count) shots wait for a model",
                      tap: .openDarkRoom)
    }

    /// State 4 — paused: the user paused the queue while shots are waiting, so nothing develops on
    /// purpose. Ranks above developing/blocked (it is why they aren't moving), below cooling.
    /// State 4b - waiting for live: shots taken while the live eye is on develop when it goes off (Mark,
    /// 2026-12-17). The hourglass, not pause: nobody paused anything, it's waiting its turn.
    static func waitingForLive(count: Int) -> StatusMessage {
        StatusMessage(kind: .darkRoom,
                      icon: "hourglass",
                      text: count == 1 ? "1 shot develops after live" : "\(count) shots develop after live",
                      tap: .openDarkRoom)
    }

    static let paused = StatusMessage(kind: .darkRoom,
                                      icon: "pause.fill",
                                      text: "Paused",
                                      tap: .openDarkRoom)
}

/// The single source of truth for what the annunciator is currently showing. Producers publish and
/// clear their own kind; the panel observes `messages`. `@MainActor` because every producer and the
/// renderer are already on the main actor, so no hop is ever needed.
@MainActor
@Observable
final class StatusFeed {
    static let shared = StatusFeed()
    private init() {}

    /// The active messages, held in `Kind` order (see `Kind.rawValue`). Never more than one per
    /// kind.
    private(set) var messages: [StatusMessage] = []

    /// Show `message`, replacing any current message of the same kind. A no-op if an identical
    /// message is already up, so a producer can over-call cheaply (the dark room worker publishes on
    /// every count change).
    func publish(_ message: StatusMessage) {
        if let i = messages.firstIndex(where: { $0.kind == message.kind }) {
            guard messages[i] != message else { return }
            messages[i] = message
        } else {
            messages.append(message)
            messages.sort { $0.kind.rawValue < $1.kind.rawValue }
        }
    }

    /// Take a kind's message off the panel (its condition ended). Idempotent.
    func clear(_ kind: StatusMessage.Kind) {
        messages.removeAll { $0.kind == kind }
    }
}

// MARK: - The panel

/// The upper-left panel: a quiet vertical stack of capsules, one per active message. Empty (and so
/// invisible) whenever nothing is active, which is most of the time.
///
/// The developing and thermal families are pushed by `DarkRoomWorker` directly and the preparation
/// pill by `HandPreparation`; the panel only renders. (It also hosted the privacy lock's producer
/// until 2026-12-16; see PrivacyMonitor.swift's history.)
struct StatusFeedView: View {
    /// Opens the Dark Room. The camera screen owns the one Dark Room sheet, so the pill, the camera's
    /// Dark Room button and the antenna all open the same screen (2026-11-13, when the button arrived).
    let onOpenDarkRoom: () -> Void
    /// Opens the hand's setup (the one-time nudge, GettingStarted.swift). The camera screen owns that sheet.
    var onSetUpHand: () -> Void = {}

    @State private var feed = StatusFeed.shared
    @State private var showingPreparation = false
    #if DEBUG
    /// The antenna's UI bridge, so `POST /open preparing` opens the card through the pill's own state.
    /// DEBUG-only. (The Dark Room verbs are honored by `CameraView`, which owns that sheet.)
    @State private var antennaBridge = AntennaUIBridge.shared
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(feed.messages) { message in
                capsule(for: message)
            }
        }
        #if DEBUG
        // Human-parity: the antenna's preparing verb opens the card through the pill's own state.
        .onChange(of: antennaBridge.tapPreparingPill) { _, want in
            if want { showingPreparation = true; antennaBridge.tapPreparingPill = false }
        }
        // Human-parity "back to capture": a person taps outside an open popover to close it.
        .onChange(of: antennaBridge.closePopovers) { _, _ in
            showingPreparation = false
        }
        #endif
    }

    /// One capsule. Tappable only if the message names a tap action; otherwise a plain label.
    @ViewBuilder
    private func capsule(for message: StatusMessage) -> some View {
        switch message.tap {
        case .openDarkRoom:
            Button { onOpenDarkRoom() } label: { capsuleBody(message) }
                .buttonStyle(.plain)
                .accessibilityShowsLargeContentViewer { Label(message.text, systemImage: message.icon ?? "tray.full") }
        case .explainPreparation:
            // The "Preparing for shooting" pill opens the same card the Model Library row shows: the
            // real stage, the clock, and "Keep Thomas open until it finishes" (Mark, 2026-11-13). It
            // closes on its own when the preparation ends, because the pill it hangs from goes away.
            Button { showingPreparation = true } label: { capsuleBody(message) }
                .buttonStyle(.plain)
                .accessibilityShowsLargeContentViewer { Label(message.text, systemImage: "hourglass") }
                .popover(isPresented: $showingPreparation) {
                    // Without the heading the pill above already shows, on a solid dark card in a lighter gray (Mark,
                    // 2026-11-15). 0.72 white on the card is about 8 to 1, over Apple's 4.5 minimum (phone audit,
                    // 2026-11-15; this gray came from the privacy popover, removed with the lock 2026-12-16).
                    HandPreparationCard(repoID: HandPreparation.shared.repoID ?? Settings.shared.selectedDrawer,
                                        showsHeading: false, textGray: Color(white: 0.72))
                        .padding(16)
                        .frame(width: 300)
                        .presentationCompactAdaptation(.popover)
                        .environment(\.colorScheme, .dark)
                        .presentationBackground(Color(white: 0.11))
                }
        case .openHandSetup:
            Button { feed.clear(.nudge); onSetUpHand() } label: { capsuleBody(message) }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the hand's setup.")
                .accessibilityShowsLargeContentViewer { Label(message.text, systemImage: "paintbrush.pointed") }
        case .none:
            capsuleBody(message)
        }
    }

    private func capsuleBody(_ message: StatusMessage) -> some View {
        HStack(spacing: 7) {
            if message.showsSpinner {
                ProgressView().tint(.white).scaleEffect(0.7)
            } else if let icon = message.icon {
                // A glyph-only message (the privacy lock was one, until 2026-12-16) at the corner buttons' icon
                // size: at the pills' text size it looked small beside them (Mark, 2026-11-15).
                Image(systemName: icon).font(message.text.isEmpty ? .title3 : .footnote.weight(.semibold))
            }
            // A glyph-only message carries no text: the glyph is the whole message.
            if !message.text.isEmpty {
                Text(message.text)
                    .font(.footnote.weight(.medium))
            }
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.black.opacity(0.35), in: Capsule())
        // Stops growing at the largest standard size, as the camera's corner buttons do: past it the old lock
        // alone grew while the corners didn't, and "Preparing for shooting" became a bubble over the middle of the
        // viewfinder, broken mid-word (seen on Mark's phone at the largest text size, 2026-11-15). A long press
        // shows it large (set on each button below); a tap opens its popup, which grows all the way (the cap is
        // on the capsule's drawing only, so the popups attached to the buttons don't inherit it).
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

/// The uniform round chrome for the capture-screen corner controls (Preferences, flip, Photos). A
/// FIXED circle: identical size no matter which SF Symbol sits in it. This matters because SF Symbols
/// are not fixed-width like a monospace font — each has its own bounding box — so without a fixed frame
/// every control would hug its own glyph and come out a different width. The dark disc also lifts a
/// glyph off a bright viewfinder, where a bare white icon can vanish.
///
/// Status capsules ("Developing…", "Cooling") are not corner controls and keep their own capsule
/// shape (Mark, 2026-07-28, about the privacy lock that lived among them until 2026-12-16).
struct CaptureControlCircle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.title3)
            .foregroundStyle(.white.opacity(0.85))
            .frame(width: 44, height: 44)
            .background(.black.opacity(0.35), in: Circle())
            .contentShape(Circle())
            // The camera's buttons are fixed circles, like a camera body's. At the largest text sizes the glyph
            // outgrew its circle and the top corner's two collided (largest-size check, 2026-11-15), so the
            // glyph stops growing at the largest standard size; a long press shows it large, Apple's way for
            // fixed bar controls. (That long-press view is set on each Button in CameraView, where the finger is;
            // set here, on the glyph, it never appeared: 2026-11-15.)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

// ==== LEGO END: 33 StatusFeed (The Annunciator) ====
