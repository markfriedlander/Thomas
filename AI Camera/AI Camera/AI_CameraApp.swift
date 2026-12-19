// ==== LEGO START: 1 App Entry ====
//
//  AI_CameraApp.swift — AI Camera's entry point.
//
//  A camera whose film is language. See CLAUDE.md for what that means and
//  HISTORY.md for why every decision below was made the way it was.
//
//  ============================================================
//  MASTER LEGO INDEX
//  Every source file and every LEGO block, in canonical order.
//  Blocks form a single gapless sequence, numbered from 1.
//  scripts/validate_lego.py keeps this index honest against the real
//  markers — run it after touching any block boundary.
//  ============================================================
//
//  AI_CameraApp.swift
//    1  App Entry
//
//  Seeing.swift
//    2  Perception (What The Machine Did)
//    3  Readiness (Whether The Machine Can See)
//    4  Eye (How The Machine Looks)
//    5  Measuring What A Look Costs
//
//  ContentView.swift
//    6  ContentView (Steel-Thread Scaffolding)
//    7  PerceptionView (Showing What The Machine Did)
//    8  The Orientation Trap
//
//  ModelLane.swift
//    9  The Model Lane (Serialization + Settle)
//
//  Services/LocalAPI/LocalAPIServer.swift
//   10  The Antenna (Class, Token, Address)
//   11  HTTP Plumbing (Parse, Respond)
//   12  Routes (Dispatch)
//
//  Camera.swift
//   13  Lens (Capture)
//   14  Place (Reality's Receipt)
//
//  Qwen.swift
//   15  The MLX Eye (Load Any VLM)
//
//  Developing.swift
//   16  The Darkroom (Compositor)
//
//  CameraView.swift
//   17  Viewfinder
//   18  CameraView (The Sacred Screen)
//   19  Seer (Which Eye Is Loaded)
//
//  Preferences.swift
//   20  Settings (What The Camera Is Loaded With)
//   21  PreferencesView (The Film Drawer)
//
//  ProcessMemoryGuard.swift
//   22  ProcessMemoryGuard (Load-Time Memory Headroom)
//
//  MLXModelDownloader.swift
//   23  The Downloader (Fetching Weights)
//
//  ModelCatalog.swift
//   24  Model Catalog (What The Camera Can Load)
//
//  ModelLibraryView.swift
//   25  ModelLibraryView (The Model Library)
//
//  Drawing.swift
//   26  The Hand (Frame 3 — Drawing From Words)
//
//  Shot.swift
//   27  The Shot (One Press, All Three Frames)
//
//  Upscaler.swift
//   28  The Upscaler (Making The Drawing Bigger)
//
//  TAESD.swift
//   29  TAESD (A Tiny, Low-Memory Decoder For The Drawing)
//
//  About.swift
//   30  About (Who Made This, And On Whose Shoulders)
//
//  ThermalGovernor.swift
//   31  ThermalGovernor (Backing Off When The Phone Runs Hot)
//
//  DarkRoomQueue.swift
//   32  The Dark Room Queue (Durable Developing)
//
//  StatusFeed.swift
//   33  StatusFeed (The Annunciator)
//
//  PrivacyMonitor.swift
//   34  PrivacyMonitor (Network And Location, Watched)
//
//  DarkRoomView.swift
//   35  The Dark Room Screen (The Developing Queue)
//
//  CoreMLDrawer.swift
//   36  The CoreML Hand (Frame 3 On The Neural Engine)
//  DeveloperTray.swift
//   37  The Developer Tray (Trace, Contact Sheet, Flipbook)
//   38  The Developer Tray Screen (Watch It Develop)
//
//  EyeWorkings.swift
//   39  The Eye's Workings (The Numbers, And Where Each Word Looked)
//
//  NegativeStore.swift
//   40  The Negatives (Recent Shots, Kept For The Tray)
//
//  HandPreparation.swift
//   41  Preparing The Hand (Download, Then Prepare)
//
//  Guide.swift
//   42  MarkdownView (Block-Level Markdown Renderer)
//   43  GuideReaderView (The Thomas Guide, In-App)
//
//  LiveEye.swift
//   44  The Live Eye (Looking And Speaking As You Point)
//  GettingStarted.swift
//   45  Getting Started (Welcome, Setting Up The Hand, The Nudge)
//  LiveSignals.swift
//   46  Signals And The Diary (The Live Eye, Curtain Open)
//
//  Created by Mark Friedlander on 7/14/26.
//

