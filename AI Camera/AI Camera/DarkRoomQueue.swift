//
//  DarkRoomQueue.swift
//  Thomas / AI Camera
//
//  The dark room queue — the durable, resumable line where shots wait to be developed.
//  (Not to be confused with `Darkroom`, the frame compositor. Naming per Mark, 2026-07-19:
//  "the dark room queue" = the waiting/developing line; "the darkroom" = the compositor.)
//
//  THE INVARIANT this whole file serves: once the shutter fires, nothing you shot is lost
//  until it is safely in Photos. A shot's only exit is a successful save.
//
//  This file grows in phases (see NEXT.md → "THE DARK ROOM QUEUE"). Phase 1, here first:
//  `ShotConfig`, the frozen render snapshot.
//

// ==== LEGO START: 32 The Dark Room Queue (Durable Developing) ====

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import UIKit   // the worker composites [UIImage] and saves to Photos
import Photos
import SharedModelStoreKit

// MARK: - Frozen render config

// The queue persists shots to disk, so the render settings must be Codable. These enums are
// already `String`-backed (the app stores them by rawValue in UserDefaults), so Codable is
// synthesized from that same stable rawValue — the on-disk format matches what the app already
// treats as each setting's identity. (`Seer` is the exception: it carries an associated repo
// id, so it has its own hand-written `Codable` next to the type — see CameraView block 22.)
extension Layout: Codable {}
extension FrameTwoWords: Codable {}
extension DrawingSize: Codable {}
extension UpscaleMethod: Codable {}
extension DecoderChoice: Codable {}

/// A complete, frozen copy of every setting that affects how a shot develops — taken at the
/// instant the shutter is pressed. This, not the live `Settings`, is what develops the shot,
/// no matter how the user changes settings afterward (Mark's rule, 2026-07-19).
///
/// ⚠️ COMPLETENESS is the whole point (Mark): a setting missing here means a shot develops
/// wrong. The authoritative list is `Settings.resetEverything()` — every setting it resets must
/// appear here. If you add a render setting, add it to BOTH. Cross-checked 2026-07-19: the nine
/// below are exactly what `resetEverything()` sets.
///
/// The eye is captured explicitly (`seer`), and now the drawer too (`drawerRepoID`). A record
/// written before drawers were selectable has no `drawerRepoID` key; decoding fills it with `nil`,
/// which `effectiveDrawerID` reads as sd-turbo — the only drawer there was when it was frozen.
/// That is why the field is Optional: the same no-migration trick as `queueOrder`/`blockedModel`.
nonisolated struct ShotConfig: Codable, Sendable, Equatable {
    /// On-disk schema version, so a future change can migrate old records instead of failing.
    /// Bumped to 2 when the drawer id joined (2026-07-21). Old v1 records still decode: the new
    /// field is Optional, so a missing key is `nil`, not a failure.
    var version: Int = 2

    var seer: Seer                  // the eye
    var layout: Layout
    var drawsThirdFrame: Bool       // whether the drawer runs at all
    /// Which hand drew it — frozen so a queued shot redevelops with the drawer it was taken with,
    /// exactly as `seer` freezes the eye. Optional for back-compat (see the type doc); read it
    /// through `effectiveDrawerID`, never raw.
    var drawerRepoID: String?
    var systemPrompt: String
    var temperature: Double
    var frameTwoShows: FrameTwoWords
    var drawingSize: DrawingSize
    var upscaler: UpscaleMethod
    var decoderChoice: DecoderChoice
    /// How many denoising steps the hand draws with — frozen from the per-drawer step knob so a
    /// queued shot develops with the count it was taken at, exactly as `drawerRepoID` freezes the
    /// hand. Optional for back-compat: a record from before the knob has no key, and
    /// `effectiveDrawSteps` fills the drawer's catalog default — the same no-migration trick as
    /// `drawerRepoID` (read it through `effectiveDrawSteps`, never raw).
    var drawSteps: Int?
    /// The silent loop, frozen. `useEye == false` → the eye is skipped and the (CoreML) hand reads
    /// the photograph directly, nudged by `handPrompt` at `handStrength`. All Optional for back-compat
    /// (a pre-silent-loop record has none): read them through the `effective…` accessors below.
    var useEye: Bool?
    /// What this shot will make, from its own frozen settings (the Dark Room's tiles): words when the eye
    /// is on; a drawing when drawing is on and, with the eye off, the hand is the Core ML one.
    var makesWords: Bool { useEye ?? true }
    var makesDrawing: Bool {
        drawsThirdFrame && ((useEye ?? true) || ModelCatalog.model(id: effectiveDrawerID)?.engine == .coreML)
    }
    var handPrompt: String?
    var handStrength: Double?
    /// Developer Tray (2026-11-05), frozen like everything else. Optional for back-compat: a record
    /// from before the tray has neither key, and the accessors below read it as working / off.
    var developView: DevelopView?
    var developmentKeepsake: DevelopmentKeepsake?
    /// Also save each frame as its own file (2026-11-14). Optional for back-compat: older records read off.
    var separateFiles: SeparateFiles?
    /// How a words panel looks (2026-11-14; see `WordsCard`). Optional: older records read white on black.
    var wordsCard: WordsCard?

    /// The drawer this shot draws with: the frozen id, or sd-turbo for a pre-drawer-choice record.
    /// The one place the nil-means-sd-turbo rule lives — never read `drawerRepoID` directly.
    var effectiveDrawerID: String { drawerRepoID ?? ModelCatalog.sdTurbo.id }

    /// The step count this shot draws with: the frozen value, or the drawer's catalog default for a
    /// pre-knob record. The one place the nil-means-default rule lives — never read `drawSteps` raw.
    var effectiveDrawSteps: Int {
        drawSteps ?? (ModelCatalog.model(id: effectiveDrawerID)?.drawSteps?.default ?? 4)
    }

    /// Silent-loop accessors. A pre-silent-loop record has the eye ON (the app's only mode then).
    var effectiveUseEye: Bool { useEye ?? true }
    var effectiveHandPrompt: String { handPrompt ?? "" }
    var effectiveHandStrength: Double { handStrength ?? 0.6 }
    var effectiveDevelopView: DevelopView { developView ?? .working }
    var effectiveKeepsake: DevelopmentKeepsake { developmentKeepsake ?? .off }
    var effectiveSeparateFiles: SeparateFiles { separateFiles ?? .off }
    var effectiveWordsCard: WordsCard { wordsCard ?? .whiteOnBlack }
}

