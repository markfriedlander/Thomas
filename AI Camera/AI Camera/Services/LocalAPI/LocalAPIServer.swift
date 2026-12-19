//
//  LocalAPIServer.swift
//  AI Camera
//
//  The antenna — the path by which an external process (Claude Code) can drive the
//  camera without going through the SwiftUI shell or Mark's thumbs.
//
//  Adapted from Posey's Services/LocalAPI/LocalAPIServer.swift (2026-07-14), which was
//  itself adapted from Hal Universal's. Port family: Posey 8765, Hal 8766, AI Camera
//  8767. The Keychain/NWListener/HTTP-parsing machinery is Posey's, retyped — including
//  two comments that encode real scars (the cached-token Catalyst bug, and the temp-file
//  token drop that lets a harness self-serve without grepping a redacted log).
//
//  Deliberate divergences from Posey, both because this app is shaped differently:
//
//    1. NO handler injection. Posey injects @Sendable closures because its API drives a
//       stateful ViewModel across an actor boundary. A look is a *pure function*
//       (image + Eye -> Perception), so the server calls `Eye.look` directly. Fewer
//       moving parts, nothing to wire up, nothing to forget to wire up.
//
//    2. NO /command route (yet). Posey has SET_* verbs because it has persistent state
//       to set. We have no Preferences screen and nothing durable to mutate, so a
//       /command route would be a stub that lies about what it does. Per-request
//       overrides on /look cover every experiment we currently want, and are *better*
//       for sweeps: six system prompts in six requests, no state to reset between them.
//       Add /command when there is real state behind it.
//
//  Everything here compiles out of Release builds — see the #if DEBUG below.
//

import Foundation
import FoundationModels   // Guardrails.permissiveContentTransformations
import MLX                // Memory.snapshot() — GET /memory
import Network
import Security
import CoreGraphics
import ImageIO
import UIKit              // UIImage.cgImage — /shoot returns the drawn frame's CGImage
import SharedModelStoreKit

// Posey Task 13 #1 (2026-05-03), adopted here: the entire server compiles only in DEBUG
// builds. Release binaries ship no HTTP runtime, no bearer-token Keychain handling, and
// no port-bind code. The App Store never sees an open socket. Callers are guarded the
// same way.
#if DEBUG

// ==== LEGO START: 10 The Antenna (Class, Token, Address) ====

/// Local HTTP API server — lets Claude Code drive the camera directly over WiFi.
/// Default OFF; toggled from the main screen.
///
/// Port 8767. Auth via a Keychain-backed bearer token that persists across launches.
@MainActor
final class LocalAPIServer {

    static let shared = LocalAPIServer()

    static let port: UInt16 = 8767
    private var listener: NWListener?

    var isRunning: Bool { listener != nil }

    // MARK: — Keychain token

    private static let keychainService = "com.MarkFriedlander.AI-Camera"
    private static let keychainAccount = "localAPIToken"

    static func loadOrCreateToken() -> String {
        let query: [CFString: Any] = [
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: keychainService as CFString,
            kSecAttrAccount: keychainAccount as CFString,
            kSecReturnData:  true
        ]
        var item: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let token = String(data: data, encoding: .utf8) { return token }

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let add: [CFString: Any] = [
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: keychainService as CFString,
            kSecAttrAccount: keychainAccount as CFString,
            kSecValueData:   Data(token.utf8) as CFData
        ]
        SecItemAdd(add as CFDictionary, nil)
        return token
    }

    /// Process-lifetime cache of the bearer token. Posey's scar, inherited deliberately:
    /// this was once a computed property, which silently broke wherever the sandboxed
    /// keychain rejects `SecItemAdd` — `loadOrCreateToken()` then emits a *fresh* UUID on
    /// every access, so the startup log printed token A, the request handler computed
    /// token B, and every request 401'd. Caching at first access makes the token stable
    /// for the process regardless of whether the keychain actually persisted it.
    static let apiToken: String = loadOrCreateToken()

    // MARK: — LAN address

    static func localIPAddress() -> String {
        var best = "127.0.0.1"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return best }
        defer { freeifaddrs(ifaddr) }
        var ptr = ifaddr
        while let iface = ptr?.pointee {
            defer { ptr = ptr?.pointee.ifa_next }
            guard iface.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: iface.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(iface.ifa_addr, socklen_t(iface.ifa_addr.pointee.sa_len),
                        &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: hostname)
            if !ip.isEmpty && ip != "0.0.0.0" { best = ip }
        }
        return best
    }

    var connectionInfo: String {
        "http://\(Self.localIPAddress()):\(Self.port)  token: \(Self.apiToken)"
    }

    // MARK: — Lifecycle

    func start() {
        guard !isRunning else { return }
        do {
            // Capture before the closure to avoid crossing actor boundaries.
            let ip    = Self.localIPAddress()
            let port  = Self.port
            let token = Self.apiToken

            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)

            l.newConnectionHandler = { [weak self] conn in
                conn.start(queue: .global(qos: .userInitiated))
                Task { await self?.handleConnection(conn) }
            }
            l.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    NSLog("CameraAPI: Ready — %@:%d", ip, Int(port))
                    NSLog("CameraAPI: Token — %@", token)
                    // Posey's trick, inherited: drop the address+token at a known temp
                    // path so a host-side harness can read it without grepping the
                    // unified log (which redacts NSLog args as <private> in places).
                    // DEBUG-only file; Release ships neither the antenna nor this writer.
                    let tokenFile = NSTemporaryDirectory() + "ai-camera-api-token.txt"
                    try? "\(ip)\n\(port)\n\(token)\n".write(
                        toFile: tokenFile, atomically: true, encoding: .utf8
                    )
                case .failed(let e):
                    NSLog("CameraAPI: Failed — %@", "\(e)")
                default: break
                }
            }
            l.start(queue: .global(qos: .userInitiated))
            self.listener = l
        } catch {
            NSLog("CameraAPI: Could not start NWListener — %@", "\(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        NSLog("CameraAPI: Stopped")
    }
}

// ==== LEGO END: 10 The Antenna (Class, Token, Address) ====

// ==== LEGO START: 11 HTTP Plumbing (Parse, Respond) ====

extension LocalAPIServer {

    fileprivate struct ParsedRequest {
        let method:  String
        let path:    String
        let token:   String?
        let headers: [String: String]
        let bodyData: Data?
    }

    private func handleConnection(_ conn: NWConnection) async {
        guard let data = await receiveRequest(conn),
              let req  = parseRequest(data) else {
            respond(conn, status: 400, body: #"{"error":"Bad request"}"#)
            return
        }
        guard req.token == Self.apiToken else {
            respond(conn, status: 401, body: #"{"error":"Unauthorized"}"#)
            return
        }
        let (status, body) = await route(req)
        respond(conn, status: status, body: body)
    }

    /// Accumulates TCP chunks until the full HTTP request (headers + body) arrives.
    /// Raw `Data` throughout, so binary image bodies survive intact.
    private func receiveRequest(_ conn: NWConnection) async -> Data? {
        await withCheckedContinuation { cont in
            var buf = Data()
            let sep = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
            var resumed = false

            func finish(_ value: Data?) {
                guard !resumed else { return }
                resumed = true
                cont.resume(returning: value)
            }

            func next() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { chunk, _, done, err in
                    if let chunk { buf.append(chunk) }
                    if let sepRange = buf.range(of: sep) {
                        let headerData = Data(buf[..<sepRange.lowerBound])
                        if let hdrStr = String(data: headerData, encoding: .utf8),
                           let clLine = hdrStr.components(separatedBy: "\r\n")
                               .first(where: { $0.lowercased().hasPrefix("content-length:") }),
                           let cl = Int(clLine.components(separatedBy: ":")
                               .last?.trimmingCharacters(in: .whitespaces) ?? "") {
                            let received = buf.count - sepRange.upperBound
                            if received >= cl { finish(buf); return }
                        } else {
                            finish(buf); return   // no body (e.g. GET)
                        }
                    }
                    if done || err != nil {
                        finish(buf.isEmpty ? nil : buf)
                    } else { next() }
                }
            }
            next()
        }
    }

    fileprivate func parseRequest(_ data: Data) -> ParsedRequest? {
        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let sepRange = data.range(of: sep) else { return nil }

        let headerData = Data(data[..<sepRange.lowerBound])
        guard let hdrStr = String(data: headerData, encoding: .utf8) else { return nil }

        let lines = hdrStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return nil }
        let rp = reqLine.components(separatedBy: " ")
        guard rp.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let ci = line.firstIndex(of: ":") {
                let key = String(line[..<ci]).lowercased().trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: ci)...]).trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        let token: String? = {
            guard let auth = headers["authorization"],
                  auth.lowercased().hasPrefix("bearer ") else { return nil }
            return String(auth.dropFirst(7))
        }()

        let bodySlice = data[sepRange.upperBound...]
        return ParsedRequest(method: rp[0], path: rp[1], token: token,
                             headers: headers,
                             bodyData: bodySlice.isEmpty ? nil : Data(bodySlice))
    }

    private func respond(_ conn: NWConnection, status: Int, body: String) {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized",
                      404: "Not Found", 500: "Internal Server Error"][status] ?? "OK"
        let bodyData = Data(body.utf8)
        let head = """
            HTTP/1.1 \(status) \(reason)\r
            Content-Type: application/json\r
            Content-Length: \(bodyData.count)\r
            Connection: close\r
            \r

            """
        conn.send(content: Data(head.utf8) + bodyData,
                  completion: .contentProcessed { _ in conn.cancel() })
    }
}

// ==== LEGO END: 11 HTTP Plumbing (Parse, Respond) ====

// ==== LEGO START: 12 Routes (Dispatch) ====

extension LocalAPIServer {