import SwiftUI
import UIKit
import SharedModelStoreKit

/// Bridges the one UIKit lifecycle method SwiftUI doesn't expose.
///
/// **Without this, background downloads silently never finish.** A 1.75 GB model does not
/// download while the user watches — they leave, iOS suspends or outright terminates the
/// app, and the transfer continues in the OS. When it lands, iOS **relaunches the app** and
/// calls `handleEventsForBackgroundURLSession` to say so. SwiftUI's `App` lifecycle has no
/// equivalent hook, so a pure-SwiftUI app has no way to hear it: the download completes and
/// nothing is ever told. `UIApplicationDelegateAdaptor` is the only bridge.
///
/// Lifted from Hal's `HalAppDelegate` — **only this one method.** Hal's delegate also does
/// embedding-backend crash guards, maintenance GC, and an `MLX_METAL_GPU_ARCH` workaround
/// that are Hal's own history, not ours. See the note in NEXT.md about that env var; it is
/// a real open question and not one to answer by copying on a hunch.
final class CameraAppDelegate: NSObject, UIApplicationDelegate {

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        cameraLog("DOWNLOAD: app woken by iOS for background session id=\(identifier)")
        if identifier == BackgroundDownloadCoordinator.backgroundSessionID {
            // Hand it to the coordinator; it calls this back once every queued completion
            // callback has been processed. Calling it early tells iOS we're done when we
            // aren't, and it stops delivering.
            BackgroundDownloadCoordinator.shared.backgroundCompletionHandler = completionHandler
        } else {
            // Not our session. Answer immediately — iOS blocks waiting on this.
            completionHandler()
        }
    }
}

@main
struct AI_CameraApp: App {

    @UIApplicationDelegateAdaptor(CameraAppDelegate.self) var appDelegate

    /// Backgrounding is the moment iOS decides who to kill.
    ///
    /// A camera holding 1.75 GB of Qwen while the user reads a text message is a prime
    /// jetsam target — it comes back dead, or not at all. Hal has unloaded on background
    /// for years; AI Camera shipped without it because `unload()` was a stub nobody
    /// called. Wired here, at app level, for the same reason the antenna is: a view can
    /// stop being shown and take its lifecycle hooks with it silently. There is no view
    /// this can be orphaned from.
    @Environment(\.scenePhase) private var scenePhase