extension ShotConfig {
    /// Freeze the live settings into a config, at shutter-press. Main-actor because it reads the
    /// shared, observable `Settings`.
    ///
    /// The antenna's presses pass their test knobs HERE (a layout override, or "don't draw") rather
    /// than patching the result, so the drawing rule below holds for every press, real or remote.
    /// `allowDraw` can only turn drawing OFF: a remote press never draws when a thumb wouldn't.
    @MainActor
    static func capture(layout layoutOverride: Layout? = nil, allowDraw: Bool = true) -> ShotConfig {
        let s = Settings.shared
        let layout = layoutOverride ?? s.layout
        return ShotConfig(
            seer: s.seer,
            layout: layout,
            // Draw only if this layout will keep the drawing (`Layout.usesDrawing`). Otherwise the
            // hand would spend minutes and heat on a picture the compositor throws away. Frozen here,
            // so the shot record honestly says it doesn't draw, and it never waits on a missing hand.
            // (Or if the drawing will be saved as its own file.)
            drawsThirdFrame: allowDraw && s.drawsThirdFrame && (layout.usesDrawing || s.separateFiles != .off),
            drawerRepoID: s.selectedDrawer,
            systemPrompt: s.systemPrompt,
            temperature: s.temperature,
            frameTwoShows: s.frameTwoShows,
            drawingSize: s.drawingSize,
            upscaler: s.upscaler,
            decoderChoice: s.decoderChoice,
            drawSteps: s.drawSteps(for: s.selectedDrawer),
            useEye: s.useEye,
            handPrompt: s.handPrompt,
            handStrength: s.handStrength,
            developView: s.developView,
            developmentKeepsake: s.developmentKeepsake,
            // The files take the frozen layout's shape, so they always match what the viewfinder framed (Mark,
            // 2026-11-15). A stored "square" from before is simply "on".
            separateFiles: s.separateFiles == .off ? .off : (layout.isSquareFormat ? .square : .native),
            wordsCard: s.wordsCard
        )
    }
}

// MARK: - The persisted record

/// One shot waiting in the dark room, persisted as JSON beside its photo file. Its mere
/// existence means "not yet safely in Photos" — the record and photo are created together at
/// shutter-press and deleted together, and only, after a successful save. So anything found on
/// disk at launch is a shot still to develop. That single rule is the whole resume story.
nonisolated struct ShotRecord: Codable, Sendable, Identifiable {
    let id: UUID
    let photoFile: String    // filename within the store directory
    let config: ShotConfig
    let capturedAt: Date      // the moment the shot was taken; also the footer's date
    let place: String?        // where the shot was TAKEN — frozen so a resumed shot stamps true
    var status: ShotStatus

    /// The develop order the user set by hand in the Dark Room, if any. `nil` = never reordered,
    /// so the shot keeps its natural FIFO place (by `capturedAt`). Optional on purpose: records
    /// written before Phase 2 decode cleanly with no migration (a missing key → `nil`). See
    /// `DarkRoomStore.pending()` for how the two combine into one order.
    var queueOrder: Double? = nil

    /// When `status == .blocked`, the display name of the model this shot needs but that is not
    /// installed (e.g. "Qwen3.5-2B" or "SD-Turbo"), so the row can say exactly what to re-download.
    /// `nil` whenever the shot is not blocked. Also optional for the same no-migration reason.
    var blockedModel: String? = nil

    /// When the picture was really taken, for a picture loaded from the library (its own EXIF date).
    /// `capturedAt` stays the moment it joined the queue, which keeps the order picked; the footer
    /// testifies to `takenAt` when there is one (review, 2026-11-14: loaded pictures claimed today).
    var takenAt: Date? = nil
    /// The picture's own clock, in seconds east of GMT, from its EXIF (or, with none, the zone it was read in).
    var takenAtOffset: Int? = nil

    /// The date the footer prints. A `Date` is a moment with no zone, and the stamp prints it in THIS device's
    /// zone; for a loaded picture that was wrong (taken 6:46 PM at -04:00, stamped 3:46 PM on a phone on Pacific
    /// time, 2026-11-16). So the moment is moved by the difference between the picture's zone and this device's,
    /// and prints as the picture's own wall clock: the time on the photographer's clock when they took it. Used
    /// only for the printed stamp; the moment itself (`takenAt`) is untouched.
    var footerDate: Date {
        guard let taken = takenAt else { return capturedAt }
        guard let offset = takenAtOffset else { return taken }
        return taken.addingTimeInterval(TimeInterval(offset - TimeZone.current.secondsFromGMT(for: taken)))
    }

    /// How many times the eye broke (an engineering failure, not a perception) on this shot. The shot
    /// stays queued and is looked at again, up to `DarkRoomWorker.eyeTries` times, before it is saved
    /// with no words (review round 3, 2026-11-14: one transient failure used to cost the words for good).
    var eyeFailures: Int? = nil

    /// Develops of this shot that began and never ended: set as the lane starts the work, cleared when it
    /// returns. Found set at the next pick, it means Thomas died while developing this shot (a crash, or
    /// iOS ending it), and the shot is `stopped` rather than developed again on its own: a user's iPad
    /// crashed twice on one shot, the second time 34 s after reopening (field crash reports, read
    /// 2026-12-16; Mark: don't try it again automatically). Optional, so old records decode as nil.
    var unfinishedStarts: Int? = nil
}

/// Coarse status. `done` is never a value — a done shot is deleted, not marked. `blocked` means
/// the frozen config names a model that isn't installed right now (see `blockedModel`); the worker
/// holds the shot and flips it back to `pending` the moment that model is installed again.
nonisolated enum ShotStatus: String, Codable, Sendable {
    case pending
    case blocked
    /// Thomas closed while developing this shot (see `ShotRecord.unfinishedStarts`). It waits for the
    /// person to choose Develop again (or delete it); nothing develops it on its own.
    case stopped
}

/// Where a shot is in the pipeline right now — surfaced by the worker for the one shot it is
/// actively developing, so the Dark Room screen can show "seeing / drawing / saving" on that row.
/// Every other shot's row is derived without this: `waiting` if pending, `blocked` if blocked.
nonisolated enum DevelopStage: String, Sendable {
    case seeing    // the eye is reading the photograph (frame 2)
    case mixing    // the hand is loading/compiling, before the first draw step ("Mixing the developer")
    case drawing   // the hand is drawing from the words (frame 3)
    case saving    // compositing the frames and writing to Photos
}

// MARK: - The durable store