    fileprivate func route(_ req: ParsedRequest) async -> (Int, String) {
        switch (req.method, req.path) {
        case ("POST", "/look"):   return await handleLook(req)
        case ("GET",  "/state"):  return handleState()
        case ("GET",  "/models"): return handleModels()
        case ("GET",  "/rotation"): return handleRotation()
        case ("GET",  "/screenshot"): return handleScreenshot()   // sync: drawHierarchy snapshot
        case ("GET",  "/memory"): return await handleMemory()
        case ("GET",  "/thermal"): return await handleThermal()
        case ("POST", "/thermal"): return await handleSetThermal(req)
        case ("POST", "/unload"): return await handleUnload()
        case ("GET",  "/disk"):      return handleDisk()
        case ("GET",  "/repo"):      return await handleRepo(req)
        case ("POST", "/download"):  return await handleDownload(req)
        case ("GET",  "/downloads"): return await handleDownloads()
        case ("POST", "/release"):   return await handleRelease(req)
        case ("GET",  "/locks"):     return handleLocks()
        case ("POST", "/locks"):     return handleSetLocks(req)
        case ("POST", "/draw"):      return await handleDraw(req)
        case ("POST", "/shoot"):     return await handleShoot(req)
        case ("POST", "/develop"):   return await handleDevelop(req)
        case ("GET",  "/developed"): return await handleDeveloped()
        case ("POST", "/press"):     return await handlePress(req)
        // ── The dark room queue: enqueue a real shot, inspect it, drive it. ──
        case ("POST", "/capture"):   return await handleCapture(req)
        case ("GET",  "/darkroom"):  return await handleDarkroom()
        case ("POST", "/darkroom"):  return await handleDarkroomAction(req)
        // ── The live eye: read it, and press its button and its warning's buttons as a finger does. ──
        case ("GET",  "/live"):      return (200, json(LiveEye.shared.report))
        case ("POST", "/awake"):
            // X-State: on | off. Keeps the screen from locking during a long unattended test run (a locked phone
            // stops Thomas, and the antenna with it: the timing run of 2026-12-18). A person keeps it awake by
            // touching it; this is that, for a run with no one holding the phone.
            let on = (req.headers["x-state"] ?? "").lowercased() == "on"
            await MainActor.run { UIApplication.shared.isIdleTimerDisabled = on }
            return (200, json(["awake": on]))
        case ("GET",  "/diary"):
            // The Diary: whether it's kept, how many entries, and the export's text exactly as Share would write it.
            let live = LiveEye.shared
            return (200, json(["keeps": live.keepsDiary, "count": live.diary.count,
                               "export": DiaryExport(entries: live.diary).text]))
        case ("POST", "/diary"):
            // X-Action: keep | unkeep (the switch; unkeep as after its confirmation) | clear (as after its confirmation).
            let live = LiveEye.shared
            switch (req.headers["x-action"] ?? "").lowercased() {
            case "keep": live.keepsDiary = true
            case "unkeep": live.keepsDiary = false
            case "clear": live.clearDiary()
            default: return (400, #"{"error":"X-Action: keep | unkeep | clear"}"#)
            }
            return (200, json(["keeps": live.keepsDiary, "count": live.diary.count]))
        case ("GET",  "/live/frame"):
            // The newest frame the live eye took, as a JPEG: compare it with a screenshot of the viewfinder.
            guard let frame = LiveEye.shared.lastFrame,
                  let data = UIImage(cgImage: frame).jpegData(compressionQuality: 0.8) else {
                return (404, #"{"error":"No live frame yet: turn Live on"}"#)
            }
            return (200, json(["width": frame.width, "height": frame.height, "jpegBase64": data.base64EncodedString()]))
        case ("GET",  "/getting-started"): return (200, json(GettingStarted.report))
        case ("POST", "/getting-started"): return handleGettingStarted(req)
        case ("POST", "/live"):      return await handleLive(req)
        case ("POST", "/gpu-fault"): return await handleGPUFault()
        // ── Driving the app the way a human does: configuration + the two gestures. ──
        case ("GET",  "/settings"):        return await handleGetSettings()
        case ("POST", "/settings"):        return await handleSetSettings(req)
        case ("POST", "/zoom"):            return await handleZoom(req)
        case ("POST", "/focus"):           return await handleFocus(req)
        case ("POST", "/flip"):            return await handleFlip(req)
        case ("POST", "/camera-format"):   return await handleCameraFormat(req)
        case ("POST", "/license"):         return await handleLicense(req)
        case ("POST", "/open"):            return await handleOpen(req)
        case ("POST", "/viewfinder"):      return await handleViewfinder(req)
        case ("GET",  "/trace"):           return await handleGetTrace(req)
        case ("GET",  "/eye"):             return handleGetEye(req)
        case ("GET",  "/negatives"):       return await handleGetNegatives()
        case ("GET",  "/prepare"):         return handleGetPrepare()
        case ("POST", "/prepare"):         return handlePostPrepare(req)
        case ("GET",  "/caches"):          return handleGetCaches()
        case ("POST", "/negatives"):       return await handlePostNegatives(req)
        case ("GET",  "/tray"):            return handleGetTray()
        case ("POST", "/tray"):            return handleScrubTray(req)
        case ("POST", "/cancel-download"): return await handleCancelDownload(req)
        default: return (404, #"{"error":"Not found"}"#)
        }
    }

    /// POST /press — **thumbs on the phone.** Press the shutter, for real, from here.
    ///
    ///   X-Draw: true|false (optional; default true)
    ///
    /// Mark, 2026-07-16: *"You need to have thumbs on the phone. Please add whatever you need
    /// to do that."* And he is right that it was always the charter — the antenna exists so
    /// *"the API can do everything a human can do that isn't blocked by Apple security
    /// policies."* A human points the lens and presses the shutter; this is that.
    ///
    /// The difference from `/shoot` is the whole point: `/shoot` runs the pipeline on a
    /// photograph handed IN (a test file), which is how the flower got drawn — it never
    /// touched the sensor. **This captures from the live lens** (`Lens.current`, the same
    /// camera the viewfinder is showing), runs the identical `Shot` pipeline, and **saves to
    /// Photos** exactly like the button. It is indistinguishable from a real press, except
    /// that it also hands the drawing and the memory numbers back so a session can see what
    /// it took.
    ///
    /// Requires the app foregrounded with the camera on screen — otherwise there is no live
    /// lens, and it says so rather than guessing.
    private func handlePress(_ req: ParsedRequest) async -> (Int, String) {
        // The live lens, and a frame from it — on the main actor, where capture lives.
        let lens = await MainActor.run { Lens.current }
        guard let lens else {
            return (200, json([
                "pressed": false,
                "error": "No live lens. Foreground the app with the camera on screen, then press."
            ]))
        }
        guard let photograph = await lens.capture() else {
            return (200, json(["pressed": false, "error": "The lens returned no frame."]))
        }

        let drawThird = (req.headers["x-draw"] ?? "true") != "false"
        // Optional layout override, so a session can exercise every layout without reaching
        // the app's UI — the raw case name, e.g. `X-Layout: separate`. Absent → whatever the
        // app is set to.
        let layoutOverride = req.headers["x-layout"].flatMap { Layout(rawValue: $0) }
        // A /press is a real press: freeze the live config through the same `capture` the shutter
        // uses. `X-Draw: false` can turn drawing off; nothing here can turn it ON when a thumb
        // wouldn't draw (drawing off in Settings, or a layout with no place for it). Before
        // 2026-11-05 this overwrote the flag and drew by default, a parity gap.
        let config = await MainActor.run {
            ShotConfig.capture(layout: layoutOverride, allowDraw: drawThird)
        }

        let availBefore = processAvailableMemoryMB()
        let started = Date()

        // Returns EVERY saved frame as PNG bytes, not just the drawing — so a session can see
        // the whole triptych (reality, the words, the re-imagining), which is exactly what
        // Mark said we need to diagnose anything: *"Without being able to look at all three
        // we're gonna have some issues."*
        // ⭐ SEPARATE THE ACTIVITIES (Mark, 2026-07-16). The lane does ONLY the heavy model work
        // — see, then draw — and at the end drains the GPU and *waits for iOS to actually reclaim*
        // the models' memory (`ModelLane` settle). Everything after — compositing the frames,
        // saving, base64 — runs OUTSIDE the lane, once that memory is truly gone. That is exactly
        // how the real shutter is built (`CameraView.develop` composites outside the lane), and
        // doing it *inside* here was the bug: a ~130 MB composite landed on top of the drawer's
        // not-yet-reclaimed 2.7 GB and iOS jetsammed the app. The compositing itself is cheap and
        // model-free; it just must not race the reclaim.
        struct PressRaw: Sendable {
            let words: String
            let wordsToHand: String
            let outcome: String
            let drawn: CGImage?
        }
        let raw = await ModelLane.shared.run("press") { () -> PressRaw in
            let (perception, drawnImage, wordsForHand) = await Shot.seeThenDraw(photograph, config: config)
            return PressRaw(words: perception.wireText,
                            wordsToHand: wordsForHand,
                            outcome: perception.wireName,
                            drawn: drawnImage?.cgImage)
        }

        // ── Outside the lane: the model memory has settled. Now build, save, encode. ──
        let (toSave, layoutName): ([UIImage], String) = await MainActor.run {
            let layout = layoutOverride ?? Settings.shared.layout
            // Frame 2 per the user's setting: the full perception, or the condensed words the
            // hand drew from. See `FrameTwoWords`.
            let frameTwo = Settings.shared.frameTwoShows == .fullPerception ? raw.words : raw.wordsToHand
            // The real place, from the live `Place` (`Place.current`) — a remote press stamps the
            // GPS the way a human press does, honoring the raw-coordinate setting via `placeStamp`.
            // nil only if there's no fix yet or it's denied.
            let place = Place.current?.placeStamp
            let f = Darkroom.develop(photograph: photograph,
                                     words: frameTwo,
                                     drawing: raw.drawn,
                                     place: place,
                                     layout: layout,
                                     wordsCard: Settings.shared.wordsCard)
            return (f, layout.name)
        }
        await Shot.save(toSave)
        let framePNGs: [Data] = await MainActor.run { toSave.compactMap { $0.pngData() } }

        let seconds = Date().timeIntervalSince(started)
        let snapshot = MLX.Memory.snapshot()
        let payload: [String: Any] = [
            "pressed":           true,
            "savedToPhotos":     true,
            "seer":              seerWire(config.seer),
            "layout":            layoutName,
            "drewThirdFrame":    raw.drawn != nil,
            // ⭐ The count that answers the "separate images" bug: how many assets landed.
            "savedCount":        framePNGs.count,
            "outcome":           raw.outcome,
            "words":             raw.words,
            // What the hand actually drew from — equals `words` unless it was condensed to fit.
            "wordsToHand":       raw.wordsToHand,
            "width":             photograph.width,
            "height":            photograph.height,
            "totalSeconds":      round(seconds * 100) / 100,
            "mlxPeakMB":         Int(Double(snapshot.peakMemory) / 1_048_576),
            "availableMBBefore": availBefore.isInfinite ? "unavailable" : Int(availBefore),
            "availableMBAfter":  processAvailableMemoryMB().isInfinite ? "unavailable" : Int(processAvailableMemoryMB()),
            // Every saved frame, in save order, base64'd. Reality → words → re-imagining.
            "frames":            framePNGs.map { $0.base64EncodedString() },
            "log":               MemoryLog.shared.recent(60)
        ]
        return (200, json(payload))
    }

    // MARK: - The dark room queue (drive + inspect the real shutter path)

    /// POST /capture — press the shutter **the way the app now does it**: freeze the config,
    /// encode the live frame, enqueue it to the dark room queue, and return *instantly*. Unlike
    /// `/press` (a synchronous measurement that develops inline and hands frames back), this is the
    /// faithful shutter — it exercises the durable queue + worker, which is what `/press` no longer
    /// does. Develops in the background; watch it with `GET /darkroom` and it lands in Photos.
    ///
    /// Headers: `X-Draw: false` (skip frame 3), `X-Layout: <case>` (override layout), and
    /// `X-Hold: true` — enqueue WITHOUT kicking the worker, so the shot sits on disk. That is the
    /// resume test: hold a few, kill+relaunch the app, and confirm `.active` resume develops them.
    private func handleCapture(_ req: ParsedRequest) async -> (Int, String) {
        let lens = await MainActor.run { Lens.current }
        guard let lens else {
            return (200, json(["captured": false,
                               "error": "No live lens. Foreground the app with the camera on screen."]))
        }
        guard let photograph = await lens.capture() else {
            return (200, json(["captured": false, "error": "The lens returned no frame."]))
        }

        let drawThird = (req.headers["x-draw"] ?? "true") != "false"
        let layoutOverride = req.headers["x-layout"].flatMap { Layout(rawValue: $0) }
        let hold = (req.headers["x-hold"] ?? "false") == "true"
        let place = await MainActor.run { Place.current?.placeStamp }

        // Call the SAME intake the shutter uses (`DarkRoomWorker.enqueue`), threading the test knobs
        // through its params — NOT a reimplementation of its freeze/encode/store/kick body. Copying
        // that body is what let /capture silently drift from the real shutter (2026-07-30 parity fix).
        guard let id = await DarkRoomWorker.shared.enqueue(
                photograph, place: place,
                drawsThirdFrame: drawThird, layoutOverride: layoutOverride, kickAfter: !hold) else {
            return (200, json(["captured": false, "error": "Could not encode or enqueue the captured frame."]))
        }
        let (seerName, layoutName) = await MainActor.run {
            (seerWire(Settings.shared.seer), (layoutOverride ?? Settings.shared.layout).name)
        }
        let queued = await DarkRoomStore.shared.pending()
        let pending = queued.count
        // Report what the stored shot WILL do, read back from its frozen config, not the header we
        // sent: the drawing rule (`ShotConfig.capture`) can turn drawing off, and echoing the request
        // made this reply claim a drawing the shot was never going to make (caught 2026-11-05).
        let drawsThird = queued.first { $0.id == id }?.config.drawsThirdFrame
        return (200, json([
            "captured":     true,
            "width":        photograph.width,    // the upright photo's real size (item 17 checks 16:9)
            "height":       photograph.height,
            "held":         hold,
            "id":           id.uuidString,
            "seer":         seerName,
            "drawsThird":   drawsThird as Any,
            "layout":       layoutName,
            "place":        place as Any,
            "pendingCount": pending
        ]))
    }

    /// GET /darkroom — inspect the queue: how many shots are in the bath, the worker's live count,
    /// and each pending shot (id, status, when it was taken, and the parts of its frozen config).
    /// POST /live: X-Action: tap (the live eye's button: opens the warning, or stops it when on) |
    /// start | cancel (the warning's buttons) | speaker (the speaker switch beside the words). Human parity: each flips the state a finger flips
    /// (AntennaUIBridge); the live eye then runs exactly as it does for a person. GET /live reads it.
    /// Getting started (GettingStarted.swift). X-Action: reset (forget the welcome and the nudge, as a fresh
    /// install would) | nudge (show the one-time nudge now, as the first developed shot would) | download (tap
    /// Download on the open hand setup, which shows the license; then POST /license accept).
    private func handleGettingStarted(_ req: ParsedRequest) -> (Int, String) {
        switch req.headers["x-action"] ?? "" {
        case "reset":
            GettingStarted.reset()
            return (200, json(["action": "reset", "message": "Forgot the welcome and the nudge."]))
        case "nudge":
            GettingStarted.shotDeveloped()
            return (200, json(["action": "nudge", "shown": GettingStarted.nudgeShown,
                               "message": "Asked for the nudge as a developed shot would (it shows only once, and only with no hand)."]))
        case "pretend-memory":
            // X-GB: pretend this device has that much memory (0 = the real amount), to see the small-device notes.
            let gb = Double(req.headers["x-gb"] ?? "0") ?? 0
            GettingStarted.pretendMemory(gb: gb)
            return (200, json(["action": "pretend-memory", "memoryGB": GettingStarted.memoryGB,
                               "underRecommendedMemory": GettingStarted.underRecommendedMemory]))
        case "download":
            AntennaUIBridge.shared.tapHandDownload = true
            return (200, json(["action": "download", "message": "Tapped Download on the hand's setup: its license is showing."]))
        default:
            return (400, #"{"error":"Pass X-Action: reset | nudge | download | pretend-memory (X-GB)"}"#)
        }
    }

    private func handleLive(_ req: ParsedRequest) async -> (Int, String) {
        let action = (req.headers["x-action"] ?? "").lowercased()
        let bridge = AntennaUIBridge.shared
        switch action {
        case "tap":
            bridge.tapLiveEye = true
            return (200, json(["action": "tap", "message": "Tapped the live eye's button."]))
        case "speaker":
            // The speaker switch beside the words: a tap toggles speaking (its button calls the same toggle).
            LiveEye.shared.speaks.toggle()
            return (200, json(["action": "speaker", "speaks": LiveEye.shared.speaks]))
        case "signals":
            // The Signals switch under the words: a tap toggles it (its button calls the same toggle).
            LiveEye.shared.showsSignals.toggle()
            return (200, json(["action": "signals", "showsSignals": LiveEye.shared.showsSignals]))
        case "change", "gaze", "text":
            // The Change and Gaze switches on the Signals card, and the Text button (each the same toggle a finger makes).
            let live = LiveEye.shared
            if action == "change" { live.showsChange.toggle() }
            if action == "gaze" { live.showsGaze.toggle() }
            if action == "text" { live.showsWords.toggle() }
            return (200, json(["showsChange": live.showsChange, "showsGaze": live.showsGaze, "showsWords": live.showsWords]))
        case "diary":
            // The Diary button on the Signals card.
            bridge.tapDiary = true
            return (200, json(["action": "diary", "message": "Tapped Diary."]))
        case "start", "cancel":
            bridge.answerLiveWarning = action
            return (200, json(["action": action, "message": "Tapped \(action == "start" ? "Start" : "Cancel") on the live eye's warning."]))
        default:
            return (400, #"{"error":"Pass X-Action: tap | start | cancel | speaker | signals | change | gaze | text | diary"}"#)
        }
    }

    /// POST /gpu-fault: make MLX report an error inside the lane (two arrays that cannot be added), the
    /// same path a GPU failure takes at a wait. Before 2026-12-16 this ended the app (MLX's default
    /// handler); now `ModelLane.run`'s handler records it (GPUFault) and the app goes on. The instrument
    /// for that fix: the answer coming back at all is the proof.
    private func handleGPUFault() async -> (Int, String) {
        #if targetEnvironment(simulator)
        return (409, #"{"error":"MLX does not run in the Simulator"}"#)
        #else
        let caught = await ModelLane.shared.run("gpu-fault") { () -> Bool in
            let a = MLXArray(0 ..< 10, [2, 5])
            let b = MLXArray(0 ..< 15, [3, 5])
            let c = a + b
            eval(c)
            return GPUFault.hasFault
        }
        return (200, json(["survived": true, "faultSeenInsideTheOp": caught,
                           "message": "MLX reported an error inside the lane and Thomas is still running."]))
        #endif
    }

    private func handleDarkroom() async -> (Int, String) {
        let pending = await DarkRoomStore.shared.pending()
        let developing = await MainActor.run { DarkRoomWorker.shared.developingCount }
        let cooling = await MainActor.run { DarkRoomWorker.shared.isCoolingDown }
        let (currentID, currentStage) = await MainActor.run {
            (DarkRoomWorker.shared.currentShotID?.uuidString, DarkRoomWorker.shared.currentStage?.rawValue)
        }
        let iso = ISO8601DateFormatter()
        let shots: [[String: Any]] = pending.map { r in
            [
                "id":         r.id.uuidString,
                "status":     r.status.rawValue,
                "capturedAt": iso.string(from: r.capturedAt),
                "seer":       seerWire(r.config.seer),
                "drawsThird": r.config.drawsThirdFrame,
                "layout":     r.config.layout.name,
                "place":      r.place as Any,
                "unfinishedStarts": r.unfinishedStarts as Any
            ]
        }
        return (200, json([
            "pendingCount":    pending.count,
            "developingCount": developing,
            "coolingDown":     cooling,
            "heldForLive":     DarkRoomWorker.shared.heldForLive,
            "currentShotID":   currentID as Any,
            "currentStage":    currentStage as Any,
            // Every pill on the camera screen right now, as a person sees them (the status area).
            "pills": StatusFeed.shared.messages.map { ["kind": "\($0.kind)", "icon": $0.icon ?? "", "text": $0.text, "spinner": $0.showsSpinner] },
            "shots":           shots
        ]))
    }

    /// POST /darkroom — drive the queue the way the Dark Room's controls do (antenna human-parity,
    /// Mark 2026-07-28: if the antenna can't do what a human can, add the verb). Each action calls the
    /// SAME worker/store method the UI button calls — no parallel copy.
    ///   X-Action: kick     — wake the worker (resume a held queue without a relaunch)
    ///   X-Action: pause    — the Dark Room's Pause button (`worker.pause()`; drives the "Paused" pill/banner)
    ///   X-Action: resume   — the Resume button (`worker.resume()`, which also kicks)
    ///   X-Action: purge    — Purge All (permanent; reconciles the "Developing N" pill via the worker)
    ///   X-Action: remove   — swipe-to-delete one or more; `X-Ids:` comma-separated shot UUIDs (from GET /darkroom)
    ///   X-Action: reorder  — drag-to-reorder; `X-Order:` the shot UUIDs in the new order
    ///   X-Action: again    — a stopped shot's Develop button; `X-Ids:` its UUID
    private func handleDarkroomAction(_ req: ParsedRequest) async -> (Int, String) {
        let action = req.headers["x-action"] ?? ""
        func ids(from header: String) -> [UUID] {
            (req.headers[header] ?? "").split(separator: ",")
                .compactMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespaces)) }
        }
        switch action {
        case "kick":
            await MainActor.run { DarkRoomWorker.shared.kick() }
            return (200, json(["action": "kick", "ok": true]))
        case "pause":
            await MainActor.run { DarkRoomWorker.shared.pause() }
            return (200, json(["action": "pause", "ok": true, "isPaused": true]))
        case "resume":
            await MainActor.run { DarkRoomWorker.shared.resume() }
            return (200, json(["action": "resume", "ok": true, "isPaused": false]))
        case "purge":
            // Through the worker (same path the Dark Room's Purge All now takes), so the counts that
            // drive the capture-screen pill reconcile — deleting straight from the store here left a
            // stale "Developing N" pill, the same bug the UI had (Mark, 2026-07-28).
            let removed = await DarkRoomStore.shared.pending().count
            await DarkRoomWorker.shared.purgeAll()
            return (200, json(["action": "purge", "ok": true, "removed": removed]))
        case "again":
            guard let id = ids(from: "x-ids").first else {
                return (400, #"{"error":"X-Ids: the stopped shot's UUID (from GET /darkroom)"}"#)
            }
            await MainActor.run { DarkRoomWorker.shared.developAgain(id) }
            return (200, json(["action": "again", "ok": true, "id": id.uuidString]))
        case "remove":
            let targets = ids(from: "x-ids")
            guard !targets.isEmpty else {
                return (400, #"{"error":"X-Ids: comma-separated shot UUIDs (from GET /darkroom)"}"#)
            }
            // Same worker path swipe-to-delete takes, so the pill counts reconcile.
            await DarkRoomWorker.shared.remove(ids: targets)
            return (200, json(["action": "remove", "ok": true, "removed": targets.count]))
        case "reorder":
            let order = ids(from: "x-order")
            guard !order.isEmpty else {
                return (400, #"{"error":"X-Order: comma-separated shot UUIDs in the new order"}"#)
            }
            // Same store call the drag-to-reorder makes; the worker develops in `queueOrder`.
            await DarkRoomStore.shared.reorder(order)
            return (200, json(["action": "reorder", "ok": true, "count": order.count]))
        default:
            return (200, json(["ok": false, "error": "Unknown action. Use X-Action: kick | pause | resume | purge | remove | reorder."]))
        }
    }

    // MARK: - Driving the app the way a human does (config + the two gestures)

    /// GET /settings — the full persistent Preferences state. This is the state the LIVE shutter
    /// (`/press`) actually runs on, so a session reads it here before and after changing it.
    private func handleGetSettings() async -> (Int, String) {
        let snap = await MainActor.run { Self.readSettings() }
        return (200, json(snap.dict))
    }

    /// POST /settings — set any persistent Preference, exactly as tapping in Preferences would.
    ///
    /// This was the biggest gap in the antenna: it could override a `/shoot` call per-request but
    /// could never put the APP into a chosen state, so the live shutter could only ever run in
    /// whatever state it happened to be left in. Now a session can configure the app and then
    /// press. Body is a JSON object; every field is optional:
    ///
    ///   {"seer":"apple"|<repo id>, "layout":"<rawValue>", "drawsThirdFrame":true,   // "qwen" is a legacy alias
    ///    "systemPrompt":"…", "temperature":0.8, "frameTwoShows":"sentToHand"|"fullPerception",
    ///    "drawingSize":"native"|"instagram"|"large", "upscaler":"metalFX"|"coreImage",
    ///    "selectedDrawer":"<drawer repo id>", "drawSteps":20,   // the hand + its per-drawer step count
    ///    "useEye":true, "handPrompt":"…", "handStrength":0.6,   // silent loop: eye off → CoreML img2img
    ///    "reset":"prompt"|"everything"}
    private func handleSetSettings(_ req: ParsedRequest) async -> (Int, String) {
        guard let data = req.bodyData,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (400, #"{"error":"POST a JSON object of settings to set"}"#)
        }
        let applied = await MainActor.run { () -> [String] in
            let s = Settings.shared
            var changed: [String] = []
            if let v = obj["seer"] as? String, !v.isEmpty { s.seer = Seer(token: v); changed.append("seer=\(v)") }
            if let v = obj["layout"] as? String, let x = Layout(rawValue: v) { s.layout = x; changed.append("layout=\(v)") }
            if let v = obj["drawsThirdFrame"] as? Bool { s.drawsThirdFrame = v; changed.append("drawsThirdFrame=\(v)") }
            // Which hand, and how many steps it draws with — the drawer picker + step knob a human
            // now has in Preferences. `selectedDrawer` is a drawer repo id (sd-turbo or the CoreML
            // SD-2.1); `drawSteps` sets the CURRENT drawer's per-drawer step count (clamped in the
            // setter). Set the drawer first, then steps, so steps land on the intended hand.
            if let v = obj["selectedDrawer"] as? String, !v.isEmpty { s.selectedDrawer = v; changed.append("selectedDrawer=\(v)") }
            if let v = obj["drawSteps"] as? Int { s.setDrawSteps(v, for: s.selectedDrawer); changed.append("drawSteps=\(s.drawSteps(for: s.selectedDrawer))") }
            // Silent loop (eye off → the CoreML hand reads the photo directly).
            if let v = obj["useEye"] as? Bool { s.useEye = v; changed.append("useEye=\(v)") }
            if let v = obj["handPrompt"] as? String { s.handPrompt = v; changed.append("handPrompt") }
            if let v = obj["handStrength"] as? Double { s.handStrength = v; changed.append("handStrength=\(v)") }
            if let v = obj["systemPrompt"] as? String { s.systemPrompt = v; changed.append("systemPrompt") }
            if let v = obj["temperature"] as? Double { s.temperature = v; changed.append("temperature=\(v)") }
            if let v = obj["frameTwoShows"] as? String, let x = FrameTwoWords(rawValue: v) { s.frameTwoShows = x; changed.append("frameTwoShows=\(v)") }
            if let v = obj["drawingSize"] as? String, let x = DrawingSize(rawValue: v) { s.drawingSize = x; changed.append("drawingSize=\(v)") }
            if let v = obj["upscaler"] as? String, let x = UpscaleMethod(rawValue: v) { s.upscaler = x; changed.append("upscaler=\(v)") }
            if let v = obj["pictureShape"] as? String, let x = PictureShape(rawValue: v) { s.pictureShape = x; changed.append("pictureShape=\(v)") }
            if let v = obj["decoderChoice"] as? String, let x = DecoderChoice(rawValue: v) { s.decoderChoice = x; changed.append("decoderChoice=\(v)") }
            if let v = obj["stampRawCoordinates"] as? Bool { s.stampRawCoordinates = v; changed.append("stampRawCoordinates=\(v)") }
            if let v = (obj["developView"] as? String).flatMap(DevelopView.init) { s.developView = v; changed.append("developView=\(v.rawValue)") }
            if let v = (obj["developmentKeepsake"] as? String).flatMap(DevelopmentKeepsake.init) { s.developmentKeepsake = v; changed.append("developmentKeepsake=\(v.rawValue)") }
            if let v = (obj["separateFiles"] as? String).flatMap(SeparateFiles.init) { s.separateFiles = v; changed.append("separateFiles=\(v.rawValue)") }
            if let v = (obj["wordsCard"] as? String).flatMap(WordsCard.init) { s.wordsCard = v; changed.append("wordsCard=\(v.rawValue)") }
            if let v = obj["negativesToKeep"] as? Int, v > 0 { s.negativesToKeep = v; changed.append("negativesToKeep=\(v)") }
            if let v = obj["reset"] as? String {
                if v == "everything" { s.resetEverything(); changed.append("reset=everything") }
                else if v == "prompt" { s.resetPromptToDefault(); changed.append("reset=prompt") }
            }
            return changed
        }
        var payload = await MainActor.run { Self.readSettings() }.dict
        payload["applied"] = applied
        return (200, json(payload))
    }

    /// A Sendable snapshot of the persistent settings, so it can cross the `MainActor.run`
    /// boundary (a `[String: Any]` can't — `Any` isn't Sendable). `.dict` builds the JSON shape
    /// off the actor.
    private struct SettingsSnapshot: Sendable {
        let seer, layout, frameTwoShows, drawingSize, upscaler, decoderChoice, systemPrompt: String
        let developView, developmentKeepsake: String
        let separateFiles: String
        let wordsCard: String
        let pictureShape: String
        let negativesToKeep: Int
        let drawsThirdFrame: Bool
        let stampRawCoordinates: Bool
        let temperature: Double
        let selectedDrawer: String
        let drawSteps: Int
        let useEye: Bool
        let handPrompt: String
        let handStrength: Double
        // The two facts PrivacyMonitor watches (the privacy lock built on them was removed 2026-12-16).
        let networkAvailable: Bool
        let onCellular: Bool
        let locationAuthorized: Bool
        var dict: [String: Any] {
            ["seer": seer, "layout": layout, "drawsThirdFrame": drawsThirdFrame,
             "stampRawCoordinates": stampRawCoordinates,
             "temperature": temperature, "frameTwoShows": frameTwoShows,
             "drawingSize": drawingSize, "upscaler": upscaler, "decoderChoice": decoderChoice,
             "pictureShape": pictureShape,
             "selectedDrawer": selectedDrawer, "drawSteps": drawSteps,
             "useEye": useEye, "handPrompt": handPrompt, "handStrength": handStrength,
             "systemPrompt": systemPrompt,
             "developView": developView, "developmentKeepsake": developmentKeepsake, "separateFiles": separateFiles, "wordsCard": wordsCard,
             "negativesToKeep": negativesToKeep,
             "network": ["available": networkAvailable,
                         "cellular": onCellular,
                         "locationAuthorized": locationAuthorized]]
        }
    }

    @MainActor
    private static func readSettings() -> SettingsSnapshot {
        let s = Settings.shared
        // Ensure the monitor is live so network/location reads are accurate (idempotent).
        let mon = PrivacyMonitor.shared
        mon.start()
        return SettingsSnapshot(
            seer: s.seer.token, layout: s.layout.rawValue,
            frameTwoShows: s.frameTwoShows.rawValue, drawingSize: s.drawingSize.rawValue,
            upscaler: s.upscaler.rawValue, decoderChoice: s.decoderChoice.rawValue,
            systemPrompt: s.systemPrompt,
            developView: s.developView.rawValue,
            developmentKeepsake: s.developmentKeepsake.rawValue,
            separateFiles: s.separateFiles.rawValue,
            wordsCard: s.wordsCard.rawValue,
            pictureShape: s.pictureShape.rawValue,
            negativesToKeep: s.negativesToKeep,
            drawsThirdFrame: s.drawsThirdFrame,
            stampRawCoordinates: s.stampRawCoordinates,
            temperature: s.temperature,
            selectedDrawer: s.selectedDrawer,
            drawSteps: s.drawSteps(for: s.selectedDrawer),
            useEye: s.useEye,
            handPrompt: s.handPrompt,
            handStrength: s.handStrength,
            networkAvailable: mon.isNetworkAvailable,
            onCellular: mon.isOnCellular,
            locationAuthorized: mon.isLocationAuthorized)
    }

    /// POST /zoom — drive the zoom the way a pinch does (a pinch just calls `lens.zoom`). Reports
    /// the RAW device bounds first, which is SAFE to read; then, if `X-Zoom` is given, applies it,
    /// which reads `zoomRange` and is the suspected zoom-crash site. `X-Zoom: max` pushes past the
    /// 12× cap on purpose; a number sets an absolute factor. If `deviceMin` in `bounds` ever comes
    /// back above `cap`, that alone is the bug: `zoomRange` traps on read.
    private func handleZoom(_ req: ParsedRequest) async -> (Int, String) {
        let live = await MainActor.run { Lens.current }
        guard let lens = live else {
            return (200, json(["ok": false, "error": "No live lens. Foreground the camera on screen, then zoom."]))
        }
        let bounds = await MainActor.run { lens.rawZoomBounds ?? [:] }
        if let z = req.headers["x-zoom"] {
            let factor: CGFloat
            switch z {
            case "max": factor = 999          // over the top on purpose; applyZoom clamps, or traps
            case "min": factor = 0
            default:    factor = CGFloat(Double(z) ?? 1)
            }
            // The next line reads `zoomRange`. If the range is backwards, it does not return —
            // which is exactly the diagnosis. The console/log carries the trap.
            let now = await MainActor.run { () -> Double in lens.zoom(by: factor, from: 1); return Double(lens.zoom) }
            return (200, json(["ok": true, "bounds": bounds, "requested": z, "zoom": now]))
        }
        return (200, json(["ok": true, "bounds": bounds, "zoom": bounds["current"] ?? 1]))
    }

    /// POST /focus: what a finger does on the viewfinder. `X-Point: x,y` (screen points, as
    /// `pictureRectOnScreen` in /rotation gives them) or `X-Point: centre` taps there; `X-Lock: 1`
    /// makes it a press and hold; `X-Bias: <stops>` is the brightness drag; `X-Reset: 1` hands
    /// control back to the camera. With no header it only reads. The square on screen follows,
    /// because it watches the same Lens state a finger sets.
    private func handleFocus(_ req: ParsedRequest) async -> (Int, String) {
        let live = await MainActor.run { Lens.current }
        guard let lens = live else {
            return (200, json(["ok": false, "error": "No live lens. Foreground the camera on screen."]))
        }
        let result: [String: Any] = await MainActor.run {
            var r: [String: Any] = ["ok": true]
            if req.headers["x-reset"] == "1" { lens.resetFocus() }
            if let spec = req.headers["x-point"] {
                var point: CGPoint?
                if spec == "centre" || spec == "center" {
                    let d = lens.diagnostics
                    if let p = d["pictureRectOnScreen"] as? [Double], p.count == 4 {
                        point = CGPoint(x: p[0] + p[2] / 2, y: p[1] + p[3] / 2)
                    }
                } else {
                    let n = spec.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                    if n.count == 2 { point = CGPoint(x: n[0], y: n[1]) }
                }
                if let point {
                    r["accepted"] = lens.focus(atScreenPoint: point, lock: req.headers["x-lock"] == "1")
                } else {
                    r["ok"] = false; r["error"] = "X-Point must be x,y in screen points, or centre"
                }
            }
            if let b = req.headers["x-bias"], let ev = Float(b) { lens.setExposureBias(ev) }
            r["focus"] = lens.focusDiagnostics
            return r
        }
        return (200, json(result))
    }

    /// POST /flip — switch the camera the way the flip glyph does (`lens.flip`), then hand back a
    /// frame from the NEW camera so its mirroring and orientation can be eyeballed — the exact
    /// things that couldn't be judged when the selfie flip shipped compile-only. Optional
    /// `X-Camera: front|back` forces a side instead of toggling.
    private func handleFlip(_ req: ParsedRequest) async -> (Int, String) {
        let live = await MainActor.run { Lens.current }
        guard let lens = live else {
            return (200, json(["ok": false, "error": "No live lens. Foreground the camera on screen."]))
        }
        let position: String = await MainActor.run {
            if let want = req.headers["x-camera"] { lens.setCamera(front: want == "front") }
            else { lens.flip() }
            return lens.isFront ? "front" : "back"
        }
        // Let the reconfigured session settle before we capture from the new camera.
        try? await Task.sleep(for: .milliseconds(400))
        let cg = await lens.capture()
        var payload: [String: Any] = ["ok": true, "position": position]
        if let cg {
            let png = await MainActor.run { UIImage(cgImage: cg).pngData() }
            if let png {
                payload["frame"] = png.base64EncodedString()
                payload["width"] = cg.width
                payload["height"] = cg.height
            }
        }
        if payload["frame"] == nil {
            payload["note"] = "flip succeeded but the capture returned no frame (session may still be settling — try /flip again or /press)"
        }
        return (200, json(payload))
    }

    /// POST /cancel-download — cancel an in-flight download, as the Cancel button does. Keyed by
    /// `X-Repo` (the download's id, same key `/download` starts it under).
    private func handleCancelDownload(_ req: ParsedRequest) async -> (Int, String) {
        guard let repoID = req.headers["x-repo"], !repoID.isEmpty else {
            return (400, #"{"error":"Pass the repo in an X-Repo header"}"#)
        }
        await MainActor.run { MLXModelDownloader.shared.cancelDownload(modelID: repoID) }
        return (200, json(["repo": repoID, "cancelled": true]))
    }

    /// POST /license — drive the Download → license → Accept flow a human taps through, so the
    /// antenna exercises the real gate (and its sheet can be screenshotted), not the bypass `/download`
    /// takes. `X-Repo` names the model; `X-Action` is `show` (default — present the license sheet on
    /// the capture screen), `accept` (dismiss it and start the download via the SAME `startModelDownload`
    /// the button's Accept calls), or `cancel` (dismiss without downloading). Added 2026-07-28 on Mark's
    /// directive: if the antenna can't do what a human can, add the verb.
    private func handleLicense(_ req: ParsedRequest) async -> (Int, String) {
        guard let repoID = req.headers["x-repo"], !repoID.isEmpty else {
            return (400, #"{"error":"Pass the repo in an X-Repo header"}"#)
        }
        guard let model = ModelCatalog.model(id: repoID) else {
            return (404, json(["error": "Unknown model \(repoID) — not in the catalog."]))
        }
        let action = (req.headers["x-action"] ?? "show").lowercased()
        switch action {
        case "accept":
            AntennaUIBridge.shared.licenseModel = nil
            startModelDownload(model)
            return (200, json(["repo": repoID, "action": "accept", "started": true,
                               "message": "License accepted; download started via the same path the Accept button takes. Poll GET /downloads."]))
        case "cancel":
            AntennaUIBridge.shared.licenseModel = nil
            return (200, json(["repo": repoID, "action": "cancel", "dismissed": true]))
        default:
            AntennaUIBridge.shared.licenseModel = model
            return (200, json(["repo": repoID, "action": "show", "presented": true,
                               "message": "Presenting \(model.displayName)'s license sheet on the capture screen. Screenshot it, then POST /license with X-Action: accept."]))
        }
    }

    /// GET /trace: the Developer Tray's raw material. The most recent draw's per-step latents, each
    /// decoded to a picture with TAESD (`DeveloperTray.decode`, the same decode the keepsakes use), in
    /// step order, as base64 PNGs. Real data only. `mode` says which view was recorded ("working" or
    /// "guess"); set it with POST /settings {"developView": ...}, the same switch Preferences flips.
    /// Decodes in the model lane, so it never overlaps a shot. `X-Every: n` keeps every nth step.
    private func handleGetTrace(_ req: ParsedRequest) async -> (Int, String) {
        guard let t = DevelopTrace.shared.snapshot(), !t.latents.isEmpty else {
            return (404, #"{"error":"No trace yet. Develop a shot that draws frame 3 first."}"#)
        }
        let every = max(1, Int(req.headers["x-every"] ?? "1") ?? 1)
        let frames = await ModelLane.shared.run("trace") { DeveloperTray.decode(t, every: every) }
        guard let frames else { return (500, #"{"error":"Could not decode the trace."}"#) }
        let pngs = frames.images.compactMap { UIImage(cgImage: $0).pngData()?.base64EncodedString() }
        return (200, json([
            "mode": t.isGuess ? "guess" : "working",
            "hand": t.hand,
            "prompt": t.prompt,
            "stepsPlanned": t.steps,
            "stepsRecorded": t.latents.count,
            "steps": frames.steps,
            "latentShape": t.shape,
            "framesBase64": pngs,
        ]))
    }

    /// GET /eye: the eye's workings for the most recent shot (EyeWorkings.swift), as the tray reads
    /// them. Real data: per word piece, its share of attention on the picture and its five most-looked-at
    /// squares (index = row * cols + col); the grid; the recorder's own cost; and the summary's
    /// variance. `X-Square: n` adds that square's full raw numbers; `X-Full: 1` adds every piece's whole
    /// gaze map. 404 when the last shot's eye could not be watched (Apple's eye, SmolVLM, no shot yet).
    private func handleGetEye(_ req: ParsedRequest) -> (Int, String) {
        guard let t = DevelopTrace.shared.snapshot() else {
            return (404, #"{"error":"No shot yet."}"#)
        }
        guard let e = t.eye else {
            return (404, json(["error": "This shot's eye did not record its workings.",
                               "eye": t.eyeName ?? "none"]))
        }
        let full = req.headers["x-full"] == "1"
        let pieces: [[String: Any]] = e.pieces.map { p in
            let top = p.gaze.enumerated().sorted { $0.element > $1.element }.prefix(5)
            var d: [String: Any] = [
                "text": p.text,
                "imageShare": p.imageShare,
                "top": top.map { ["square": $0.offset, "value": $0.element] },
            ]
            if full { d["gaze"] = p.gaze; d["context"] = p.context }
            return d
        }
        var out: [String: Any] = [
            "shotID": t.shotID?.uuidString ?? "",
            "model": e.model,
            "rows": e.rows, "cols": e.cols, "width": e.width,
            "squares": e.squares,
            "done": e.done,
            "recorderMS": e.recorderMS,
            "pieceCount": e.pieces.count,
            "text": e.pieces.map(\.text).joined(),
            "pieces": pieces,
        ]
        if full { out["promptPieces"] = e.promptPieces; out["promptImagePositions"] = e.promptImagePositions }
        if let n = req.headers["x-square"].flatMap(Int.init) { out["square"] = ["index": n, "numbers": Array(e.numbers(ofSquare: n))] }
        return (200, json(out))
    }

    /// GET /prepare: the hand preparation (HandPreparation) as the card and pill show it.
    private func handleGetPrepare() -> (Int, String) {
        let p = HandPreparation.shared
        let repo = Settings.shared.selectedDrawer
        let phase: String = { switch p.phase {
            case .idle: return "idle"; case .preparing: return "preparing"; case .done: return "done"
            case .failed(let m): return "failed: \(m)" } }()
        return (200, json(["phase": phase, "repo": p.repoID ?? "", "reason": p.reason,
                           "stage": p.stage, "stageCount": p.stageCount, "stageName": p.stageName,
                           "elapsed": Int(p.elapsed), "selectedDrawer": repo,
                           "begun": p.begun, "waitingToCool": p.waitingToCool,
                           "preparedForThisBuild": HandPreparation.isPrepared(repo),
                           "build": HandPreparation.currentBuild,
                           "lastSeconds": HandPreparation.lastSeconds(repo) ?? -1,
                           // Every finished prepared copy Core ML holds for Thomas, and their size: one
                           // after a preparation, never a pile from earlier builds (reapStalePreparations).
                           "preparedCopies": e5rtFinishedBundles().count,
                           "preparedCopiesMB": e5rtFinishedBundles().reduce(0) { $0 + NegativeStore.size(of: $1) } / 1_048_576,
                           "pill": StatusFeed.shared.messages.first { $0.kind == .hand }?.text ?? ""]))
    }

    /// POST /prepare  X-Action: start (what finishing the download does) | forget (pretend this build
    /// was never prepared, to exercise the after-update path) | afterlaunch (run the camera's check).
    private func handlePostPrepare(_ req: ParsedRequest) -> (Int, String) {
        let repo = req.headers["x-repo"] ?? Settings.shared.selectedDrawer
        switch (req.headers["x-action"] ?? "").lowercased() {
        case "start": Task { await HandPreparation.shared.prepare(repo, reason: "antenna") }
        case "forget": HandPreparation.forget(repo)
        case "failnext": HandPreparation.failNext = true
        case "afterlaunch": Task { await HandPreparation.shared.prepareAfterLaunchIfNeeded() }
        // The exact signal the downloader posts when the last file lands (MLXModelDownloader), so the
        // download-then-prepare path is exercised without re-downloading 1.1 GB.
        case "downloaded": NotificationCenter.default.post(name: .mlxModelDidDownload, object: nil, userInfo: ["modelID": repo])
        default: return (400, #"{"error":"X-Action: start | forget | failnext | afterlaunch | downloaded"}"#)
        }
        return (200, json(["ok": true, "repo": repo]))
    }

    /// GET /caches: every file under Library/Caches with its size (where Core ML keeps the prepared
    /// hand), largest first, so an interrupted preparation's leftovers can be seen, not guessed.
    private func handleGetCaches() -> (Int, String) {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        var rows: [(String, Int)] = []
        if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) {
            for case let u as URL in e {
                let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                if v?.isDirectory == true {
                    if u.lastPathComponent.hasSuffix(".bundle") { rows.append((u.path.replacingOccurrences(of: root.path, with: "") + "/", NegativeStore.size(of: u))) }
                    continue
                }
                rows.append((u.path.replacingOccurrences(of: root.path, with: ""), v?.fileSize ?? 0))
            }
        }
        rows.sort { $0.1 > $1.1 }
        return (200, json(["totalMB": NegativeStore.size(of: root) / 1_048_576,
                           "entries": rows.prefix(40).map { ["path": $0.0, "bytes": $0.1] }]))
    }

    /// GET /negatives: the Dark Room's kept negatives (NegativeStore), newest first, with their size.
    private func handleGetNegatives() async -> (Int, String) {
        let list = await NegativeStore.shared.list()
        let bytes = await NegativeStore.shared.totalBytes()
        let rows: [[String: Any]] = list.map { n in
            ["id": n.id.uuidString, "capturedAt": ISO8601DateFormatter().string(from: n.capturedAt),
             "words": n.firstWords, "eye": n.eyeName ?? "", "hasWorkings": n.eye != nil,
             "steps": n.latentCount, "hasDrawing": n.hasDrawing]
        }
        return (200, json(["count": list.count, "keep": Settings.shared.negativesToKeep,
                           "bytes": bytes, "negatives": rows]))
    }

    /// POST /negatives  X-Delete: <id> (swipe one away) | X-Action: clear (Preferences' Clear button).
    /// Only negatives: the prints in Photos are never touched.
    private func handlePostNegatives(_ req: ParsedRequest) async -> (Int, String) {
        if let raw = req.headers["x-delete"], let id = UUID(uuidString: raw) {
            await NegativeStore.shared.remove(id)
            return (200, json(["deleted": raw]))
        }
        if (req.headers["x-action"] ?? "").lowercased() == "clear" {
            await NegativeStore.shared.removeAll()
            return (200, json(["cleared": true]))
        }
        return (400, #"{"error":"X-Delete: <id> or X-Action: clear"}"#)
    }

    /// GET /tray: what the open Developer Tray is showing (instrument, don't infer): the timeline, the
    /// frame on screen, its caption, live-follow state, and how many step previews are decoded.
    private func handleGetTray() -> (Int, String) {
        guard let m = TrayModel.current else {
            return (404, #"{"error":"The Developer Tray is not open."}"#)
        }
        let names = m.frames.map { f -> String in
            switch f {
            case .reality: return "reality"
            case .intake: return "intake"
            case .numbers: return "numbers"
            case .gaze(let i): return "gaze\(i)"
            case .words: return "words"
            case .mixing: return "mixing"
            case .step(let k): return "step\(k)"
            case .finished: return "finished"
            }
        }
        var look: [String: Any] = [:]
        if let l = m.currentLook {
            look = ["picture": l.picture, "instructions": l.instructions, "said": l.said, "markers": l.markers]
        }
        let lit: [[String: Any]] = m.eyeWords.indices.compactMap { v in
            guard case .lit(let level) = m.wordState(v), level > 0.12 else { return nil }
            return ["word": m.eyeWords[v].text, "index": v, "light": level]
        }.sorted { ($0["light"] as? Float ?? 0) > ($1["light"] as? Float ?? 0) }
        return (200, json([
            "shotID": m.shotID.uuidString,
            "followsQueue": m.followsQueue,
            "screenKeptAwake": UIApplication.shared.isIdleTimerDisabled,
            "frames": names,
            "index": m.index,
            "chapter": m.chapter(of: m.current).rawValue,
            "silentLoop": m.silentLoop,
            "handIsMLX": m.handIsMLX,
            "handWordsRead": m.handWordsRead.map { ["read": $0.read, "of": $0.of] } ?? [:],
            "plannedPasses": m.trace?.plan?.passes ?? -1,
            "upcoming": m.upcoming,
            "nothingKept": m.nothingKept,
            "phase": { switch m.current.phase { case .picture: return "picture"; case .words: return "words"; case .drawing: return "drawing" } }(),
            "handWords": m.handWords,
            "wasShortened": m.wasShortened,
            "chapters": m.chapterSpans.map { ["chapter": $0.chapter.rawValue, "first": $0.first, "last": $0.last] },
            "title": m.title,
            "fact": m.fact ?? "",
            "helpTitle": m.helpTitle,
            "helpBody": m.helpBody,
            "following": m.following,
            "previewsDecoded": m.previews.count,
            "drawingDone": m.drawingDone,
            "chromeVisible": m.chromeVisible,
            "helpOpen": m.helpOpen,
            "word": m.currentWord?.text ?? "",
            "words": m.eyeWords.map(\.text),
            "look": look,
            "litWords": Array(lit.prefix(8)),
            "selectedSquare": m.selectedSquare ?? -1,
            "comparedSquare": m.comparedSquare ?? -1,
            "mostLookedSquare": m.mostLookedSquare ?? -1,
            "likenessReady": m.likeness != nil,
            "lightScale": m.lightScale,
            "pictureScale": m.pictureScale,
            "intake": m.trace?.intake.map { ["pictureTokens": $0.pictureTokens as Any, "inputTokens": $0.inputTokens,
                                             "wordPieces": $0.wordPieces, "lookSeconds": $0.lookSeconds,
                                             "writeSeconds": $0.writeSeconds] } ?? [:],
            "squareLightMax": m.squareLight?.max() ?? -1,
            "openSquare": m.openSquare ?? -1,
        ]))
    }

    /// POST /tray, for human parity with every control on the tray:
    ///   X-Index: n (drag the slider to moment n) | live (tap Live) | next | prev (the ‹ › buttons)
    ///   X-Word: i (tap word i in the sentence)
    ///   X-Square: n (tap square n on the picture; again to let go) | close (dismiss the numbers sheet)
    ///   X-Chapter: lens | eye | hand (tap a chapter in the top pill)
    ///   X-Tap: numbers (the "2,048 numbers" pill) | picture (show/hide the pills) | help ("?") | close
    private func handleScrubTray(_ req: ParsedRequest) -> (Int, String) {
        guard TrayModel.current != nil else { return (404, #"{"error":"The Developer Tray is not open."}"#) }
        let bridge = AntennaUIBridge.shared
        if let w = req.headers["x-word"].flatMap(Int.init) {
            bridge.trayTap = "word:\(w)"; return (200, json(["tapped": "word \(w)"]))
        }
        if let sq = req.headers["x-square"] {
            bridge.trayTap = sq.lowercased() == "close" ? "close" : "square:\(Int(sq) ?? 0)"
            return (200, json(["tapped": "square \(sq)"]))
        }
        if let c = req.headers["x-chapter"]?.lowercased() {
            guard TrayChapter(rawValue: c) != nil else { return (400, #"{"error":"X-Chapter: lens | eye | hand"}"#) }
            bridge.trayTap = "chapter:\(c)"; return (200, json(["tapped": "chapter \(c)"]))
        }
        if let tap = req.headers["x-tap"]?.lowercased() {
            let map = ["numbers": "numbers", "picture": "picture", "help": "help", "close": "dismiss", "nextshot": "next"]
            guard let t = map[tap] else { return (400, #"{"error":"X-Tap: numbers | picture | help | close | nextshot"}"#) }
            bridge.trayTap = t; return (200, json(["tapped": tap]))
        }
        let raw = (req.headers["x-index"] ?? "").lowercased()
        switch raw {
        case "live": bridge.trayScrubTo = -1
        case "next": bridge.trayTap = "step:1"
        case "prev": bridge.trayTap = "step:-1"
        default:
            guard let n = Int(raw) else { return (400, #"{"error":"X-Index: <moment number> | live | next | prev"}"#) }
            bridge.trayScrubTo = n
        }
        return (200, json(["moved": raw]))
    }

    /// POST /viewfinder: show a still photograph in the viewfinder instead of the live sensor, for App
    /// Store screenshots taken with `devicectl` (real chrome, real Dynamic Island, one of Mark's photos).
    /// Body = image bytes (JPEG/PNG/HEIC). `X-Action: clear` (or an empty body) puts the live camera back.
    /// The shutter is untouched: a press still captures the sensor. See `AntennaUIBridge.viewfinderStill`.
    private func handleViewfinder(_ req: ParsedRequest) async -> (Int, String) {
        let clear = (req.headers["x-action"] ?? "").lowercased() == "clear"
        if clear || req.bodyData == nil {
            AntennaUIBridge.shared.viewfinderStill = nil
            return (200, json(["viewfinder": "live", "message": "Live camera restored."]))
        }
        guard let data = req.bodyData, let image = UIImage(data: data) else {
            return (400, #"{"error":"POST image bytes (JPEG/PNG/HEIC), or X-Action: clear"}"#)
        }
        AntennaUIBridge.shared.viewfinderStill = image
        return (200, json(["viewfinder": "still",
                           "pixels": "\(Int(image.size.width * image.scale))x\(Int(image.size.height * image.scale))",
                           "message": "Still shown in the viewfinder. Screenshot with devicectl; X-Action: clear to restore."]))
    }

    /// POST /open — open one of the app's interior screens the way a human's finger does, then screenshot
    /// it with `devicectl`. This sets a request on `AntennaUIBridge`; the view that OWNS the real control
    /// (the Preferences gear, the dark-room pill, the "Browse Model Library" row) mirrors it into its own
    /// state, so what opens is exactly what a tap opens — never a parallel presenter (Mark, 2026-07-28:
    /// "why aren't there verbs to tap what a human would?"). Replaces the old `openScreen`, which shoved
    /// each view onstage as its own sheet — a false path no human ever produced (Model Library, especially,
    /// lives INSIDE Preferences, never as a lone sheet over the viewfinder).
    ///
    ///   X-Screen: preferences | darkroom | modellibrary | capture | preparing | photos | about
    /// (`capture` backs all the way out to the bare capture screen, the way tapping Done does — so the
    /// antenna can return home, not only open interior screens. `photos` taps the Photos glyph, which leaves for the system Photos app; `about` pushes
    /// the About screen inside Preferences.)
    private func handleOpen(_ req: ParsedRequest) async -> (Int, String) {
        let screen = (req.headers["x-screen"] ?? "").lowercased()
        let bridge = AntennaUIBridge.shared
        switch screen {
        case "preferences", "prefs":
            // Optional X-Section: scroll to that section's id (models, eye, hand, developing, ...).
            if let section = req.headers["x-section"], !section.isEmpty {
                bridge.scrollPreferencesTo = section.lowercased()
            }
            // Optional X-Help: open that "?" card (temperature, prompt, frame.eye, preferences, ...).
            if let topic = req.headers["x-help"], !topic.isEmpty {
                bridge.prefsHelp = topic.lowercased()
            }
            bridge.tapPreferences = true
            return (200, json(["screen": "preferences", "opened": true,
                               "message": "Opened Preferences the way the gear button does. Screenshot with devicectl."]))
        case "tray", "watch":
            // X-Shot: <id> = tap Watch on that developed shot's row (its kept negative).
            if let raw = req.headers["x-shot"], let id = UUID(uuidString: raw) {
                bridge.tapWatchShot = id
                bridge.tapDarkRoom = true
                return (200, json(["screen": "tray", "opened": true, "shot": raw,
                                   "message": "Opened the Dark Room and tapped Watch on that developed shot."]))
            }
            // Open the Dark Room and tap the developing shot's Watch button, as a finger would.
            guard DarkRoomWorker.shared.currentShotID != nil else {
                return (409, #"{"error":"No shot is developing, so there is no Watch button to tap."}"#)
            }
            // X-Follow: queue = tap "Watch the queue" instead (shown when more than one shot is in the bath).
            if ["queue", "all"].contains((req.headers["x-follow"] ?? "").lowercased()) {
                guard DarkRoomWorker.shared.developingCount > 1 else {
                    return (409, #"{"error":"Only one shot is in the bath, so there is no Watch the queue button to tap."}"#)
                }
                bridge.tapWatchAll = true
                bridge.tapDarkRoom = true
                return (200, json(["screen": "tray", "opened": true, "follow": "queue",
                                   "message": "Opened the Dark Room and tapped Watch the queue."]))
            }
            bridge.tapWatch = true
            bridge.tapDarkRoom = true
            return (200, json(["screen": "tray", "opened": true,
                               "message": "Opened the Dark Room and tapped Watch on the developing shot."]))
        case "darkroom", "dark-room", "dark":
            bridge.tapDarkRoom = true
            return (200, json(["screen": "darkroom", "opened": true,
                               "message": "Opened the Dark Room the way its button on the camera screen does. Screenshot with devicectl."]))
        case "modellibrary", "model-library", "library":
            bridge.tapModelLibrary = true
            bridge.expandModel = req.headers["x-model"]   // optional: also open that model's card
            return (200, json(["screen": "modellibrary", "opened": true,
                               "message": "Opened Preferences and pushed the Model Library, the way tapping Browse Model Library does. Screenshot with devicectl."]))
        case "capture", "camera", "home":
            bridge.dismissToCapture = true
            bridge.closePopovers += 1   // and a tap outside any open popover, as a person backing out does
            return (200, json(["screen": "capture", "opened": true,
                               "message": "Backed out to the bare capture screen the way tapping Done does. Screenshot with devicectl."]))
        case "preparing", "preparation":
            guard HandPreparation.shared.isPreparing else {
                return (409, #"{"error":"Nothing is preparing, so there is no Preparing pill to tap."}"#)
            }
            bridge.tapPreparingPill = true
            return (200, json(["screen": "preparing", "opened": true,
                               "message": "Tapped the Preparing for shooting pill; its card is showing on the capture screen. Screenshot with devicectl."]))
        case "photos":
            bridge.tapPhotos = true
            return (200, json(["screen": "photos", "opened": true,
                               "message": "Tapped the Photos glyph, which opens the system Photos app (leaves the camera, same as a human tap)."]))
        case "guide":
            // X-Section: a heading's anchor (e.g. the-developer-tray); X-Query: find-in-page, as typed.
            bridge.guideSection = req.headers["x-section"]
            GuideState.shared.query = req.headers["x-query"] ?? ""
            bridge.tapGuide = true
            return (200, json(["screen": "guide", "opened": true, "section": req.headers["x-section"] ?? "",
                               "query": req.headers["x-query"] ?? "",
                               "message": "Opened Preferences and the Thomas Guide, the way tapping its row does."]))
        case "welcome":
            bridge.tapWelcome = true
            return (200, json(["screen": "welcome", "opened": true, "message": "Opened the welcome, as on first launch."]))
        case "handsetup":
            bridge.tapHandSetup = true
            return (200, json(["screen": "handsetup", "opened": true, "message": "Opened the hand's setup, as the nudge does."]))
        case "about":
            bridge.tapAbout = true
            return (200, json(["screen": "about", "opened": true,
                               "message": "Opened Preferences and pushed the About screen, the way tapping About Thomas does. Screenshot with devicectl."]))
        default:
            return (400, #"{"error":"Pass X-Screen: preferences | darkroom | modellibrary | capture | preparing | photos | about | guide | welcome | handsetup"}"#)
        }
    }

    /// POST /camera-format  X-Size: <width>x<height>  [X-Angle: 0|90|180|270]
    /// Experiment for the Mac's landscape/portrait question (2026-11-13): switch the live camera to
    /// one of the sizes /rotation lists under "formats", and on a Mac to one quarter-turn angle, so
    /// each combination can be looked at in Thomas's window. Not a user feature.
    @MainActor
    private func handleCameraFormat(_ req: ParsedRequest) async -> (Int, String) {
        guard let lens = Lens.current else { return (503, #"{"error":"No lens on screen"}"#) }
        let parts = (req.headers["x-size"] ?? "").split(separator: "x").compactMap { Int32($0) }
        guard parts.count == 2 else { return (400, #"{"error":"X-Size: <width>x<height>"}"#) }
        let angle = req.headers["x-angle"].flatMap { Double($0) }.map { CGFloat($0) }
        let ok = lens.debugUseFormat(width: parts[0], height: parts[1], angle: angle)
        var payload: [String: Any] = ["ok": ok, "size": "\(parts[0])x\(parts[1])", "angle": angle.map { Double($0) } as Any]
        // And the photo this combination actually takes (the same capture the shutter uses), so the
        // field of view and uprightness can be seen, not inferred from the cropped preview.
        if ok {
            try? await Task.sleep(for: .milliseconds(600))
            if let cg = await lens.capture(), let jpg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.7) {
                payload["frame"] = jpg.base64EncodedString()
                payload["width"] = cg.width
                payload["height"] = cg.height
            }
        }
        return (ok ? 200 : 404, json(payload))
    }

    /// POST /shoot — the WHOLE shutter path, end to end, without Mark's thumbs.
    ///
    ///   Body:      the photograph bytes (as /look). Required.
    ///   X-Model:   afm|<repo id>   (optional; default = the loaded seer; "qwen" is a legacy alias)
    ///   X-Draw:    true|false (optional; default true — this route exists to exercise frame 3)
    ///   X-Orientation, X-System-Prompt, X-Temperature — as /look.
    ///
    /// **Why this is not `/draw`.** `/draw` runs the drawer in isolation — no eye, no
    /// photograph resident — and it passed while the real shutter crashed. This route is a
    /// DIAGNOSTIC, not the user path. It runs `Shot.seeThenDraw` directly, which is the model work
    /// the dark-room worker performs for a real shot, and builds the composited frames, so the
    /// memory in flight is the memory of a real shot and the number it reports is what decides
    /// whether the shutter lives. But a press does NOT call `seeThenDraw`; it calls
    /// `DarkRoomWorker.enqueue`, and the worker develops the shot later. So this route bypasses the
    /// real queue and worker, and it does not save to Photos. For the faithful end-to-end shutter
    /// over the antenna, use `/capture`.
    private func handleShoot(_ req: ParsedRequest) async -> (Int, String) {
        guard let data = req.bodyData, !data.isEmpty,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return (400, #"{"error":"POST the photograph bytes"}"#)
        }
        let orientation: CGImagePropertyOrientation = {
            if let s = req.headers["x-orientation"], let n = UInt32(s),
               let o = CGImagePropertyOrientation(rawValue: n) { return o }
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let n = props?[kCGImagePropertyOrientation] as? UInt32 ?? 1
            return CGImagePropertyOrientation(rawValue: n) ?? .up
        }()
        let photograph = raw.uprighted(orientation)

        // Which eye, and whether to draw. Default to the loaded seer, drawing on. An X-Model of
        // "qwen"/"afm"/"apple" maps to the known eyes; any other non-empty value is taken as an
        // MLX repo id (the generalization — you can drive any downloaded eye); absent falls back
        // to the current setting.
        let seer: Seer
        if let m = req.headers["x-model"], !m.isEmpty {
            seer = Seer(token: m)
        } else {
            seer = await MainActor.run { Settings.shared.seer }
        }
        let drawThird = (req.headers["x-draw"] ?? "true") != "false"

        let availBefore = processAvailableMemoryMB()
        let started = Date()

        // The whole shot, in the lane, exactly as the shutter runs it. `run` can't throw and
        // `seeThenDraw` doesn't throw — a failed drawing comes back as `drawn == nil`.
        //
        // (X-Hand-Prompt is gone — the hand style was deactivated 2026-07-16; the hand draws the
        // eye's words, clean. See Shot / Settings.)
        let sizeOverride = req.headers["x-size"].flatMap { DrawingSize(rawValue: $0) }
        let methodOverride = req.headers["x-upscaler"].flatMap { UpscaleMethod(rawValue: $0) }
        // Freeze the config for this measurement, applying the test's header overrides.
        let config = await MainActor.run { () -> ShotConfig in
            var c = ShotConfig.capture()
            c.seer = seer
            c.drawsThirdFrame = drawThird
            if let s = sizeOverride { c.drawingSize = s }
            if let m = methodOverride { c.upscaler = m }
            return c
        }
        struct ShotOut: Sendable { let words: String; let wordsToHand: String; let outcome: String; let drawn: CGImage?; let framePNGs: [Data] }
        let out = await ModelLane.shared.run("shoot") { () -> ShotOut in
            let (perception, drawnImage, wordsForHand) = await Shot.seeThenDraw(photograph, config: config)
            let fullWords = perception.wireText
            // Build the composited frames, so this holds the same memory a real shot holds
            // while everything is still warm — reality's receipt, the words over the world. Also
            // encode them to PNG so the antenna can RETURN the actual composited layout, not just
            // the raw drawing — the only way to eyeball a layout's composition from a host (the
            // finished frames land in Photos, which the antenna can't see). PNG bytes are Sendable.
            let framePNGs = await MainActor.run { () -> [Data] in
                let frameTwo = Settings.shared.frameTwoShows == .fullPerception ? fullWords : wordsForHand
                let frames = Darkroom.develop(photograph: photograph,
                                              words: frameTwo,
                                              drawing: drawnImage?.cgImage,
                                              place: nil,   // footer text; not memory-relevant
                                              layout: Settings.shared.layout,
                                              wordsCard: Settings.shared.wordsCard)
                return frames.compactMap { $0.pngData() }
            }
            return ShotOut(words: fullWords,
                           wordsToHand: wordsForHand,
                           outcome: perception.wireName,
                           drawn: drawnImage?.cgImage,
                           framePNGs: framePNGs)
        }

        let seconds = Date().timeIntervalSince(started)
        let snapshot = MLX.Memory.snapshot()
        var payload: [String: Any] = [
            "shot":              true,
            "seer":              seerWire(seer),
            "drewThirdFrame":    out.drawn != nil,
            "outcome":           out.outcome,
            "words":             out.words,
            // What the hand actually drew from — equals `words` unless it was condensed to fit.
            "wordsToHand":       out.wordsToHand,
            "totalSeconds":      round(seconds * 100) / 100,
            // ⭐ The number Mark asked for — the REAL peak, holding a photograph and the
            // composited frames the way the shutter does, not the drawer alone.
            "mlxPeakMB":         Int(Double(snapshot.peakMemory) / 1_048_576),
            "availableMBBefore": availBefore.isInfinite ? "unavailable" : Int(availBefore),
            "availableMBAfter":  processAvailableMemoryMB().isInfinite ? "unavailable" : Int(processAvailableMemoryMB()),
            "log":               MemoryLog.shared.recent(60)
        ]
        if let drawn = out.drawn, let png = try? Self.pngData(drawn) {
            payload["width"] = drawn.width
            payload["height"] = drawn.height
            payload["pngBytes"] = png.count
            payload["pngBase64"] = png.base64EncodedString()
        }
        // The COMPOSITED layout frame(s) — what actually lands in Photos. One for most layouts, more
        // for Separate. This is how a layout's composition gets eyeballed from a host.
        payload["frameCount"] = out.framePNGs.count
        payload["framesBase64"] = out.framePNGs.map { $0.base64EncodedString() }
        return (200, json(payload))
    }

    /// POST /develop — feed a chosen photograph into the REAL dark room queue, exactly as the Dark
    /// Room's "Load a picture to develop" door does (`DarkRoomWorker.enqueue`). Unlike `/shoot`
    /// (which composes off to the side and hands the frames straight back), this runs the whole
    /// shipping assembly line: freeze the config, durably enqueue, the worker sees + draws +
    /// composites at the CURRENT layout setting, and SAVES to Photos. Returns instantly with the
    /// queue depth; watch it finish with `GET /darkroom`, then look at exactly what landed in
    /// Photos with `GET /developed`.
    ///
    /// This is the layout audit's faithful intake (Mark, 2026-07-28): set the layout with
    /// `POST /settings`, feed a photo here, and the app itself picks and composites the layout the
    /// way a real user's shot does — the one path where a real layout bug actually surfaces.
    ///
    ///   Body:          the photograph bytes (JPEG/PNG/HEIC). Required.
    ///   X-Orientation: the CGImagePropertyOrientation raw value (optional; else read from the file).
    private func handleDevelop(_ req: ParsedRequest) async -> (Int, String) {
        guard let data = req.bodyData, !data.isEmpty,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return (400, #"{"error":"POST the photograph bytes"}"#)
        }
        let orientation: CGImagePropertyOrientation = {
            if let s = req.headers["x-orientation"], let n = UInt32(s),
               let o = CGImagePropertyOrientation(rawValue: n) { return o }
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let n = props?[kCGImagePropertyOrientation] as? UInt32 ?? 1
            return CGImagePropertyOrientation(rawValue: n) ?? .up
        }()
        let photograph = raw.uprighted(orientation)

        let before = await MainActor.run {
            (depth: DarkRoomWorker.shared.developingCount, layout: Settings.shared.layout.name)
        }
        // The one intake path — same call the shutter and the library door use. Freezes the live
        // config (including the current layout) and wakes the worker. Optional `X-Place` stamps a
        // location on this fed-in shot (e.g. the original photo's own GPS, for a marketing frame);
        // a human's library import has none, so it defaults to nil like the "Load a picture" door.
        let placeStamp = req.headers["x-place"].flatMap { $0.isEmpty ? nil : $0 }
        // Optional, as /capture: X-Draw: false (skip frame 3), X-Layout: <case> (freeze this layout), so a
        // test photo can exercise any layout without photographing the room through the live lens.
        let drawThird: Bool? = req.headers["x-draw"].map { $0 != "false" }
        let layoutOverride = req.headers["x-layout"].flatMap { Layout(rawValue: $0) }
        // The footer's date is when the picture was TAKEN (its EXIF), exactly as the Dark Room's "Load pictures"
        // door does; a fed-in photo without one falls back to now, like a shutter press. Without this the route
        // stamped the develop time on an old photo, which no human path does (Studio's review, 2026-11-16).
        let exifProps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let takenAt = DarkRoomView.dateTaken(exifProps)
        await DarkRoomWorker.shared.enqueue(photograph, place: placeStamp, takenAt: takenAt,
                                            takenAtOffset: DarkRoomView.offsetTaken(exifProps),
                                            drawsThirdFrame: drawThird, layoutOverride: layoutOverride)
        let after = await MainActor.run { DarkRoomWorker.shared.developingCount }
        return (200, json([
            "enqueued":    true,
            "layout":      before.layout,     // the layout the app will develop this shot at
            "depthBefore": before.depth,
            "depthAfter":  after,
            "width":       photograph.width,
            "height":      photograph.height
        ]))
    }

    /// GET /developed — the exact composited frames of the most recently developed shot, captured at
    /// the worker's save point (DEBUG only). This is precisely the `[UIImage]` array `Shot.save`
    /// wrote to Photos, so it is the honest "look at what the user sees" for the layout audit, with
    /// no Photos read access needed. Empty until at least one shot has developed since launch.
    private func handleDeveloped() async -> (Int, String) {
        let (frames, layout, id, videos) = await MainActor.run { () -> ([Data], String?, String?, [Data]) in
            (DarkRoomWorker.shared.lastDevelopedFrames,
             DarkRoomWorker.shared.lastDevelopedLayout,
             DarkRoomWorker.shared.lastDevelopedID?.uuidString,
             DarkRoomWorker.shared.lastDevelopedVideos)
        }
        return (200, json([
            "layout":       layout as Any,
            "shotID":       id as Any,
            "frameCount":   frames.count,
            "framesBase64": frames.map { $0.base64EncodedString() },
            "videoCount":   videos.count,
            "videosBase64": videos.map { $0.base64EncodedString() }
        ]))
    }

    /// POST /draw — frame 3, on demand. Words in, a picture out.
    ///
    ///   Body:       the prompt (UTF-8, raw). Required.
    ///   X-Steps:    4         (optional)
    ///   X-Cfg:      0         (optional)
    ///   X-Seed:     12345     (optional — fix it to compare runs)
    ///   X-Unload:   true      (optional — drop the model after, to measure the handoff)
    ///
    /// **This exists before any UI does, deliberately.** The question frame 3 asks first is
    /// not "where does the picture go on screen" — it is *does MLX draw on an iPhone at all,
    /// how long does it take, and what does it cost in memory*. Nobody on Earth has published
    /// that measurement. A route answers it tonight, repeatably, without Mark's thumbs, and
    /// the shutter path can be built on a known quantity instead of a hope.
    ///
    /// Returns the timings, the memory, and **the picture itself, base64'd into the JSON**.
    /// The antenna's `respond` only speaks JSON; rather than grow a binary path and a second
    /// route for one image, it rides in the body. A 512×512 PNG is a few hundred KB — the
    /// waste is real and the simplicity is worth more. The picture is the entire point of the
    /// route, and a measurement I can't look at is how you get a black square you believe in
    /// for five hours (HISTORY, 2026-07-15).
    private func handleDraw(_ req: ParsedRequest) async -> (Int, String) {
        guard let data = req.bodyData, !data.isEmpty,
              let prompt = String(data: data, encoding: .utf8),
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (400, #"{"error":"POST the prompt as the body"}"#)
        }

        var built = Drawing.sdTurbo   // the measurement route draws with sd-turbo; headers tune it
        if let s = req.headers["x-steps"], let v = Int(s) { built.steps = v }
        if let c = req.headers["x-cfg"], let v = Float(c) { built.cfgWeight = v }
        if let s = req.headers["x-seed"], let v = UInt64(s) { built.seed = v }
        // Frozen to a `let` before the lane closure captures it — a captured `var` is a
        // warning today and an error under Swift 6, and this file treats warnings as errors.
        let drawing = built

        // Which developer: `X-Decoder: fast|detailed` forces one for the test; absent → the live
        // setting. Lets the antenna exercise both decode paths (and the memory fallback) directly.
        let decoderOverride = req.headers["x-decoder"].flatMap { DecoderChoice(rawValue: $0) }
        let decoderPreference: DecoderChoice
        if let o = decoderOverride {
            decoderPreference = o
        } else {
            decoderPreference = await MainActor.run { Settings.shared.decoderChoice }
        }

        let availableBefore = processAvailableMemoryMB()
        let started = Date()
        // Through the lane, exactly like a look: one at a time, torn down, settled after.
        // Two `/draw` calls fired at once used to jetsam the process (measured 2026-07-16);
        // now the second waits for the first to finish AND for the phone to reclaim.
        // `run` can't throw, so the throw is captured as a Sendable outcome and rethrown
        // here, preserving the existing do/catch.
        struct DrawOutcome: Sendable { let image: CGImage?; let error: String? }
        let outcome = await ModelLane.shared.run("draw") { () -> DrawOutcome in
            do { return DrawOutcome(image: try await DrawerLoader.shared.draw(drawing, prompt: prompt, decoderPreference: decoderPreference), error: nil) }
            catch { return DrawOutcome(image: nil, error: error.localizedDescription) }
        }
        do {
            guard let image = outcome.image else {
                throw DrawingError.drawFailed(outcome.error ?? "unknown error")
            }
            let seconds = Date().timeIntervalSince(started)

            let png = try Self.pngData(image)
            let snapshot = MLX.Memory.snapshot()
            var payload: [String: Any] = [
                "drew":          true,
                "prompt":        prompt,
                "steps":         drawing.steps,
                "cfgWeight":     drawing.cfgWeight,
                "seed":          drawing.seed.map(String.init) ?? "random",
                "width":         image.width,
                "height":        image.height,
                "totalSeconds":  round(seconds * 100) / 100,
                "secondsPerStep": round(seconds / Double(max(drawing.steps, 1)) * 100) / 100,
                // ⭐ The fork. Draw Things does SD in ~2 GB on a phone; that is the number
                // this is measured against, not a speed.
                "mlxPeakMB":     Int(Double(snapshot.peakMemory) / 1_048_576),
                "mlxActiveMB":   Int(Double(snapshot.activeMemory) / 1_048_576),
                "availableMBBefore": availableBefore.isInfinite ? "unavailable" : Int(availableBefore),
                "availableMBAfter":  processAvailableMemoryMB().isInfinite ? "unavailable" : Int(processAvailableMemoryMB()),
                "pngBytes":      png.count,
                "pngBase64":     png.base64EncodedString()
            ]
            if (req.headers["x-unload"] ?? "false") == "true" {
                await DrawerLoader.shared.unload()
                payload["unloadedAfter"] = true
                payload["availableMBAfterUnload"] = processAvailableMemoryMB().isInfinite
                    ? "unavailable" : Int(processAvailableMemoryMB())
            }
            payload["log"] = MemoryLog.shared.recent(40)
            return (200, json(payload))
        } catch {
            // A refusal is data. Report it rather than swallowing it into a 500.
            return (200, json([
                "drew":  false,
                "error": error.localizedDescription,
                "secondsBeforeFailing": round(Date().timeIntervalSince(started) * 100) / 100,
                "availableMB": processAvailableMemoryMB().isInfinite
                    ? "unavailable" : Int(processAvailableMemoryMB()),
                "log":   MemoryLog.shared.recent(40)
            ]))
        }
    }

    private static func pngData(_ image: CGImage) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out as CFMutableData, "public.png" as CFString, 1, nil) else {
            throw DrawingError.producedNothing
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw DrawingError.producedNothing }
        return out as Data
    }

    /// GET /disk — how much room is actually on the phone, and what the family is using.
    ///
    /// Added 2026-07-15 at Mark's instruction — *"add whatever tools you need to the
    /// antenna"* — in answer to CC asking him how much free space the phone had. The right
    /// response to a question about a measurable fact is an instrument, not a question.
    ///
    /// **Three numbers, on purpose, because they disagree and the disagreement is the
    /// point.** iOS does not have one idea of "free":
    ///
    ///   - `importantUsageMB` — `volumeAvailableCapacityForImportantUsage`. What iOS will
    ///     actually *give* us for something that matters, **including space it would purge
    ///     on our behalf** (other apps' evictable caches). This is the honest
    ///     "can I download a 2.4 GB model" number, and it is the one the downloader's own
    ///     pre-flight uses.
    ///   - `freeMB` — `volumeAvailableCapacity`. Raw unallocated bytes right now. Always
    ///     smaller. This is closest to what Settings shows.
    ///   - `totalMB` — the volume's size.
    ///
    /// Report all three rather than picking one, because a single number here is exactly
    /// the kind of thing that gets quoted later without its definition. NEXT.md says
    /// "~7 GB free" and does not say which of these it means.
    private func handleDisk() -> (Int, String) {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey
        ]
        let v = try? url.resourceValues(forKeys: keys)

        func mb(_ bytes: Int64?) -> Any { bytes.map { Int($0 / 1_048_576) } ?? "unavailable" }

        let repos = SharedModelStore.installedRepos()
        let storeBytes = repos.reduce(Int64(0)) { $0 + SharedModelStore.sizeOnDisk($1) }

        return (200, json([
            "importantUsageMB": mb(v?.volumeAvailableCapacityForImportantUsage),
            "freeMB":           mb(v?.volumeAvailableCapacity.map(Int64.init)),
            "totalMB":          mb(v?.volumeTotalCapacity.map(Int64.init)),
            // What the family is holding, so "where did the disk go" is answerable without
            // a cable. The store is invisible from outside the App Group.
            "storeBytes":       storeBytes,
            "storeMB":          Int(storeBytes / 1_048_576),
            "storeRoot":        SharedModelStore.root.path,
            "models":           repos.map { repo in
                [
                    "repo":      repo,
                    "sizeBytes": SharedModelStore.sizeOnDisk(repo),
                    "sizeMB":    Int(SharedModelStore.sizeOnDisk(repo) / 1_048_576),
                    "claimedBy": SharedModelStore.claimants(modelID: repo)
                ]
            }
        ]))
    }

    /// GET /repo?id=<repo-id> — ask HuggingFace what a repo weighs, **as this app would
    /// fetch it**, before fetching it.
    ///
    /// This is the instrument for the question NEXT.md left open and told us not to guess
    /// at: *"⚠️ Download size UNKNOWN. HuggingFace returned 401 to every attempt to read
    /// SD 2.1 base's file sizes. Don't quote a number — measure it."*
    ///
    /// **Why it lives on the phone rather than in a script on the Mac:** the number that
    /// matters is not "what does this repo contain," it's "what would *our downloader*
    /// pull." Those differ enormously for diffusion repos, which ship the same weights at
    /// several precisions — `matchesMLXPattern` takes every `.safetensors`, so a repo
    /// advertising a 2.4 GB model can cost 12 GB. Asking from inside the app, through the
    /// same filter, is the only version of this question that can't lie.
    ///
    /// `totalMatchedBytes` is therefore the real download. `files` is the itemization, so
    /// a human can see *what* the filter dragged in.
    private func handleRepo(_ req: ParsedRequest) async -> (Int, String) {
        guard let repoID = req.headers["x-repo"], !repoID.isEmpty else {
            return (400, #"{"error":"Pass the repo in an X-Repo header, e.g. X-Repo: stabilityai/sd-turbo"}"#)
        }
        guard let url = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/main?recursive=1") else {
            return (400, json(["error": "Bad repo id: \(repoID)"]))
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25

        struct TreeEntry: Decodable {
            let type: String
            let path: String
            let size: Int64?
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard status == 200 else {
                // A non-200 is a finding, not a failure — 401 is how HuggingFace reports a
                // repo that has been withdrawn or made private, and that is exactly what
                // happened to SD 2.x. Report it as data.
                return (200, json([
                    "repo":       repoID,
                    "httpStatus": status,
                    "reachable":  false,
                    "body":       String(data: data, encoding: .utf8) ?? ""
                ]))
            }
            let entries = try JSONDecoder().decode([TreeEntry].self, from: data)
            let fileEntries = entries.filter { $0.type == "file" }
            let matched = fileEntries.filter { MLXModelDownloader.matchesDownloadPattern($0.path) }
            let matchedBytes = matched.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
            let allBytes = fileEntries.reduce(Int64(0)) { $0 + ($1.size ?? 0) }

            return (200, json([
                "repo":              repoID,
                "httpStatus":        status,
                "reachable":         true,
                "fileCount":         fileEntries.count,
                "matchedFileCount":  matched.count,
                // The number that decides whether this fits on the phone.
                "totalMatchedBytes": matchedBytes,
                "totalMatchedMB":    Int(matchedBytes / 1_048_576),
                "totalMatchedGB":    (Double(matchedBytes) / 1_073_741_824 * 100).rounded() / 100,
                // Everything in the repo, for contrast — the gap between these two is the
                // filter doing its job (or failing to).
                "totalRepoBytes":    allBytes,
                "totalRepoGB":       (Double(allBytes) / 1_073_741_824 * 100).rounded() / 100,
                "files":             matched
                    .sorted { ($0.size ?? 0) > ($1.size ?? 0) }
                    .map { ["path": $0.path, "sizeBytes": $0.size ?? 0] }
            ]))
        } catch {
            return (200, json([
                "repo":      repoID,
                "reachable": false,
                "error":     error.localizedDescription
            ]))
        }
    }

    /// POST /download — pull a model onto the phone, without Mark's thumbs.
    ///
    ///   X-Repo:    mlx-community/Qwen3.5-2B-MLX-4bit    (required)
    ///   X-Size-GB: 1.75                                  (optional — measured if absent)
    ///   X-Force:   true                                  (optional — skip the fit check)
    ///
    /// Mark's standing directive is that the API does everything a human can. A human taps
    /// Download in Preferences; this is that, repeatably, from a harness.
    ///
    /// **This route also closes a hole the port left open, and the hole is worth naming.**
    /// Hal reads a model's size from its curated catalog and hands it to `startDownload`.
    /// AI Camera has no catalog — it has repo ids — and the port replaced the catalog
    /// lookup with a display name and nothing else. But the downloader's pre-flight refuses
    /// outright when `sizeGB` is nil (*"this model's size couldn't be determined"*). So as
    /// ported, **AI Camera's downloader could never have downloaded anything**: it would
    /// have refused every call. It compiled, which is why nobody saw it. Here the size is
    /// *measured* from HuggingFace instead of declared from a catalog — which is the same
    /// move `ProcessMemoryGuard` makes, and for the same reason: this app adopts rather
    /// than orders, so it can look rather than assume.
    private func handleDownload(_ req: ParsedRequest) async -> (Int, String) {
        guard let repoID = req.headers["x-repo"], !repoID.isEmpty else {
            return (400, #"{"error":"Pass the repo in an X-Repo header"}"#)
        }

        let key = sharedStoreKey(forRepoID: repoID)
        if SharedModelStore.isRepoDownloaded(key) {
            return (200, json([
                "repo":     repoID,
                "started":  false,
                "message":  "Already in the shared store.",
                "sizeBytes": SharedModelStore.sizeOnDisk(key)
            ]))
        }

        // If the camera knows this model, take the catalog's terms — the same size and the
        // same file allowlist the Download button in the library would use. The antenna
        // must exercise the path a human exercises, not a parallel one that could pass
        // while the real one is broken. That is the whole point of the directive it exists
        // to serve.
        let known = ModelCatalog.model(id: repoID)

        // Size: caller's figure, else the catalog's, else measured from the repo through
        // the same filter the downloader will apply. Never assumed.
        var sizeGB: Double? = req.headers["x-size-gb"].flatMap(Double.init) ?? known?.sizeGB
        var measured = false
        if sizeGB == nil {
            if let bytes = await Self.measureRepoBytes(repoID) {
                sizeGB = Double(bytes) / 1_073_741_824
                measured = true
            }
        }
        guard let sizeGB else {
            return (200, json([
                "repo":    repoID,
                "started": false,
                "error":   "Couldn't measure \(repoID) from HuggingFace, and no X-Size-GB was given. Refusing rather than starting a download that can't be size-checked."
            ]))
        }

        // Fit check before we start. The downloader has its own pre-flight and will refuse
        // too — this one exists to give the *harness* a structured answer instead of a
        // prose error buried in a download state.
        let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let availBytes = (try? cachesURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        let needBytes = Int64(sizeGB * 1.3 * 1_073_741_824)
        let force = (req.headers["x-force"] ?? "false") == "true"
        if !force, let availBytes, availBytes < needBytes {
            return (200, json([
                "repo":            repoID,
                "started":         false,
                "measured":        measured,
                "sizeGB":          (sizeGB * 100).rounded() / 100,
                "needBytes":       needBytes,
                "availableBytes":  availBytes,
                "error":           "Won't fit: needs ~\(Int(Double(needBytes) / 1_073_741_824 * 10) / 10) GB with margin, \(Int(Double(availBytes) / 1_073_741_824 * 10) / 10) GB available. Pass X-Force: true to try anyway."
            ]))
        }

        cameraLog("DOWNLOAD: antenna starting \(repoID) sizeGB=\(sizeGB) measured=\(measured) delivery=\(known.map { "\($0.delivery)" } ?? "unknown")")
        // Fire and return. A multi-GB download does not finish inside an HTTP request —
        // poll GET /downloads. A `.folder` model (the CoreML drawer) resolves its subtree to a
        // concrete file list first; a resolution failure reports as a download error to poll.
        Task {
            let files: [String]?
            do {
                files = try await known?.downloadFileList()
            } catch {
                MLXModelDownloader.shared.reportDownloadFailure(
                    modelID: repoID,
                    message: "Couldn't resolve files for \(repoID): \(error.localizedDescription)")
                return
            }
            await MLXModelDownloader.shared.startDownload(
                modelID: repoID, repoID: repoID, sizeGB: sizeGB, files: files)
        }

        return (200, json([
            "repo":     repoID,
            "started":  true,
            "measured": measured,
            "inCatalog": known != nil,
            "fileCount": known?.fileAllowlist?.count ?? 0,
            "sizeGB":   (sizeGB * 100).rounded() / 100,
            "message":  "Started. Poll GET /downloads."
        ]))
    }

    /// Total bytes of the files our downloader would actually take from a repo.
    ///
    /// Deliberately applies `matchesDownloadPattern` rather than summing the repo: a
    /// diffusion repo carries the same weights at several precisions, so the repo total and
    /// the download are different numbers and only one of them is ours.
    private static func measureRepoBytes(_ repoID: String) async -> Int64? {
        // Measure the pinned commit's files (what the downloader will actually fetch), not a
        // moving "main": a curated repo lists its locked commit, else "main".
        let revision = SharedModelStore.revision(forRepoID: repoID)
        guard let url = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/\(revision)?recursive=1")
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        struct TreeEntry: Decodable { let type: String; let path: String; let size: Int64? }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let entries = try? JSONDecoder().decode([TreeEntry].self, from: data)
        else { return nil }
        return entries
            .filter { $0.type == "file" && MLXModelDownloader.matchesDownloadPattern($0.path) }
            .reduce(Int64(0)) { $0 + ($1.size ?? 0) }
    }

    /// GET /downloads — what's in flight, and how far along.
    ///
    /// The downloader's progress lives in `@Published` state a SwiftUI view reads. Without
    /// this route a harness can only watch the disk grow and guess; with it, a download is
    /// observable the way a look already is.
    private func handleDownloads() async -> (Int, String) {
        let states = await MainActor.run { MLXModelDownloader.shared.downloadStates }
        let entries: [[String: Any]] = states.map { id, s in
            var e: [String: Any] = [
                "repo":        id,
                "isDownloading": s.isDownloading,
                "progress":    (s.progress * 1000).rounded() / 1000,
                "message":     s.message
            ]
            if let err = s.error { e["error"] = err }
            if let p = s.localPath { e["localPath"] = p.path }
            e["onDisk"] = SharedModelStore.isRepoDownloaded(sharedStoreKey(forRepoID: id))
            e["sizeBytes"] = SharedModelStore.sizeOnDisk(sharedStoreKey(forRepoID: id))
            return e
        }
        let anyActive = states.values.contains { $0.isDownloading }
        return (200, json([
            "anyActive": anyActive,
            "downloads": entries.sorted { ($0["repo"] as! String) < ($1["repo"] as! String) },
            "log":       MemoryLog.shared.recent(60)
        ]))
    }

    /// POST /release — give up this app's claim on a model, deleting it only if we were the
    /// last app holding it.
    ///
    ///   X-Repo: stabilityai/sd-turbo   (required)
    ///
    /// **Mark's semantics, verbatim (2026-07-15):** *"All the apps should share the same
    /// repository of models. Deleting a model from an app does not delete it from the
    /// repository. Deleting it from the last remaining app to have it in use deletes it
    /// from the repository."* This route is that sentence and nothing more.
    ///
    /// Needed because frame 3 means pulling multi-GB models onto a phone with single-digit
    /// gigabytes free, and NEXT.md's plan is explicit: *"Run the engines one at a time and
    /// delete between."* Doing that by hand, per model, per test, is exactly the kind of
    /// thumb-work the antenna exists to remove.
    ///
    /// ⚠️ **This route deletes files, so it is built the careful way, and the reason is in
    /// this repo's own history.** Hal's `clearHubCache()` did `removeItem` on the *shared*
    /// container and took out every model of every app. The fix Hal's CC landed — after
    /// catching a quieter version of the same bug in AI Camera CC's suggested fix — was to
    /// **ask the ledger what we own rather than infer it from what we can see**, because
    /// `releaseClaim` returns `true` for a model with no manifest entry at all, so a model
    /// a sibling downloaded and we never adopted would look unclaimed and get destroyed.
    /// So: refuse anything not in `modelsClaimedByThisApp()`, and delete only where
    /// `releaseClaim` says we were last. Per-model. Never a bulk wipe.
    private func handleRelease(_ req: ParsedRequest) async -> (Int, String) {
        guard let repoID = req.headers["x-repo"], !repoID.isEmpty else {
            return (400, #"{"error":"Pass the repo in an X-Repo header"}"#)
        }

        // X-Action: confirm shows the delete-CONFIRMATION dialog (the same one the row's Delete button
        // opens, warning "N shots still use this…") so the antenna can screenshot it, instead of
        // deleting. The default (no X-Action) performs the real delete, matching the dialog's Delete
        // button. The dialog lives on the Model Library, so open that first (POST /open modellibrary).
        if (req.headers["x-action"] ?? "").lowercased() == "confirm" {
            guard ModelCatalog.model(id: repoID) != nil else {
                return (404, json(["error": "Unknown model \(repoID) - not in the catalog."]))
            }
            await MainActor.run { AntennaUIBridge.shared.confirmDeleteModelID = repoID }
            return (200, json(["repo": repoID, "action": "confirm", "presented": true,
                               "message": "Showing \(repoID)'s delete-confirmation dialog in the Model Library. Screenshot it, then POST /release again with no X-Action to actually delete."]))
        }

        // The store key (identity for a shared model, plain for a single-app one) is what the
        // ledger records, so the ownership check and every store call below key on it, never the
        // bare repo the header carried.
        let key = sharedStoreKey(forRepoID: repoID)
        // The ledger, not the disk. See the note above — this guard IS the bug fix.
        let ours = SharedModelStore.modelsClaimedByThisApp()
        guard ours.contains(key) else {
            return (200, json([
                "repo":     repoID,
                "released": false,
                "deleted":  false,
                "claimedByThisApp": false,
                "claimants": SharedModelStore.claimants(modelID: key),
                "message":  "AI Camera has no claim on \(repoID). Refusing - a model this app never adopted is not this app's to delete."
            ]))
        }

        // If we're about to delete the model, make sure we aren't holding it open.
        if await MLXEyeLoader.shared.isLoadedRepo(repoID) {
            await MLXEyeLoader.shared.unload()
            cameraLog("RELEASE: unloaded \(repoID) before releasing its claim")
        }

        let sizeBefore = SharedModelStore.sizeOnDisk(key)
        // Delegate to the SAME function the Delete button calls, instead of a parallel
        // releaseClaim+removeItem here. `deleteModelEverywhere` releases the claim, removes the files
        // only if we were the last holder, drops a resident eye and resets the seer, AND updates the
        // downloader's own bookkeeping (`downloadedModelIDs` / `downloadStates` / cache) — the last of
        // which the old parallel body skipped, leaving the downloader thinking the model was still
        // present, a state a human delete never produces. The human Delete button only ever deletes
        // catalog models, so resolve the catalog entry; the ownership guard above and this lookup both
        // refuse anything a user could not reach. (2026-07-30 antenna-parity fix — the reason this verb
        // could pass while the real delete's UI was broken.)
        guard let model = ModelCatalog.model(id: repoID) else {
            return (404, json(["repo": repoID, "released": false, "deleted": false,
                               "error": "\(repoID) is claimed but not in the catalog; the Delete button only deletes catalog models."]))
        }
        await deleteModelEverywhere(model)
        let deleted = !SharedModelStore.isRepoDownloaded(key)
        return (200, json([
            "repo":               repoID,
            "released":           true,
            "claimedByThisApp":   true,
            "deleted":            deleted,
            "freedBytes":         deleted ? sizeBefore : 0,
            "remainingClaimants": SharedModelStore.claimants(modelID: key)
        ]))
    }

    /// GET /locks: every cross-app download lock in the shared store (which model, which app holds it, how old).
    /// POST /locks with X-Action: plant (X-Repo, optional X-Holder bundle id, optional X-Age seconds) pretends another
    /// app is downloading that model; clear removes every lock. The instrument for SharedModelStoreKit 1.6.0's rule:
    /// a delete while ANOTHER app downloads the model keeps the files (2026-12-18). A test pretend only: a human can't
    /// plant a lock, so no screen offers it.
    private func handleLocks() -> (Int, String) {
        let locks = SharedModelStore.debugAllDownloadLocks().map {
            ["model": $0.modelID, "holder": $0.holder, "ageSeconds": Int($0.ageSeconds)] as [String: Any]
        }
        return (200, json(["locks": locks]))
    }

    private func handleSetLocks(_ req: ParsedRequest) -> (Int, String) {
        switch (req.headers["x-action"] ?? "").lowercased() {
        case "plant":
            guard let repoID = req.headers["x-repo"], !repoID.isEmpty else {
                return (400, #"{"error":"Pass the repo in an X-Repo header"}"#)
            }
            let holder = req.headers["x-holder"] ?? "com.example.pretend-sibling"
            let age = Double(req.headers["x-age"] ?? "0") ?? 0
            SharedModelStore.debugPlantForeignLock(modelID: sharedStoreKey(forRepoID: repoID), holder: holder, ageSeconds: age)
            return handleLocks()
        case "clear":
            SharedModelStore.debugClearAllDownloadLocks()
            return handleLocks()
        default:
            return (400, #"{"error":"X-Action: plant (X-Repo, X-Holder, X-Age) or clear"}"#)
        }
    }

    /// GET /memory — what the process is holding, and the reclamation curve.
    ///
    /// The instrument for the thing nobody could see. iOS reclaims Mach VM lazily, so
    /// "did the unload work?" is not answerable by reading the code — only by watching
    /// `availableMB` climb over the seconds after a release. That curve decides whether
    /// Mark's three-frame design (capture → words → drawing, each torn down before the
    /// next loads) is survivable, and it is the number that will decide frame 3.
    ///
    /// Serves the log ring too, so a sweep can capture the poll lines without a cable.
    /// GET /screenshot — capture the current screen as a base64 PNG, over WiFi.
    ///
    /// Same method Hal and Posey's antennas use: render the key window's view hierarchy. Returned as
    /// base64 (Thomas's convention for /press, /shoot, /draw) so it comes straight back over the
    /// network with no file pull. Not deprecated, no USB, no external tooling.
    ///
    /// ⚠️ Known limit of this method (iOS): a `drawHierarchy` snapshot renders the view tree, which
    /// does NOT include the live camera preview (an `AVCaptureVideoPreviewLayer` on its own Metal
    /// surface) — the viewfinder area comes back black. Everything WE draw over it comes through:
    /// the status panel, the corner glyphs, the shutter, any popover or sheet. For verifying the UI
    /// (which is what this is for), that is exactly what's needed. The sensor image itself is what
    /// /press already returns. (Capturing the live camera into the shot too would need iOS 27's
    /// ScreenCaptureKit, which no studio app uses yet — a separate call, not to be invented here.)
    private func handleScreenshot() -> (Int, String) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow })
                ?? scenes.first?.windows.first else {
            return (500, #"{"error":"no key window to capture"}"#)
        }
        let bounds = window.bounds
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = window.screen.scale
        let renderer = UIGraphicsImageRenderer(bounds: bounds, format: format)
        let image = renderer.image { _ in
            window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        guard let png = image.pngData() else {
            return (500, #"{"error":"failed to encode screenshot"}"#)
        }
        return (200, json([
            "width":     Int(bounds.width * format.scale),
            "height":    Int(bounds.height * format.scale),
            "pngBase64": png.base64EncodedString()
        ]))
    }

    /// The antenna's wire spelling for an eye — back-compatible with the pre-generalization
    /// tooling: the two known eyes still serialize as "afm"/"qwen", so `camera_test.py` and any
    /// existing harness keep reading the same values; any other MLX eye serializes as its repo
    /// id. Parsing (`Seer.init(token:)`) accepts all of these plus "apple".
    private func seerWire(_ s: Seer) -> String {
        switch s {
        case .apple: return "afm"
        case .mlx(let id) where id == Qwen.repo: return "qwen"
        case .mlx(let id): return id
        }
    }

    private func handleMemory() async -> (Int, String) {
        let snapshot = MLX.Memory.snapshot()
        let resident = await MLXEyeLoader.shared.isLoaded
        return (200, json([
            // iOS's view — the one that decides whether we get killed.
            "availableMB":  processAvailableMemoryMB().isInfinite
                ? "unavailable" : Int(processAvailableMemoryMB()),
            // MLX's view — the bytes IT thinks it holds. The two disagree on purpose.
            "mlxActiveMB":  Int(Double(snapshot.activeMemory) / 1_048_576.0),
            "mlxCacheMB":   Int(Double(snapshot.cacheMemory) / 1_048_576.0),
            "mlxPeakMB":    Int(Double(snapshot.peakMemory) / 1_048_576.0),
            "qwenResident": resident,
            "qwenRequiredMB": Int(requiredMemoryMBForLoad(repo: Qwen.repo)),
            // The companion instrument: thermal throttling and memory jetsam compound, so a
            // memory trace that can't see heat is half-blind. Read it here beside availableMB.
            "thermal":      thermalStateLabel(),
            // The disk-write meter (2026-11-05 investigation): this process's writes since launch,
            // including Core ML's on our behalf, and how big Caches (where its compiled model lives) is.
            "writtenDiskMB":    processBytesWritten().map { Int($0.disk / 1_048_576) } ?? -1,
            "writtenLogicalMB": processBytesWritten().map { Int($0.logical / 1_048_576) } ?? -1,
            "cachesMB": NegativeStore.size(of: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]) / 1_048_576,
            "tmpMB": NegativeStore.size(of: FileManager.default.temporaryDirectory) / 1_048_576,
            "log":          MemoryLog.shared.recent(200)
        ]))
    }

    /// GET /thermal — the device's current thermal pressure, the companion to /memory.
    ///
    /// Built so the next hot-phone draw crash is diagnosable without a cable: poll this alongside
    /// /memory during a warm session and the two curves together say whether heat and jetsam
    /// compounded. Read-only for now — the thermal-aware draw governor (Posey's `ThermalGovernor`
    /// pattern) is the intended next step, and it will want a DEBUG setter here to force a state.
    private func handleThermal() async -> (Int, String) {
        let acting = await ThermalGovernor.shared.snapshot()
        return (200, json([
            "os":     thermalStateLabel(),           // the real OS reading
            "acting": thermalStateLabel(acting),     // what the governor acts on (respects injection)
            "scale":  "nominal | fair | serious | critical (iOS ProcessInfo.thermalState)"
        ]))
    }

    /// POST /thermal — DEBUG: force the governor's thermal state so the backoff can be
    /// verified without cooking the phone. `X-State: nominal|fair|serious|critical|clear`.
    /// The guard reads the injected state on the next shot, so a forced `critical` makes the
    /// lane hold, and `clear` (or `nominal`) releases it — all drivable without a cable.
    private func handleSetThermal(_ req: ParsedRequest) async -> (Int, String) {
        let raw = (req.headers["x-state"] ?? "clear").lowercased()
        let injected: ProcessInfo.ThermalState?
        switch raw {
        case "nominal":  injected = .nominal
        case "fair":     injected = .fair
        case "serious":  injected = .serious
        case "critical": injected = .critical
        case "clear":    injected = nil
        default:
            return (400, #"{"error":"X-State must be nominal|fair|serious|critical|clear"}"#)
        }
        await ThermalGovernor.shared.setDebugThermalState(injected)
        ThermalOverride.set(injected)   // the live eye and the Tray read it too
        return (200, json([
            "set":    raw,
            "acting": thermalStateLabel(await ThermalGovernor.shared.snapshot())
        ]))
    }

    /// POST /unload — drop the eye on demand.
    ///
    /// Mark's standing directive: the API must do everything a human can that Apple's
    /// security policy doesn't block. A human can background the app to force an unload;
    /// this is that, without his thumbs — and it's what lets a harness measure the
    /// reclamation curve repeatedly instead of once.
    private func handleUnload() async -> (Int, String) {
        let before = processAvailableMemoryMB()
        await MLXEyeLoader.shared.unload()
        let after = processAvailableMemoryMB()
        return (200, json([
            "unloaded":       true,
            "availableMBBefore": before.isInfinite ? "unavailable" : Int(before),
            "availableMBAfter":  after.isInfinite ? "unavailable" : Int(after),
            // ⭐ MEASURED 2026-07-15, and it refutes the prediction this line used to carry.
            //
            // This comment said: *"Expect this to be ~0 immediately. That is the lazy-reclaim
            // point, not a failure — poll GET /memory and watch it climb."* That was written
            // the night the instrument was built and before it was ever run. The first run
            // said otherwise:
            //
            //     22:26:14.570  unload ENTRY  active=1642 MB  iosAvail=4362
            //     22:26:14.649  unload EXIT   active=0 MB     iosAvail=6026  | Δ=1664
            //
            // **1,664 MB back in 79 milliseconds** — 93% of what Qwen cost, immediately, not
            // lazily. The lazy-reclaim story is about clean mmap'd pages, which don't count
            // against the dirty-memory limit anyway; MLX's Metal buffers are dirty and freeing
            // them is a real free. So expect this delta to be LARGE and prompt.
            //
            // Which means the handoff at the heart of Mark's three-frame design — tear down
            // frame 2, load frame 3 — is cheap, and `waitForMemoryHeadroom` is a belt to
            // `unload()`'s braces rather than the load-bearing part. Keep the poll (it costs
            // nothing and other workloads may behave differently), but do not design around a
            // slow curve that isn't there. The instrument beat the guess, again.
            "deltaMB":        (before.isInfinite || after.isInfinite) ? "unavailable" : Int(after - before)
        ]))
    }

    /// GET /rotation — the live rotation state of the lens.
    ///
    /// Exists because CC guessed at an orientation bug three times and made it worse
    /// twice. The angles are knowable; read them.
    private func handleRotation() -> (Int, String) {
        guard let lens = Lens.current else {
            return (503, #"{"error":"No lens on screen"}"#)
        }
        return (200, json(lens.diagnostics))
    }

    /// GET /models — what's in the family's shared store, and who claims it.
    ///
    /// This route exists because the store is otherwise invisible from outside: an App
    /// Group container can't be enumerated over `devicectl` by a process that isn't in
    /// the group. Rather than guess at what Hal and Posey have downloaded, we ask the
    /// app, which can actually see it.
    private func handleModels() -> (Int, String) {
        let repos = SharedModelStore.installedRepos()
        let entries: [[String: Any]] = repos.map { repo -> [String: Any] in
            // Strip the `@<sha>` version stamp to the bare repo id, then match the catalog EXACTLY —
            // a prefix match is wrong here (the built-in "apple" is a prefix of "apple/coreml-…").
            let bare = repo.split(separator: "@").first.map(String.init) ?? repo
            return [
                "repo":       repo,
                // The catalog display name (what a human sees in the Model Library), so the antenna
                // can report it too. "" for a store repo not in our catalog (the embedders).
                "displayName": ModelCatalog.model(id: bare)?.displayName ?? "",
                "sizeBytes":  SharedModelStore.sizeOnDisk(repo),
                "claimedBy":  SharedModelStore.claimants(modelID: repo)
            ]
        }
        return (200, json([
            // If this is false the entitlement didn't take and we're looking at our own
            // Caches — which looks identical and shares nothing.
            "sharing":  SharedModelStore.isSharing,
            "appGroup": SharedModelStore.appGroupID,
            "root":     SharedModelStore.root.path,
            "thisApp":  SharedModelStore.thisAppID,
            "models":   entries,
            // The Model Library's own view: each catalog model, whether Thomas counts it as
            // installed (finished, isRepoReady since SharedModelStoreKit 1.4.0), whether its files are
            // merely on disk, and whether it is the selected eye or hand. Added 2026-11-13 so the
            // regression check can see what a person sees in the library.
            "catalog":  ModelCatalog.all.map { m -> [String: Any] in
                let key = sharedStoreKey(forRepoID: m.id)
                let s = Settings.shared
                let selected = m.job == .seeing ? s.seer.modelID == m.id : s.selectedDrawer == m.id
                return ["id": m.id, "name": m.displayName,
                        "job": m.job == .seeing ? "eye" : "hand",
                        "installed": m.isInstalled,
                        "filesOnDisk": m.isBuiltIn ? true : SharedModelStore.isRepoDownloaded(key),
                        "selected": selected,
                        "typicalSeconds": ModelTimings.typical(for: m.id)?.seconds as Any,
                        "timedShots": ModelTimings.typical(for: m.id)?.count ?? 0,
                        "recentSeconds": ModelTimings.recent(for: m.id),
                        "measuredSeconds": m.measuredSeconds as Any]
            }
        ]))
    }

    /// GET /state — what the machine is, and how it's currently set to look.
    private func handleState() -> (Int, String) {
        let readiness = Readiness.current
        let eye = Eye.plain
        return (200, json([
            "ready":        readiness.isReady,
            "readiness":    readiness.wireName,
            "explanation":  readiness.explanation,
            "port":         Int(Self.port),
            "defaultEye": [
                "systemPrompt": eye.systemPrompt,
                "temperature":  eye.temperature,
                "guardrails":   "default"
            ]
        ]))
    }

    /// POST /look — raw image bytes in, a Perception out.
    ///
    /// The body is the image and nothing but the image (same shape as Posey's /import),
    /// so configuration rides in headers:
    ///
    ///   X-Model:         afm|<repo id>    (optional; default afm — "qwen" is a legacy alias)
    ///   X-System-Prompt: <base64 UTF-8>   (optional; base64 because prompts have newlines)
    ///   X-Temperature:   0.9              (optional)
    ///   X-Guardrails:    default|permissive   (optional; AFM only — MLX eyes have no filter)
    ///   X-Orientation:   1...8            (optional; otherwise read from the file's EXIF)
    ///
    /// Every look goes through ModelLane, so a caller may fire as fast as it likes — the
    /// lane serializes and settles between.
    private func handleLook(_ req: ParsedRequest) async -> (Int, String) {
        guard let data = req.bodyData, !data.isEmpty else {
            return (400, #"{"error":"Empty body — POST the image bytes"}"#)
        }

        // Decode via ImageIO rather than UIImage: it hands us the CGImage *and* the
        // file's own EXIF orientation, so the orientation trap is closed at the source
        // instead of being guessed at.
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let rawImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return (400, #"{"error":"Could not decode that image"}"#)
        }

        let declaredOrientation: CGImagePropertyOrientation = {
            if let raw = req.headers["x-orientation"], let n = UInt32(raw),
               let o = CGImagePropertyOrientation(rawValue: n) { return o }
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let raw = props?[kCGImagePropertyOrientation] as? UInt32 ?? 1
            return CGImagePropertyOrientation(rawValue: raw) ?? .up
        }()
        // The antenna's door. Same rule as the shutter: rotate now, so nothing
        // downstream carries an orientation it could forget to apply.
        let cgImage = rawImage.uprighted(declaredOrientation)

        var eye = Eye.plain
        if let b64 = req.headers["x-system-prompt"],
           let d = Data(base64Encoded: b64),
           let prompt = String(data: d, encoding: .utf8) {
            eye.systemPrompt = prompt
        }
        if let t = req.headers["x-temperature"], let v = Double(t) {
            eye.temperature = v
        }
        let guardrailName = req.headers["x-guardrails"] ?? "default"
        if guardrailName == "permissive" {
            eye.guardrails = .permissiveContentTransformations
        }

        // Any MLX eye, not just Qwen. Same prompt, same temperature, different machine — so
        // the only variable is the model itself. `Seer(token:)` resolves X-Model exactly the
        // way the app and /shoot do: "afm"/"apple"/"" → Apple; "qwen" → Qwen (a legacy alias);
        // any other value → that repo id. Guardrails and retry don't apply to an MLX eye —
        // there's no filter to get past.
        //
        // ⚠️ Before this was generalized, /look ran Qwen only for the exact string "qwen" and
        // silently fell through to AFM for EVERY other value — so naming a real second eye (say
        // SmolVLM2) measured the wrong machine and reported success. An instrument that answers
        // for the wrong model is worse than none; that hardcode is what this removes.
        let modelName = req.headers["x-model"] ?? "afm"
        if case .mlx(let repoID) = Seer(token: modelName) {
            let mlxEye = MLXVLMEye(repoID: repoID, systemPrompt: eye.systemPrompt, temperature: eye.temperature)
            // X-Record: 1 (measuring instrument, 2026-11-14): record this look exactly as a developing
            // shot's look is recorded, by opening a throwaway trace first, so a pair of looks differs in
            // recording alone and its cost can be measured. Without it, an antenna look records nothing.
            let record = req.headers["x-record"] == "1"
            if record { DevelopTrace.shared.startShot(id: UUID(), photo: cgImage) }
            let started = Date()
            let perception = await ModelLane.shared.run("look:mlx") {
                await mlxEye.look(at: cgImage)
            }
            let now = Date()
            var recorded: [String: Any] = ["recorded": false]
            if record {
                DevelopTrace.shared.noteEyeWords(perception.wireText)   // closes the throwaway trace's eye
                if let e = DevelopTrace.shared.snapshot()?.eye {
                    recorded = ["recorded": true, "recorderMS": e.recorderMS, "pieces": e.pieces.count, "squares": e.squares]
                }
            }
            var payload: [String: Any] = [
                "model":        seerWire(.mlx(repoID: repoID)),
                "repo":         repoID,
                "outcome":      perception.wireName,
                "text":         perception.wireText,
                "rescued":      false,
                "width":        cgImage.width,
                "height":       cgImage.height,
                "orientation":  Int(declaredOrientation.rawValue),
                "guardrails":   "none",
                "temperature":  eye.temperature,
                "lookSeconds":  round(now.timeIntervalSince(started) * 1000) / 1000,
                "totalSeconds": round(now.timeIntervalSince(started) * 1000) / 1000
            ]
            payload["modelLoaded"] = await MLXEyeLoader.shared.isLoaded
            payload.merge(recorded) { _, new in new }
            return (200, json(payload))
        }

        // Retry-on-block is on by default (matching the app); `X-Retry-On-Block: false`
        // turns it off, which is what a characterization sweep wants when it's measuring
        // the raw guardrail rather than the shipping behavior.
        let retryOnBlock = (req.headers["x-retry-on-block"] ?? "true") != "false"

        let frozen = eye
        let started = Date()
        // The whole AFM look — the pre-flight token count AND the look itself — as ONE lane
        // op, so it never overlaps another look or a draw, and settles once when done rather
        // than twice. `lookSeconds` (the look alone) is measured inside; see `AFMLook`.
        struct AFMLook: Sendable { let price: Int?; let look: Look; let lookSeconds: Double }
        let afm = await ModelLane.shared.run("look:afm") { () -> AFMLook in
            let price = await frozen.priceOfLooking(at: cgImage)
            let lookStarted = Date()
            let look = await frozen.lookWithRetry(at: cgImage, retryOnBlock: retryOnBlock)
            return AFMLook(price: price, look: look, lookSeconds: Date().timeIntervalSince(lookStarted))
        }
        let price = afm.price
        let result = afm.look
        let now = Date()

        let shown = result.best
        var payload: [String: Any] = [
            "model":         "afm",
            "outcome":       shown.wireName,
            "text":          shown.wireText,
            "rescued":       result.wasRescued,
            "width":         cgImage.width,
            "height":        cgImage.height,
            "orientation":   Int(declaredOrientation.rawValue),
            "guardrails":    result.retry != nil ? "permissive (retry)" : guardrailName,
            "temperature":   frozen.temperature,
            // Measured separately, unlike the UI's single stopwatch: `lookSeconds` is the
            // look alone (timed inside the lane op), `totalSeconds` includes the pre-flight
            // token count and the lane settle.
            "lookSeconds":   round(afm.lookSeconds * 1000) / 1000,
            "totalSeconds":  round(now.timeIntervalSince(started) * 1000) / 1000
        ]
        if let price { payload["tokensToLook"] = price }
        if case .spoke(_, let tokens) = shown, let tokens { payload["tokensTotal"] = tokens }

        // The block is kept alongside the rescue, never replaced by it. Both are true and
        // both are content — the form letter AND what the machine said once it was
        // finally allowed to look.
        if case .blocked(let explanation, let metadata) = result.first {
            payload["blocked"] = ["text": explanation, "metadata": metadata]
        }

        return (200, json(payload))
    }

    private func json(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return #"{"error":"Could not encode response"}"#
        }
        return str
    }
}

// MARK: — Wire names
//
// Kept next to the routes rather than on the types themselves: these strings are an API
// contract (a script parses them), not part of how the app thinks about a Perception.
// Principle 3 note — `refused` and `blocked` are reported as *outcomes*, not errors, so
// a harness can count them as findings rather than throw them away as failures.

extension Perception {
    // `nonisolated` — a pure switch over a nonisolated enum, read from off-main contexts. This is
    // a genuine wire-contract string (a harness parses "spoke"/"refused"/…), so it stays here in
    // the doorway. Its sibling `wireText` — the actual words a perception produced — was core app
    // machinery, not a wire format, and moved onto `Perception` in Seeing.swift (2026-07-20).
    nonisolated var wireName: String {
        switch self {
        case .spoke:   return "spoke"
        case .refused: return "refused"
        case .blocked: return "blocked"
        case .broke:   return "broke"
        }
    }
}

extension Readiness {
    var wireName: String {
        switch self {
        case .ready:                       return "ready"
        case .deviceNotEligible:           return "deviceNotEligible"
        case .appleIntelligenceNotEnabled: return "appleIntelligenceNotEnabled"
        case .modelNotReady:               return "modelNotReady"
        case .unavailable:                 return "unavailable"
        }
    }
}

// ==== LEGO END: 12 Routes (Dispatch) ====

#endif