    /// Runs before anything can touch the shared model store, which is why `configure` lives
    /// here and must be the FIRST line. It points `SharedModelStore` at the family App Group;
    /// without it the store silently falls back to per-app Caches and cross-app sharing (adopting
    /// Hal's and Posey's already-downloaded models) stops working, with no error in Release. The
    /// package logs a one-time warning if this is ever missed, but the fix is to not miss it.
    /// Ships in every build.
    ///
    /// The antenna start stays DEBUG-only inside. It used to auto-start in `ContentView.onAppear`,
    /// then CameraView became the root and it silently never started, so it lives at app level now
    /// (no view to orphan it from). Compiled out of Release entirely.
    init() {
        SharedModelStore.configure(appGroupID: "group.com.MarkFriedlander.aifamily")
        // Network and Location are watched from launch, so the download sheet's cellular line and
        // Preferences' Location line read real values the first time they show.
        PrivacyMonitor.shared.start()
        // Heavy work checks this between steps, so nothing runs on the GPU once the app is leaving.
        ForegroundGate.start()
        // ⭐ AI Camera's OWN curated pin — the CoreML SD-2.1 drawer (the Neural-Engine hand). Only
        // this app uses it, so it registers its own pin rather than waiting on the shared baseline
        // (the package is built for exactly this: "the family relies on the baseline; an outside
        // consumer registers its own"). MUST run before the sweep below and before any download or
        // identity resolution reads `pinnedRevisions`. Re-registering the same SHA is a no-op; a
        // conflicting SHA is refused loudly, so promoting it to the baseline later stays safe.
        // Verified against the model card 2026-07-26 (ModelCatalog.coreMLSD21).
        SharedModelStore.registerPinnedRevisions([
            ModelCatalog.coreMLSD21.id: "dca5f2fda9c5143c71aded72bbb4ce39f3c2cc9c"
        ])
        // ⛔ PRE-WARM AT LAUNCH DISABLED 2026-07-27 — it was crash-looping the app.
        //
        // Running the CoreML load + Neural-Engine warm-up as the app's FIRST work turned out to kill
        // the app under memory pressure before it could finish starting (iOS jetsam, which on screen
        // looks exactly like the app "backgrounding" — Mark's diagnosis, and it fits every earlier
        // "it went to the background again"). On-demand CoreML draws from a real shot are fine
        // (measured); it's specifically warming DURING launch that's fatal. `CoreMLDrawer.prewarm`
        // is kept intact and correct — it just isn't auto-triggered here anymore. A safe re-enable
        // (deferred well past launch, gated on memory / a settled foreground) is parked in NEXT.
        //
        // Task.detached(priority: .userInitiated) { await CoreMLDrawer.shared.prewarm(repoID: ModelCatalog.coreMLSD21.id) }
        // NotificationCenter.default.addObserver(forName: .mlxModelDidDownload, object: nil, queue: nil) { note in
        //     guard (note.userInfo?["modelID"] as? String) == ModelCatalog.coreMLSD21.id else { return }
        //     Task { await CoreMLDrawer.shared.prewarm(repoID: ModelCatalog.coreMLSD21.id) }
        // }
        // Version-safety, no-orphans: once per launch, reap any superseded plain
        // (pre-version) model copies this app still claims. Off-main — it's file
        // I/O on a coordinated store, no business on the launch thread — and after
        // configure(), which the store requires before any access. See
        // sweepSupersededPlainCopies (ModelCatalog.swift) for why all three apps run it.
        Task.detached { sweepSupersededPlainCopies() }
        // One-time reclaim: the 2026-07-26 CoreML evaluation spike stored its ~1 GB model at
        // <Application Support>/coreml-spike/, outside the shared store and in a flattened layout
        // the production CoreML hand can't use. The spike is gone now (its guts are in CoreMLDrawer);
        // this deletes its orphaned model so it doesn't sit on the phone wasting space. A no-op once
        // it's gone, and on any device that never ran the spike.
        Task.detached { reapCoreMLSpikeLeftovers() }
        // Clear any half-finished preparation an interruption left in Caches, before any model loads
        // (HandPreparation.swift). Then: when the Core ML hand finishes downloading, prepare it right
        // away as the second half of the download (Mark, 2026-11-12), instead of in the middle of a
        // shot. Not at launch itself: see the PRE-WARM note above; the download completes long after.
        Task.detached { reapInterruptedPreparations() }
        NotificationCenter.default.addObserver(forName: .mlxModelDidDownload, object: nil, queue: .main) { note in
            guard let id = note.userInfo?["modelID"] as? String else { return }
            Task { @MainActor in
                guard let model = ModelCatalog.all.first(where: { sharedStoreKey(forRepoID: $0.id) == id || $0.id == id })
                else { return }
                Settings.shared.handArrived(model.id)   // room for the drawing, if this is the hand drawing waits for
                guard model.engine == .coreML else { return }
                await HandPreparation.shared.prepare(model.id, reason: "just downloaded")   // waits for the foreground
            }
        }
        // Instantiate the shared model catalog at launch so its `.mlxModelDidDownload` observer is
        // live before any background download can complete, and the download state is honest from the
        // first read (Hal instantiates ModelCatalogService the same way). MainActor hop: App.init is
        // not actor-isolated, and the service is @MainActor.
        Task { @MainActor in _ = ModelCatalogService.shared }
        #if DEBUG
        LocalAPIServer.shared.start()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            // The camera IS the app. ContentView is the old steel-thread scaffolding —
            // still reachable from the antenna's own screen for characterization work,
            // but it is not what this app is.
            CameraView()
        }
        .onChange(of: scenePhase) { _, phase in
            // The live eye stops when Thomas leaves the screen: the camera stops with it.
            if phase == .background { LiveEye.shared.stop() }
            switch phase {
            case .active:
                // Keep our shared-model claims alive. The store's 30-day lease reaps an app's
                // claims if it hasn't been seen in that long, so we stamp a heartbeat on every
                // foreground (cold launch + return). Off-main on purpose: it's a coordinated file
                // write three apps may contend on, which has no business on the main thread.
                // While we're here (1.1.0), run the active dead-app cleanup: grace-stamp any
                // pre-lease (heartbeat-less) claims so a long-deleted app's immortal claim can
                // age out, then reap provably-dead claimants across all models and delete any
                // now-unclaimed files. touchHeartbeat runs first so WE are never seen as stale.
                // Every family app runs this, so a deleted sibling's models get reclaimed by
                // whoever launches. Idempotent + cheap (a manifest scan; deletes only truly
                // abandoned models), so running it per-foreground is fine.
                Task.detached {
                    SharedModelStore.touchHeartbeat()
                    SharedModelStore.graceStampMissingHeartbeats()
                    SharedModelStore.reapStaleClaims()
                }
                // ⭐ RESUME — the whole crash/background/call/thermal recovery story in one line.
                // `.active` fires on cold launch AND on every return to the foreground, so any
                // shot left undeveloped on disk (a crash mid-develop, a kill while backgrounded)
                // is picked up the moment the app is alive again. `kick()` is idempotent: if the
                // worker is already developing, this does nothing. App-level, so there is no view
                // it can be orphaned from.
                DarkRoomWorker.shared.kick()
                // A preparation asked for while Thomas was in the background (a download finishing
                // there) starts now.
                Task { await HandPreparation.shared.prepareDeferred() }
            case .background:
                // `.background` only — NOT `.inactive`. Inactive fires for a pulled-down
                // notification shade, a control-centre swipe, or an incoming call banner;
                // unloading on those would tear down 1.75 GB because someone glanced at the
                // time, then reload it a second later. Hal makes exactly this distinction and
                // says so in its own lifecycle comment.
                //
                // ⭐ BACKGROUND-SAFETY (Mark, 2026-07-21): stop the queue safely BEFORE unloading,
                // so a heavy GPU op is never torn out from under a develop (the suspected
                // backgrounded-mid-develop crash). A background-task assertion buys iOS's grace
                // window; `suspendForBackground()` waits for the op in flight to finish and abandon
                // WITHOUT saving anything partial, and only then do we unload. Our ops are a few
                // seconds and the window is tens, so it completes cleanly; if iOS ever ends the
                // assertion early, the shot's durable record redoes it whole on foreground, so there
                // is no data loss either way.
                //
                // Round 3 of the review (2026-11-14) found the two holes in that: (1) with no expiration
                // handler, an operation that outlasts the window (a first-run preparation, a long hold)
                // gets the app KILLED by iOS, not merely suspended; (2) an MLX operation "finishing" in
                // the background is GPU work iOS refuses. So the work itself now stops at its next step
                // (ForegroundGate, between drawing steps and the eye's words), and the expiration handler
                // ends the assertion, so an overrun is a suspend, never a kill.
                cameraLog("MEMORY: app entered background — stopping the queue, then unloading the eye")
                Task { @MainActor in
                    let app = UIApplication.shared
                    let assertion = BackgroundAssertion()
                    assertion.id = app.beginBackgroundTask(withName: "DarkRoomBackgroundStop") {
                        cameraLog("MEMORY: background time ran out before the queue stopped; ending it (a suspend, not a kill)")
                        assertion.end()
                    }
                    await DarkRoomWorker.shared.suspendForBackground()
                    // Back already (a quick lock and unlock): the queue may be developing again with this
                    // eye, so leave it loaded (second audit, 2026-11-15).
                    if ForegroundGate.isLeaving { await MLXEyeLoader.shared.unload() }
                    assertion.end()
                }
            default:
                break
            }
        }
    }
}
/// A background-task assertion that is ended exactly once, by whichever comes first: the work finishing,
/// or iOS's expiration handler.
@MainActor final class BackgroundAssertion {
    var id: UIBackgroundTaskIdentifier = .invalid
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
// ==== LEGO END: 1 App Entry ====