/// Where captured photos and their records live until they are safely in Photos. An actor, so all
/// file work serializes.
///
/// Lives in **Application Support** — which iOS does NOT purge, unlike Caches — in a folder
/// **excluded from iCloud backup** (developing state is transient and must not burn the user's
/// backup quota; the same care `SharedModelStore` takes for model weights).
actor DarkRoomStore {
    static let shared = DarkRoomStore()

    private let dir: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("DarkRoom", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        excludeFromBackup(dir)
    }

    /// Persist the photo + record, then return the record. **This is the durability point:** once
    /// this returns, the shot survives a crash. Photo is written first, then the record — so a
    /// record on disk always has its photo.
    func enqueue(photoData: Data, config: ShotConfig, place: String?, takenAt: Date? = nil,
                 takenAtOffset: Int? = nil) throws -> ShotRecord {
        let id = UUID()
        let photoName = "\(id.uuidString).png"
        try photoData.write(to: dir.appendingPathComponent(photoName), options: .atomic)
        var record = ShotRecord(id: id, photoFile: photoName, config: config,
                                capturedAt: Date(), place: place, status: .pending)
        record.takenAt = takenAt
        record.takenAtOffset = takenAtOffset
        try writeRecord(record)
        return record
    }

    /// Every shot on disk, in develop order. That order is FIFO by `capturedAt` (the order shots
    /// were taken) UNLESS the user hand-reordered in the Dark Room, in which case `queueOrder`
    /// wins — the two fold into one key so a reordered queue and a fresh one sort the same way. A
    /// record that fails to decode is skipped and logged rather than crashing — its photo is
    /// orphaned, a rare edge we accept over losing the whole queue to one bad file.
    ///
    /// Despite the name this returns EVERY record (pending and blocked); callers filter by status.
    func pending() -> [ShotRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var records: [ShotRecord] = []
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let record = try? JSONDecoder().decode(ShotRecord.self, from: data) {
                records.append(record)
            } else {
                cameraLog("DARKROOM: skipped unreadable record \(url.lastPathComponent)")
            }
        }
        return records.sorted { sortKey($0) < sortKey($1) }
    }

    /// The one develop-order key: the user's hand-set `queueOrder` if present, else the capture
    /// time. Hand-ordered shots (small explicit values) sort ahead of never-touched ones, so a new
    /// shot taken after a reorder falls in at the back, which is what the user expects.
    private func sortKey(_ r: ShotRecord) -> Double { r.queueOrder ?? r.capturedAt.timeIntervalSince1970 }

    /// The saved photo bytes for a record, or nil if the file is missing.
    func photoData(for record: ShotRecord) -> Data? {
        try? Data(contentsOf: dir.appendingPathComponent(record.photoFile))
    }

    /// A small thumbnail of a shot's reality frame, for the Dark Room list. Downsampled straight
    /// off disk via ImageIO (`kCGImageSourceThumbnail*`), so a 12 MP PNG never fully decodes into
    /// memory just to draw a 60-point row — it reads only enough to produce `maxPixel`.
    func thumbnail(for record: ShotRecord, maxPixel: Int) -> CGImage? {
        let url = dir.appendingPathComponent(record.photoFile)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }

    /// Persist a changed record (e.g. status → blocked, or a new `queueOrder`).
    func update(_ record: ShotRecord) throws { try writeRecord(record) }

    /// The lane has started developing this shot: written before any model runs, so a death mid-develop
    /// leaves the mark on disk (`ShotRecord.unfinishedStarts`).
    func markStarted(_ id: UUID) {
        guard var r = record(for: id) else { return }
        r.unfinishedStarts = (r.unfinishedStarts ?? 0) + 1
        try? writeRecord(r)
    }

    /// The develop returned (saved, abandoned for the background, or failed): Thomas is alive, so the mark
    /// comes off. A saved shot is already gone, which is fine.
    func markEnded(_ id: UUID) {
        guard var r = record(for: id), r.unfinishedStarts != nil else { return }
        r.unfinishedStarts = nil
        try? writeRecord(r)
    }

    /// The person chose Develop on a stopped shot: it rejoins the queue, mark cleared.
    func developAgain(_ id: UUID) {
        guard var r = record(for: id) else { return }
        r.status = .pending
        r.unfinishedStarts = nil
        try? writeRecord(r)
    }

    /// Apply a hand-set order: the given ids become positions 0, 1, 2… Any record not in the list
    /// is left as it was. Called from the Dark Room's drag-to-reorder.
    func reorder(_ orderedIDs: [UUID]) {
        for (index, id) in orderedIDs.enumerated() {
            guard var record = record(for: id) else { continue }
            record.queueOrder = Double(index)
            try? writeRecord(record)
        }
    }

    /// Whether a shot is still in the queue (not deleted or purged while it developed).
    func contains(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: recordURL(id).path) }

    /// Rescue shots whose photo is here but whose record is missing or unreadable (a crash between the
    /// two writes, a record a newer build can't read): give each a fresh record with `config` (the camera's
    /// settings now, since the frozen ones are lost) so it still develops, instead of the photo sitting
    /// here forever, unseen (review round 3, 2026-11-14). The unreadable record is kept beside it as
    /// `.json.unreadable` for a look later. Returns how many were rescued.
    func rescueOrphans(config: ShotConfig) -> Int {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey])) ?? []
        var rescued = 0
        for photo in files where photo.pathExtension == "png" {
            guard let id = UUID(uuidString: photo.deletingPathExtension().lastPathComponent) else { continue }
            let url = recordURL(id)
            if fm.fileExists(atPath: url.path) {
                guard let data = try? Data(contentsOf: url),
                      (try? JSONDecoder().decode(ShotRecord.self, from: data)) == nil else { continue }
                let keep = url.appendingPathExtension("unreadable")
                try? fm.removeItem(at: keep)
                try? fm.moveItem(at: url, to: keep)
            }
            let made = (try? photo.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let record = ShotRecord(id: id, photoFile: photo.lastPathComponent, config: config,
                                    capturedAt: made, place: nil, status: .pending)
            if (try? writeRecord(record)) != nil {
                rescued += 1
                cameraLog("DARKROOM: rescued shot \(id) (its record was missing or unreadable); it develops with today's settings")
            }
        }
        return rescued
    }

    /// One record by id, or nil if it's gone.
    private func record(for id: UUID) -> ShotRecord? {
        guard let data = try? Data(contentsOf: recordURL(id)) else { return nil }
        return try? JSONDecoder().decode(ShotRecord.self, from: data)
    }

    /// Delete a shot — photo + record together. Called ONLY after a successful Photos save, or on
    /// an explicit purge. This is a shot's only exit.
    func remove(_ record: ShotRecord) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(record.photoFile))
        try? FileManager.default.removeItem(at: recordURL(record.id))
    }

    /// Purge a shot by id (the Dark Room's swipe-to-delete). Permanent — the photo and record are
    /// gone. Loads the record only to reuse the same photo+record removal.
    func remove(id: UUID) {
        if let record = record(for: id) { remove(record) }
    }

    /// Purge the entire queue (the Dark Room's "clear all"). Permanent. Removes every photo and
    /// record in the store directory.
    func removeAll() {
        for record in pending() { remove(record) }
    }

    // MARK: helpers
    private func recordURL(_ id: UUID) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }
    private func writeRecord(_ record: ShotRecord) throws {
        try JSONEncoder().encode(record).write(to: recordURL(record.id), options: .atomic)
    }
}

/// Exclude a URL from iCloud/iTunes backup (App Review 2.5.1; `SharedModelStore` does the same for
/// model weights). Transient developing state should not consume the user's backup quota.
nonisolated private func excludeFromBackup(_ url: URL) {
    var u = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? u.setResourceValues(values)
}

// MARK: - Photo encode/decode

/// The captured frame ↔ the bytes we store. **PNG — lossless.** This is the safety copy of the
/// reality frame of a *camera*; a lossy temp would degrade the very frame the app is about, and
/// double up with the final save's compression. PNG adds zero loss (it preserves the `CGImage`
/// exactly). The cost is size — a 12 MP frame is tens of MB — but the file is temporary and
/// deleted the instant the shot is safely in Photos, so fidelity wins over transient disk.
///
/// (Even better would be storing the camera's *original* captured bytes verbatim — no re-encode at
/// all — but develop() hands us an already-decoded `CGImage`; whether we can grab the original data
/// is a question for when the shutter is rewired.) `CGImage` is deliberately never passed across an
/// actor boundary — these run wherever the image already is.
nonisolated enum ShotPhoto {
    static func encode(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, nil)   // PNG is lossless — no quality knob
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

// MARK: - The worker

/// The single serial task that develops queued shots, in order, and deletes each **only** after
/// it is safely in Photos. This is where the invariant is enforced.
///
/// One loop, app-wide. `kick()` is idempotent — it starts the loop if it isn't already running
/// and does nothing if it is — so it can be fired liberally: after every enqueue (develop now),
/// and on every foreground activation (which is the entire resume-after-crash/background/call
/// story — a shot left on disk gets picked up the next time the app is alive).
///
/// `@Observable` so the sacred capture screen's "Developing N" toast and the Photos-glyph pulse
/// can read the queue's depth and completions without knowing anything about how it works. The
/// heavy pipeline runs through the shared `ModelLane`, so a queued shot and a remote `/press` can
/// never run two heavy ops at once (that was the original jetsam). The thermal hold and the memory
/// settle live inside the lane, so a hot or un-reclaimed phone waits there before a shot begins.
@MainActor
@Observable
final class DarkRoomWorker {
    static let shared = DarkRoomWorker()

    /// How many shots are still in the bath (waiting + the one developing). The worker is the
    /// producer of the annunciator's "developing" family: `didSet` mirrors every change into the
    /// shared `StatusFeed`, so the capture screen's status panel renders it without knowing anything
    /// about the queue. Still exposed as a property because the antenna's `/darkroom` reads it too.
    private(set) var developingCount: Int = 0 { didSet { syncStatusFeed() } }

    /// How many shots are blocked, waiting for a model they need to be installed. Drives state 3 of
    /// the one dark-room pill, and like `developingCount` it mirrors into the `StatusFeed` on change.
    private(set) var blockedCount: Int = 0 { didSet { syncStatusFeed() } }

    /// Bumps each time a developed shot lands in Photos, so the capture screen can pulse the
    /// Photos glyph. A counter, not a bool, because the pulse triggers on the *change*. (Not a feed
    /// message: it's a one-shot glyph animation, not a standing status.)
    private(set) var arrivals: Int = 0

    #if DEBUG
    /// DEBUG ONLY — the exact composited frames of the most recently developed shot, the PNG bytes of
    /// the very `[UIImage]` array `Shot.save` wrote to Photos, captured at the save point below. It
    /// exists so a test (via the antenna's `GET /developed`) can look at *precisely what a user sees*
    /// after a shot travels the whole real assembly line, without needing Photos read access. Not
    /// compiled into Release. Overwritten by each shot, so it holds at most one shot's frames.
    private(set) var lastDevelopedFrames: [Data] = []
    private(set) var lastDevelopedLayout: String? = nil
    private(set) var lastDevelopedID: UUID? = nil
    /// The Developer Tray flipbook videos that shot also saved (MP4 bytes), read before `Shot.save`
    /// deletes their temp files. The contact sheet rides in `lastDevelopedFrames` after the frames.
    private(set) var lastDevelopedVideos: [Data] = []
    #endif

    /// True while the worker is holding a shot because the phone is too hot to develop. The worker
    /// is also the producer of the annunciator's "thermal" family: `didSet` mirrors it into the
    /// `StatusFeed` as the "Cooling down…" message, so the user understands the pause (nothing is
    /// lost; it resumes when the phone cools). Distinct from `developingCount`.
    private(set) var isCoolingDown: Bool = false { didSet { syncStatusFeed() } }

    /// The shot the worker is actively developing right now, and how far along it is. The Dark Room
    /// screen reads these to show "seeing / drawing / saving" on that one row; every other row is
    /// derived from its own status (waiting or blocked). `nil` when nothing is developing.
    private(set) var currentShotID: UUID? = nil
    /// The stage of the shot developing right now. `didSet` mirrors into the pill because the "Mixing
    /// the developer" state is a stage (the hand loading before its first draw step), so a stage change
    /// can change which pill shows even when the counts don't move.
    private(set) var currentStage: DevelopStage? = nil { didSet { syncStatusFeed() } }

    /// True while the app is backgrounded. The worker stops pulling new shots and, after the
    /// operation already in flight finishes (inside iOS's grace window), abandons that shot WITHOUT
    /// saving anything partial — the shot's durable record is left untouched, so foregrounding
    /// re-develops it whole from the start. This is the background-safety guarantee (Mark,
    /// 2026-07-21): never carry a half-finished develop across a background transition, so a heavy
    /// GPU op can never be suspended mid-flight and take the app down.
    private var suspended = false

    /// Suspended, or about to be: the app reached the background (ForegroundGate) and the lifecycle
    /// handler that sets `suspended` may not have run yet. Every "abandon without saving" check reads this.
    private var leaving: Bool { suspended || ForegroundGate.isLeaving }

    /// True while the model lane holds the next job until the phone cools (ThermalGovernor.pace), so the pill
    /// says "Cooling down", not "Developing".
    var laneHeldForHeat = false { didSet { if laneHeldForHeat != oldValue { syncStatusFeed() } } }

    /// Set when `develop` abandons a shot to be tried again at once: a trip to the background the app is
    /// already back from, or a model removed while the shot waited (not a failure).
    private var abandonedToRetry = false
    /// The background-trip count when the current shot's work started (see `develop`).
    private var tripsAtWorkStart = 0

    /// How many looks a shot gets when the eye breaks, before it is saved with no words.
    nonisolated static let eyeTries = 3

    /// True while the user has paused the queue from the Dark Room screen. Like `suspended`, it
    /// stops the worker pulling new shots, but it is a deliberate user hold (not a lifecycle event)
    /// and persists across foregrounds until the user resumes. Mirrors into the pill (state 4).
    private(set) var isPaused = false { didSet { syncStatusFeed() } }

    /// True while the live eye is on (Mark, 2026-12-17: live and shots take turns, "managing our resources and
    /// still giving options"). The shutter still takes the photograph and it joins the queue, but nothing starts
    /// developing until live is off. It works exactly as the user's pause does: the shot already developing
    /// finishes (stopping it mid-way would throw its finished work away), nothing new starts. Set by `LiveEye`.
    private(set) var heldForLive = false { didSet { syncStatusFeed() } }

    func holdForLive(_ hold: Bool) {
        guard hold != heldForLive else { return }
        heldForLive = hold
        if !hold { kick() }   // live is off: develop what waited
    }

    /// True while the next shot waits for the model lane to start it (behind a preparation, say), so the
    /// pill says "Waiting", not "Developing" (review round 2: two spinners claimed parallel work).
    private(set) var waitingForLane = false { didSet { syncStatusFeed() } }

    /// True when Thomas may not add to Photos (refused or restricted). Checked before developing, so
    /// nothing is developed for nowhere: before, a refused permission left "Developing" spinning and
    /// re-ran every shot on each return to the app (independent review, 2026-11-14).
    private(set) var photosRefused = false { didSet { syncStatusFeed() } }

    /// Set for a few seconds when a press could not be kept (the frame came back empty, or couldn't be
    /// stored: a full disk), so the camera says so instead of silently dropping it.
    private(set) var couldNotKeepShot = false { didSet { syncStatusFeed() } }
    private var couldNotKeepTask: Task<Void, Never>?

    func noteCouldNotKeepShot() {
        couldNotKeepShot = true
        couldNotKeepTask?.cancel()
        couldNotKeepTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.couldNotKeepShot = false
        }
    }

    /// The current drain task, held so `suspendForBackground()` can await it reaching a safe stop
    /// (the in-flight op finished, nothing saved) before the app unloads models.
    private var loopTask: Task<Void, Never>? = nil

    private var running = false
    /// Set by every `kick()`, cleared at the top of each drain pass. It closes a wakeup race:
    /// a shot enqueued during the loop's final (empty) `pending()` read would otherwise find
    /// `running == true`, no-op the kick, and then watch the loop exit — stranding that shot on
    /// disk until the next foreground activation. Because `kick()` always raises this flag and the
    /// loop re-checks it before exiting, a shot that arrives mid-drain is always picked up.
    private var dirty = false

    private init() {}

    /// Re-read the pill when something outside the worker changes what it should say (the preparation
    /// starting or stopping its wait for the phone to cool).
    func resyncPill() { syncStatusFeed() }

    /// Mirror the worker's live state into the shared `StatusFeed` (the annunciator). The worker
    /// owns the developing + thermal families; a producer publishes when its condition holds and
    /// clears when it ends. Called from the `didSet`s above, so there is one code path and it can't
    /// drift from the real state. `publish` is a no-op when the message is unchanged, so the extra
    /// calls from same-value assignments cost nothing.
    private func syncStatusFeed() {
        // One pill, five states, by precedence (Mark, 2026-07-21):
        //   1. cooling down — this is WHY nothing is progressing, so it speaks over the rest
        //   2. paused (with shots waiting) — the user stopped it on purpose; why they aren't moving
        //   3. developing N — shots actively in the bath
        //   4. N blocked — shown only when nothing is developing (blocked shots are the whole story)
        //   5. nothing to report → clear, so the pill disappears
        if couldNotKeepShot {
            StatusFeed.shared.publish(.couldNotKeep)
        } else if photosRefused && (developingCount > 0 || blockedCount > 0) {
            StatusFeed.shared.publish(.photosRefused)
        } else if isCoolingDown || (laneHeldForHeat && developingCount > 0) {
            // Only one pill speaks about heat (review round 2): while the preparation's pill says "Cooling
            // down", this one says the shot is waiting.
            let preparationSaysIt = HandPreparation.shared.isPreparing && HandPreparation.shared.waitingToCool
            StatusFeed.shared.publish(preparationSaysIt ? .waitingToDevelop(count: max(1, developingCount)) : .cooling)
        } else if isPaused && (developingCount > 0 || blockedCount > 0) {
            StatusFeed.shared.publish(.paused)
        } else if heldForLive && developingCount > 0 && !running {
            // Shots taken during live, waiting for it to end (while the one already developing finishes,
            // the pill still says Developing).
            StatusFeed.shared.publish(.waitingForLive(count: developingCount))
        } else if developingCount > 0 && waitingForLane {
            // The shot is next, but the lane is busy (a preparation, say): waiting, not developing.
            StatusFeed.shared.publish(.waitingToDevelop(count: developingCount))
        } else if developingCount > 0 && currentStage == .mixing {
            // The hand is loading/compiling before its first draw step - "Mixing the developer"
            // (the one-time Core ML compile lands here, so a long setup reads as setup, not a hang).
            StatusFeed.shared.publish(.mixing)
        } else if developingCount > 0 {
            StatusFeed.shared.publish(.developing(count: developingCount))
        } else if blockedCount > 0 {
            StatusFeed.shared.publish(.blocked(count: blockedCount))
        } else {
            StatusFeed.shared.clear(.darkRoom)
        }
    }

    /// Called by the hand (through `Shot.seeThenDraw`) the instant its first denoising step fires:
    /// the load and any one-time Neural-Engine compile are done and the image is now forming, so flip
    /// the pill from "Mixing the developer" to "Developing". Guarded to the mixing phase, so it is a
    /// no-op otherwise - including the `/shoot` and live-shutter paths, which never enter `.mixing`.
    func noteDrawingStarted() {
        if currentStage == .mixing { currentStage = .drawing }
    }

    /// A `nonisolated` entry point the hand's off-actor first-step callback can call without capturing
    /// any main-actor state: it hops to the main actor and flips the stage. (The hop lives in a function
    /// body, not a returning closure, so `Task {}`'s init isn't ambiguous.)
    nonisolated static func signalDrawingStarted() {
        Task { @MainActor in shared.noteDrawingStarted() }
    }

    /// Begin developing if not already, and mark that there is new work. Idempotent; cheap to
    /// over-call (after every enqueue, on every foreground activation, and when a model download
    /// finishes so blocked shots get another look).
    /// Develop a stopped shot again, at the person's word (the Dark Room's Develop button).
    func developAgain(_ id: UUID) {
        Task {
            await DarkRoomStore.shared.developAgain(id)
            kick()
        }
    }

    func kick() {
        // Never start (or clear a suspend) while Thomas is in the background: a model download finishing
        // there kicks too, and it used to clear `suspended` and start developing in the background, where
        // iOS refuses GPU work and the time is short (review round 3, 2026-11-14). The `.active` kick
        // comes when Thomas is back.
        ForegroundGate.set(from: UIApplication.shared.applicationState)
        guard UIApplication.shared.applicationState != .background else {
            refreshCounts()
            return
        }
        suspended = false            // a foreground kick clears any background suspend
        refreshCounts()              // keep the counts honest even if we don't start below
        guard !isPaused, !heldForLive else { syncStatusFeed(); return }
        dirty = true
        guard !running else { return }
        running = true
        loopTask = Task { await loop() }
    }

    /// Freeze the current settings around this photograph, put it in the durable queue, and wake
    /// the worker. **The one intake path:** the live shutter (`CameraView`) and the Dark Room's
    /// "load a picture" both call this, so a fed-in library image develops exactly like a pressed
    /// shot — same frozen config, same durability, same pipeline.
    /// - Parameter place: where the shot was taken. The live shutter passes the current GPS; a
    ///   picture imported from the library has no capture location, so it passes nil.
    /// - Parameters drawsThirdFrame / layoutOverride: nil keeps the live setting; a value overrides
    ///   the frozen config. They exist so the antenna's /capture can thread its X-Draw / X-Layout test
    ///   knobs through this SAME body instead of copying it. A copy is exactly how /capture drifted
    ///   from the real shutter (2026-07-30 antenna-parity fix).
    /// - Parameter kickAfter: false enqueues WITHOUT waking the worker, for /capture's X-Hold resume
    ///   test. Returns the stored record id, or nil if the frame could not be encoded or stored.
    @discardableResult
    func enqueue(_ photograph: CGImage, place: String?, takenAt: Date? = nil, takenAtOffset: Int? = nil,
                 drawsThirdFrame: Bool? = nil,
                 layoutOverride: Layout? = nil,
                 kickAfter: Bool = true) async -> UUID? {
        let config = ShotConfig.capture(layout: layoutOverride, allowDraw: drawsThirdFrame ?? true)
        guard let photoData = ShotPhoto.encode(photograph) else {
            cameraLog("INTAKE: could not encode the frame — shot dropped")
            noteCouldNotKeepShot()
            return nil
        }
        let record: ShotRecord
        do {
            record = try await DarkRoomStore.shared.enqueue(photoData: photoData, config: config, place: place,
                                                            takenAt: takenAt, takenAtOffset: takenAtOffset)
        } catch {
            cameraLog("INTAKE: could not enqueue the shot — \(error.localizedDescription)")
            noteCouldNotKeepShot()
            return nil
        }
        if kickAfter { kick() }
        return record.id
    }

    /// Stop pulling new shots (user paused the queue from the Dark Room). The shot already
    /// developing finishes; nothing new starts until `resume()`.
    func pause() { isPaused = true }

    /// Resume after a user pause, and immediately look for work.
    func resume() { isPaused = false; kick() }

    /// Purge the whole queue (the Dark Room's "Purge All"). Routed THROUGH the worker on purpose:
    /// the worker's counts drive the capture-screen status pill, so a purge that deleted straight from
    /// the store left a stale "Developing N" pill behind (Mark, 2026-07-28). Mutating the store only
    /// via the worker, then reconciling, makes that divergence unreachable (Principle 7).
    func purgeAll() async {
        await DarkRoomStore.shared.removeAll()
        refreshCounts()
    }

    /// Remove specific shots (the Dark Room's swipe-to-delete), then reconcile the counts — same
    /// reason as `purgeAll`: never mutate the queue behind the counts' back.
    func remove(ids: [UUID]) async {
        for id in ids { await DarkRoomStore.shared.remove(id: id) }
        refreshCounts()
    }

    /// Prepare for the app going to the background: stop pulling new shots and wait for the shot in
    /// flight to reach a safe stop — its current operation finishes (inside iOS's grace window),
    /// then it abandons WITHOUT saving anything partial, leaving its durable record untouched. Only
    /// after this returns is it safe for the app to unload models, because no operation is using
    /// them any more. Foregrounding calls `kick()`, which clears the suspend and re-develops the
    /// abandoned shot whole from the start.
    func suspendForBackground() async {
        suspended = true
        await loopTask?.value
    }

    /// Recompute both counts from the store — reconciling blocked/pending against what's installed
    /// first — so the pill and the Dark Room stay honest even when the worker isn't running (the
    /// whole queue blocked, or the user just deleted a model), and so a shot enqueued mid-develop
    /// shows immediately rather than only when the current shot finishes. The store is the single
    /// source of truth.
    private func refreshCounts() {
        Task {
            let all = await DarkRoomStore.shared.pending()
            await reconcileBlocked(all)
            let after = await DarkRoomStore.shared.pending()
            developingCount = after.filter { $0.status == .pending }.count
            blockedCount = after.filter { $0.status == .blocked }.count
            watchAppleReadiness(after)
        }
    }

    /// Nothing announces Apple Intelligence becoming ready, so while a shot waits for it, look again every
    /// 10 s and kick when it is (review, 2026-11-15: the Dark Room promises it develops on its own, and it
    /// only did on the next foreground or shot).
    private var readinessWatch: Task<Void, Never>?
    private func watchAppleReadiness(_ records: [ShotRecord]) {
        let waiting = records.contains { $0.status == .blocked && $0.blockedModel == Self.appleIntelligenceName }
        guard waiting else { readinessWatch?.cancel(); readinessWatch = nil; return }
        guard readinessWatch == nil else { return }
        readinessWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { return }
                if Readiness.current.isReady {
                    self?.readinessWatch = nil
                    self?.kick()
                    return
                }
            }
        }
    }

    /// Drain the queue: pull pending shots FIFO and develop them until empty, then — because a
    /// shot may have arrived while we were draining — re-drain as long as `dirty` was raised. Stop
    /// (leaving the shot on disk for the next kick) only if a save fails, so we never spin re-
    /// developing an unsaveable shot.
    private func loop() async {
        // We do NOT keep the screen awake during a develop (Mark, 2026-08-01): the app must not hijack
        // the user's control over sleeping their phone. If the screen sleeps mid-develop, the app
        // backgrounds and the lifecycle handler stops the queue at a safe atomic boundary WITHOUT a
        // partial save; the durable record is untouched, so foregrounding re-develops the shot whole
        // (steps are atomic). That is the whole recovery story - respect the user's sleep, resume on wake.
        // Note: the counts are NOT reset here. The loop's last pass sets them to the true store
        // depth (0 developing when drained, but blockedCount stays > 0 if shots are held), so the
        // "N blocked" pill survives the loop exiting. Only the transient develop state is cleared.
        defer {
            running = false; isCoolingDown = false; waitingForLane = false; currentShotID = nil; currentStage = nil
            // Stopped for live with shots still waiting: count them now, so the pill's number is what is left
            // (it said "2 shots develop after live" with one left, 2026-12-17).
            if heldForLive { refreshCounts() }
        }
        _ = await DarkRoomStore.shared.rescueOrphans(config: ShotConfig.capture())
        while dirty && !suspended && !isPaused && !heldForLive {
            dirty = false
            while !suspended && !isPaused && !heldForLive {
                // Reconcile against what's installed right now: block shots whose model is gone,
                // unblock ones whose model is back. Then develop the first that's ready.
                let all = await DarkRoomStore.shared.pending()
                await reconcileBlocked(all)
                let after = await DarkRoomStore.shared.pending()
                let ready = after.filter { $0.status == .pending }
                developingCount = ready.count
                blockedCount = after.filter { $0.status == .blocked }.count
                guard let shot = ready.first else { break }
                // Nowhere to put it? Ask (the first time), and stop if refused: the pill says why.
                var access = PHPhotoLibrary.authorizationStatus(for: .addOnly)
                if access == .notDetermined { access = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
                photosRefused = !(access == .authorized || access == .limited)
                if photosRefused {
                    cameraLog("DARKROOM: Photos access refused; holding \(ready.count) shot(s) until it is allowed")
                    return
                }
                let saved = await develop(shot)
                // A failed save (e.g. Photos permission denied) will fail again immediately; stop
                // rather than burn the battery re-developing the same shot. Nothing is lost — it
                // stays on disk — and the next foreground kick retries. `develop` also returns false
                // when suspended mid-flight, which stops the loop cleanly for the same reason.
                // Abandoned because of a trip to the background, and the app is already back: develop it again
                // now (the return's kick found this loop still running, so it started nothing).
                if !saved, abandonedToRetry, !leaving { abandonedToRetry = false; continue }
                abandonedToRetry = false
                guard saved else { return }
            }
        }
    }

    /// Re-evaluate every record against what's installed right now: a pending shot whose model is
    /// gone becomes `blocked` (carrying the name to re-download), and a blocked shot whose model is
    /// back becomes `pending`. Runs each drain pass and on every kick, so installing or deleting a
    /// model takes effect the next time the worker looks.
    private func reconcileBlocked(_ records: [ShotRecord]) async {
        for record in records {
            // Stopped waits for the person, whatever is installed.
            if record.status == .stopped { continue }
            // Thomas died while developing this one last time: stop, don't develop it again on its own.
            // (Not the shot developing right now: its mark is its own, set by this very process.)
            if (record.unfinishedStarts ?? 0) > 0, record.id != currentShotID {
                var r = record; r.status = .stopped; r.blockedModel = nil
                try? await DarkRoomStore.shared.update(r)
                cameraLog("DARKROOM: shot \(record.id) stopped — Thomas closed while developing it")
                continue
            }
            if let needs = Self.missingModel(for: record.config) {
                if record.status != .blocked || record.blockedModel != needs {
                    var r = record; r.status = .blocked; r.blockedModel = needs
                    try? await DarkRoomStore.shared.update(r)
                    cameraLog("DARKROOM: shot \(record.id) blocked — needs \(needs)")
                }
            } else if record.status == .blocked {
                var r = record; r.status = .pending; r.blockedModel = nil
                try? await DarkRoomStore.shared.update(r)
                cameraLog("DARKROOM: shot \(record.id) unblocked — model installed")
            }
        }
    }

    /// The display name of a model this shot needs but that isn't installed, or nil if everything
    /// it needs is present. The eye is always required; the drawer only when the shot draws frame 3.
    /// The name a shot waiting on Apple's eye carries (the Dark Room explains it differently from a download).
    nonisolated static let appleIntelligenceName = "Apple Intelligence"

    /// What this shot will ask of the hand (DevelopTrace.HandPlan), from its frozen settings.
    nonisolated static func handPlan(for c: ShotConfig) -> DevelopTrace.HandPlan {
        let silent = !c.effectiveUseEye
        let model = ModelCatalog.model(id: c.effectiveDrawerID)
        let mlx = (model?.engine ?? .mlx) == .mlx
        var passes = 0
        if c.drawsThirdFrame, !(silent && mlx) {   // the silent loop draws only on the Core ML hand
            passes = mlx ? c.effectiveDrawSteps
                         : CoreMLDrawer.passes(steps: c.effectiveDrawSteps,
                                               strength: silent ? Float(c.effectiveHandStrength) : nil)
        }
        return .init(hand: model?.displayName ?? c.effectiveDrawerID, mlx: mlx, passes: passes, silent: silent)
    }

    nonisolated static func missingModel(for config: ShotConfig) -> String? {
        let eye = ModelCatalog.model(for: config.seer)
        // A silent-loop shot (eye off) never looks, so it never waits for an eye (review round 3).
        if config.effectiveUseEye, !eye.isInstalled { return eye.displayName }
        // Apple's eye is always "installed" but can be not ready (still downloading after setup, or
        // switched off). Hold the shot until it is, rather than develop it with no eye (2026-11-14).
        if config.effectiveUseEye, case .apple = config.seer, !Readiness.current.isReady { return appleIntelligenceName }
        if config.drawsThirdFrame {
            // The frozen drawer, not a hardcoded sd-turbo — a shot taken with a different hand
            // blocks on that hand. An id with no catalog entry counts as missing too (name = id).
            let drawer = ModelCatalog.model(id: config.effectiveDrawerID)
            if !(drawer?.isInstalled ?? false) { return drawer?.displayName ?? config.effectiveDrawerID }
        }
        return nil
    }

    /// Develop one shot end to end. Returns whether it was saved (and thus removed from the queue),
    /// OR false to stop the loop — a genuine save failure, or a background suspend that abandons the
    /// shot mid-flight (record left untouched, redone whole on foreground).
    private func develop(_ shot: ShotRecord) async -> Bool {
        // Bail before touching anything heavy if the app has been backgrounded. The shot stays
        // pending on disk and re-develops whole on the next foreground kick.
        if leaving { return false }
        // Any trip to the background while this shot's work runs means it was interrupted, even if the app
        // is back by the time the work returns (ForegroundGate.backgroundEntries). Counted from here, then
        // again from when the lane actually starts the work: a trip while it only waited (behind a
        // preparation, say) costs nothing, and mustn't throw away a finished develop (second audit,
        // 2026-11-15).
        tripsAtWorkStart = ForegroundGate.backgroundEntries
        let interrupted = { self.leaving || ForegroundGate.backgroundEntries != self.tripsAtWorkStart }

        // Decode the saved reality frame. If the photo is gone or unreadable there is nothing to
        // develop and nothing to recover — drop the record so the loop can't spin on it forever.
        guard let data = await DarkRoomStore.shared.photoData(for: shot),
              let photograph = ShotPhoto.decode(data) else {
            cameraLog("DARKROOM: shot \(shot.id) has no readable photo — dropping")
            await DarkRoomStore.shared.remove(shot)
            return true   // "handled" — the queue moves on
        }

        let config = shot.config
        currentShotID = shot.id
        currentStage = nil

        // Observable cool-gate: hold here while the phone is too hot, so the toast can say "Cooling
        // down…" and the user knows the pause is deliberate (their shots are safe on disk). The
        // threshold is `ThermalGovernor`'s — one definition of "hot." `ModelLane.pace()` below is the
        // hard backstop; by the time this returns, the phone is cool and pace() is a no-op. A
        // background transition during the hold breaks out and abandons cleanly.
        // (`await` can't sit to the right of `&&`, so the suspend check is the while condition and
        // the thermal check is the first thing inside.)
        var announcedHold = false
        while !leaving {
            let hot = await ThermalGovernor.shared.isHotNow()
            if !hot { break }
            if !announcedHold {
                cameraLog("DARKROOM: holding shot \(shot.id) — phone too hot, cooling down")
                announcedHold = true
            }
            isCoolingDown = true
            // Every 2 s, the same cadence as ThermalGovernor. Tried 0.5 s (2026-11-15) so the pill would drop
            // "Cooling down" sooner; Mark: a pill up to 2 s late doesn't matter to anyone, extra work while the
            // phone is trying to cool does. (The read itself is cheap, but the gain isn't worth any cost.)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        // The hold ends two ways; say which. Logging "cooled" when the loop actually exited because
        // the app went to the background (phone locked) sent a 2026-11-05 reading down the wrong path.
        if announcedHold {
            cameraLog(leaving ? "DARKROOM: hold ended by backgrounding, shot stays queued"
                                : "DARKROOM: phone cooled, resuming develop")
        }
        isCoolingDown = false
        if interrupted() { abandonedToRetry = true; currentShotID = nil; currentStage = nil; return false }

        // The heavy pipeline — see, tear the eye down, draw — through the ONE lane shared with the
        // antenna. Only Sendable values cross back; the cheap compositor + save stay out here. The
        // stage callback flips the row from "seeing" to "drawing" as the pipeline crosses frames.
        waitingForLane = true
        let result: (perception: Perception, drawn: UIImage?, wordsForHand: String) =
            await ModelLane.shared.run("darkroom") { @MainActor in
                // The lane has started this shot: only now is it developing.
                self.waitingForLane = false
                // Its turn came while Thomas is in the background (it queued before): touch no model; the
                // develop is abandoned below and done whole on return (review, 2026-11-15).
                if ForegroundGate.isLeaving {
                    return (Perception.broke(reason: MLXVLMEye.interruptedReason), nil, "")
                }
                // A model this shot needs was deleted while it waited for its turn: develop nothing; the
                // next pass marks it as needing that model (second audit: it saved without its drawing).
                if Self.missingModel(for: config) != nil {
                    self.abandonedToRetry = true
                    return (Perception.broke(reason: "a model this shot needs was removed"), nil, "")
                }
                // From here a model may run: mark it, so a death mid-develop is known next launch.
                await DarkRoomStore.shared.markStarted(shot.id)
                self.tripsAtWorkStart = ForegroundGate.backgroundEntries
                self.currentStage = .seeing
                // A fresh trace for this shot (the Developer Tray watches it live); a shot that draws
                // nothing must never inherit another shot's steps.
                DevelopTrace.shared.startShot(id: shot.id, photo: photograph)
                DevelopTrace.shared.notePlan(Self.handPlan(for: config))
                return await Shot.seeThenDraw(photograph, config: config,
                                              onStage: { stage in self.currentStage = stage })
            }
        await DarkRoomStore.shared.markEnded(shot.id)   // alive: whatever happened, it did not kill Thomas

        // Developer Tray keepsakes, only when asked for and only when a drawing happened. Decoding the
        // steps is model work, so it gets its own lane turn; rendering the sheet/video is cheap and
        // stays out here. Any failure here is logged and the shot still saves: the keepsake is extra.
        var keepsakeImages: [UIImage] = []
        var keepsakeVideos: [URL] = []
        let keepsake = config.effectiveKeepsake
        if keepsake != .off, result.drawn != nil, !interrupted(),
           let trace = DevelopTrace.shared.snapshot() {
            let frames = await ModelLane.shared.run("keepsake") { DeveloperTray.decode(trace) }
            if let frames {
                let final = result.drawn?.cgImage
                if keepsake.wantsSheet {
                    keepsakeImages.append(DeveloperTray.contactSheet(frames, final: final,
                                                                     place: shot.place, date: shot.footerDate))
                }
                if keepsake.wantsFlipbook {
                    do {
                        keepsakeVideos.append(try await DeveloperTray.flipbook(frames, final: final,
                                                                               place: shot.place, date: shot.footerDate))
                    } catch {
                        cameraLog("KEEPSAKE: flipbook failed - \(error.localizedDescription)")
                    }
                }
                cameraLog("KEEPSAKE: \(keepsake.rawValue) from \(frames.images.count) steps (\(frames.viewName))")
            } else {
                cameraLog("KEEPSAKE: no trace to decode, skipped")
            }
        }

        // Interrupted by a background transition while the heavy op ran? Abandon WITHOUT saving —
        // the record is untouched and still pending, so foregrounding redoes the whole shot. This
        // is why a suspended app never saves a half-finished develop.
        if abandonedToRetry {
            cameraLog("DARKROOM: shot \(shot.id) needs a model that was removed; not developed")
            currentShotID = nil; currentStage = nil; return false
        }
        if interrupted() {
            cameraLog("DARKROOM: shot \(shot.id) was interrupted by a trip to the background; it develops again, whole")
            for url in keepsakeVideos { try? FileManager.default.removeItem(at: url) }
            abandonedToRetry = true
            currentShotID = nil; currentStage = nil; return false
        }

        // Deleted or purged in the Dark Room while it developed? Then it is gone, as asked: save nothing
        // (review round 3, 2026-11-14: it used to land in Photos anyway).
        guard await DarkRoomStore.shared.contains(shot.id) else {
            cameraLog("DARKROOM: shot \(shot.id) was deleted while it developed; not saved")
            for url in keepsakeVideos { try? FileManager.default.removeItem(at: url) }
            currentShotID = nil; currentStage = nil
            return true
        }

        // The eye broke (an engineering failure: a model that failed to load, an error mid-reply). The
        // words are the shot's second frame, so look again rather than save without them: the shot stays
        // queued and develops again after the lane's settle, up to `eyeTries` looks in all, then saves
        // with no words as before. Counted in the record, so a crash loop can't retry forever either.
        if case .broke(let reason) = result.perception, config.effectiveUseEye {
            let failures = (shot.eyeFailures ?? 0) + 1
            if failures < Self.eyeTries {
                var r = shot; r.eyeFailures = failures
                try? await DarkRoomStore.shared.update(r)
                cameraLog("DARKROOM: the eye broke on shot \(shot.id) (\(reason)); look \(failures) of \(Self.eyeTries), trying again")
                for url in keepsakeVideos { try? FileManager.default.removeItem(at: url) }
                currentShotID = nil; currentStage = nil
                return true
            }
            cameraLog("DARKROOM: the eye broke on shot \(shot.id) \(failures) times; saving it without words")
        }

        // Which words frame 2 shows — the eye's full perception, or the (possibly condensed)
        // version the hand drew from. Same rule as the live shutter.
        currentStage = .saving
        let frameTwoWords = config.frameTwoShows == .fullPerception
            ? result.perception.printableText
            : result.wordsForHand

        // The footer testifies to when and where the photo was TAKEN — the frozen `capturedAt`
        // and `place`, not develop-time — so a shot resumed hours after a crash still stamps its
        // true moment and location. That is reality's receipt.
        var frames = Darkroom.develop(photograph: photograph,
                                      words: frameTwoWords,
                                      drawing: result.drawn?.cgImage,
                                      place: shot.place,
                                      layout: config.layout,
                                      date: shot.footerDate,
                                      wordsCard: config.effectiveWordsCard)
        // A layout can need something this shot didn't make (Drawing only, and no drawing came; Words
        // only, and the eye said nothing). An empty print can't be saved, and a failed save leaves the
        // shot at the front of the queue to fail again on every kick, blocking everything behind it
        // (found by the independent review, 2026-11-14). So it lands in the richest layout it CAN fill.
        if frames.isEmpty {
            let fallback = Layout.fallback(hasEye: !frameTwoWords.isEmpty, hasHand: result.drawn != nil)
            cameraLog("DARKROOM: \(config.layout.rawValue) had nothing to show for shot \(shot.id); saving it as \(fallback.rawValue)")
            frames = Darkroom.develop(photograph: photograph, words: frameTwoWords, drawing: result.drawn?.cgImage,
                                      place: shot.place, layout: fallback, date: shot.footerDate,
                                      wordsCard: config.effectiveWordsCard)
        }
        // And, if asked, each frame as its own file beside the print.
        if config.effectiveSeparateFiles != .off {
            frames += Darkroom.separate(photograph: photograph, words: frameTwoWords, drawing: result.drawn?.cgImage,
                                        place: shot.place, date: shot.footerDate,
                                        square: config.effectiveSeparateFiles == .square,
                                        wordsCard: config.effectiveWordsCard)
        }

        // The invariant's one exit: delete ONLY after Photos confirms the save. Any failure
        // leaves the photo + record on disk to retry.
        #if DEBUG
        let videoBytes = keepsakeVideos.compactMap { try? Data(contentsOf: $0) }
        #endif
        guard await Shot.save(frames + keepsakeImages, videos: keepsakeVideos) else {
            cameraLog("DARKROOM: save failed for shot \(shot.id) — left in queue to retry")
            currentShotID = nil; currentStage = nil
            return false
        }
        await DarkRoomStore.shared.remove(shot)
        // The negative: the machine's workings for this shot stay in the Dark Room for a while so the
        // Developer Tray can open it again (NegativeStore). The prints are already safe in Photos.
        if let trace = DevelopTrace.shared.snapshot(), trace.shotID == shot.id {
            await NegativeStore.shared.keep(trace, id: shot.id, capturedAt: shot.capturedAt,
                                            place: shot.place, limit: Settings.shared.negativesToKeep,
                                            wordsCard: config.effectiveWordsCard)
        }
        #if DEBUG
        // Capture exactly what just landed in Photos, so the layout audit can look at the real
        // saved frames (antenna GET /developed) rather than a side-door recomposition.
        lastDevelopedFrames = (frames + keepsakeImages).compactMap { $0.pngData() }
        lastDevelopedVideos = videoBytes
        lastDevelopedLayout = config.layout.name
        lastDevelopedID = shot.id
        #endif
        arrivals += 1
        ReviewAsk.shotDeveloped()   // counts toward asking for a rating (CameraView, ReviewAsk)
        GettingStarted.shotDeveloped()   // the one-time "Thomas can also draw" nudge, if no hand yet
        currentShotID = nil; currentStage = nil
        return true
    }
}

// ==== LEGO END: 32 The Dark Room Queue (Durable Developing) ====
