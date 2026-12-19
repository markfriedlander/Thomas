//
//  Qwen.swift
//  AI Camera
//
//  The second eye — Qwen3.5-2B, running locally through MLX.
//
//  Where `Eye` (Seeing.swift) is Apple's on-device model, this is the downloadable
//  upgrade: bigger, richer, and **unguarded**. That last word is the point. AFM ships
//  with a filter that stops images at the door before the model ever sees them. This
//  model has no bouncer. It looks at what you point it at and says what it sees.
//
//  Mark's framing (2026-07-14): AFM is the *bridge* — the free floor that lets the app
//  ship at all. This is where it's supposed to go: *"hopefully people will get a more
//  free model to use regularly. Hopefully many of them."*
//
//  ⚠️ Nobody in the family has run a VLM before. Hal links MLXLLM (text only); Posey
//  doesn't do vision at all. This is the first, and the pieces below were verified
//  against mlx-swift-lm 3.31.4 by reading the source, not the docs:
//    - `qwen3_5` IS in MLXVLM's registry: `create(Qwen35Configuration.self, Qwen35.init)`
//      — that closed the open gate in Hal's own vision note.
//    - `ModelConfiguration(directory:)` loads from a local folder, so we never download.
//    - `Memory.cacheLimit = 20MB` is Hal's hard-won iOS setting. Without it MLX's buffer
//      cache balloons and iOS kills the app.
//

import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import MLX
import MLXLMCommon
import MLXVLM
import MLXHuggingFace
import Tokenizers
import SharedModelStoreKit

// ==== LEGO START: 15 The MLX Eye (Load Any VLM) ====

/// A downloadable vision-language model, loaded from the family's shared store and run
/// through MLX. This is the **generic** eye: `repoID` names which model, so one type serves
/// Qwen and any other VLM in the mlx-swift registry that the catalog offers. (Generalized
/// 2026-07-21 from a Qwen-only struct — the engine underneath, `VLMModelFactory`, was always
/// model-agnostic; only this wrapper and the `Seer` enum were hardcoded.)
///
/// Where `Eye` (Seeing.swift) is Apple's built-in, guarded model, an MLX eye is the
/// downloadable upgrade: bigger, richer, and **unguarded**. That last word is the point.
/// AFM ships with a filter that stops images at the door before the model ever sees them.
/// These models have no bouncer. They look at what you point them at and say what they see.
///
/// Note what's missing compared to `Eye`: there is no `guardrails` property and no
/// `lookWithRetry`. **An MLX eye cannot return `.blocked`** — there's no filter to block it.
/// It can still `.refuse` in the ordinary sense of saying so in its own words, but that
/// arrives as *text*, not as an error, because nothing external is policing it. The
/// `Perception` type absorbs that difference without changing shape.
///
/// Same instructions for every eye, deliberately: a fair comparison needs the *only*
/// difference to be the model. If we hand-tune a prompt per model we're measuring our
/// prompt-writing, not the machines — that's the experiment Mark wants: *"run the same
/// harness against multiple models, and see how each one finds truth and what they see."*
/// The one thing that IS per-model is the sampler recipe (`CameraModel.sampler`), because that's a
/// property of the model's decoder, not an instruction to it.
/// Where a downloaded eye's attention to the picture went over one live look: each square's share, averaged over
/// the words it wrote, on its own grid (rows then columns). Real attention, read from the model (EyeRecorder).
nonisolated struct LiveGaze: Sendable {
    let rows: Int
    let cols: Int
    let values: [Float]
    let recorderMS: Double
}

nonisolated struct MLXVLMEye: Sendable {
    /// The shared-store repo id — which model this eye is.
    let repoID: String
    var systemPrompt: String
    var temperature: Double

    /// What a look stopped by the app going to the background reports. The Dark Room never prints it: by
    /// then the shot is being left queued, to develop whole when Thomas is back.
    static let interruptedReason = "interrupted: Thomas went to the background"

    /// The image is already upright — see `uprighted`.
    func look(at image: CGImage) async -> Perception {
        do {
            let container = try await MLXEyeLoader.shared.container(for: repoID)

            let ci = CIImage(cgImage: image)

            // The Developer Tray's recorder: only Thomas's instrumented copies (Qwen 3.5, SmolVLM) can be watched,
            // and only a developing shot's look is recorded (EyeRecorder.beginLook decides).
            let (watchable, tokenizer) = await container.perform { ctx in
                (ctx.model is TQwen35 || ctx.model is TIdefics3, ctx.tokenizer)
            }
            let displayName = ModelCatalog.model(id: repoID)?.displayName ?? repoID
            var recording = false
            let lookStarted = Date()
            defer { if recording { EyeRecorder.shared.endLook(lookSeconds: Date().timeIntervalSince(lookStarted)) } }

            let text = try await Self.respondInFront(
                "Describe what you see.", image: .ciImage(ci),
                session: {
                    // A look redone after an interruption starts its recording over (the tray shows only the
                    // look that made the words).
                    if recording {
                        EyeRecorder.shared.endLook(lookSeconds: Date().timeIntervalSince(lookStarted))
                        DevelopTrace.shared.discardEyeRecording()
                        recording = false
                    }
                    if watchable { recording = EyeRecorder.shared.beginLook(model: displayName, tokenizer: tokenizer) }
                    return ChatSession(
                        container,
                        // Layer 1 (locked brevity) + Layer 2 (the user's prompt). Same as the Apple
                        // eye — every eye gets the same brevity floor. See `PromptLayers`.
                        instructions: PromptLayers.compose(
                            layerOne: PromptLayers.layerOne(forRepo: repoID),
                            userPrompt: systemPrompt),
                        generateParameters: SamplerRecipe.forRepo(repoID).parameters(temperature: temperature))
                })
            guard let text else { return .broke(reason: Self.interruptedReason) }
            return .spoke(text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                          tokens: nil)
        } catch {
            return .broke(reason: "\(error)")
        }
    }

    /// One live look (the live eye, when a downloaded eye is the selected one: Mark, 2026-12-17/18, "worth trying";
    /// Thomas is for learning the gap, so a slower eye is a fair trade). The same model, sampler and the person's own
    /// Layer 2 as a shot; Layer 1 is live's own. The text so far goes to `onText` as it streams, so finished sentences
    /// are spoken while the rest is still being written; `onText` returning false stops the look (live turned off).
    /// Runs in the model lane, so it never overlaps a shot's or a preparation's model. Returns the whole text, or nil
    /// when the look stopped (live off, or Thomas left the front); a load or generation error is thrown.
    /// With `recordGaze` (Signals on), where the eye's attention to the picture went over the look is added up too
    /// (`EyeRecorder`'s live mode), for the heat map; nil for an eye whose attention can't be read.
    func liveLook(at image: CGImage, layerOne: String, recordGaze: Bool,
                  onText: @escaping @MainActor @Sendable (String) -> Bool) async throws -> (text: String?, gaze: LiveGaze?) {
        let repoID = repoID, systemPrompt = systemPrompt, temperature = temperature
        let result: Result<(String?, LiveGaze?), Error> = await ModelLane.shared.run("live look") {
            var recording = false
            do {
                let container = try await MLXEyeLoader.shared.container(for: repoID)
                if recordGaze {
                    let (watchable, tokenizer) = await container.perform { ctx in
                        (ctx.model is TQwen35 || ctx.model is TIdefics3, ctx.tokenizer)
                    }
                    if watchable { EyeRecorder.shared.beginLiveLook(tokenizer: tokenizer); recording = true }
                }
                func gaze() -> LiveGaze? {
                    guard recording, let g = EyeRecorder.shared.endLiveLook() else { return nil }
                    return LiveGaze(rows: g.rows, cols: g.cols, values: g.gaze, recorderMS: g.recorderMS)
                }
                let session = ChatSession(
                    container,
                    instructions: PromptLayers.compose(layerOne: layerOne, userPrompt: systemPrompt),
                    generateParameters: SamplerRecipe.forRepo(repoID).parameters(temperature: temperature))
                var out = ""
                for try await chunk in session.streamResponse(to: "Describe what you see.",
                                                              images: [.ciImage(CIImage(cgImage: image))]) {
                    out += chunk
                    let keepGoing = await onText(out)
                    if !keepGoing || !ForegroundGate.mayRunGPU { _ = gaze(); return .success((nil, nil)) }
                }
                return .success((out, gaze()))
            } catch {
                if recording { _ = EyeRecorder.shared.endLiveLook() }
                return .failure(error)
            }
        }
        let (text, gaze) = try result.get()
        return (text, gaze)
    }

    /// Ask, and collect the reply as it streams, stopping at the next word piece once the app may no longer
    /// run GPU work (ForegroundGate: on a phone, as soon as the screen starts to lock). If Thomas comes
    /// straight back (a glance at Control Center), ask again from the start with a fresh session, as many
    /// times as that happens; nil when the app went to the background instead. Same words as `respond`, which is
    /// this same stream collected (mlx-swift-lm ChatSession).
    private static func respondInFront(_ prompt: String, image: UserInput.Image? = nil,
                                       session makeSession: () throws -> ChatSession) async throws -> String? {
        var attempt = 1
        while true {
            let session = try makeSession()
            var out = ""
            var stopped = false
            for try await chunk in session.streamResponse(to: prompt, images: image.map { [$0] } ?? []) {
                out += chunk
                if !ForegroundGate.mayRunGPU { stopped = true; break }
            }
            if !stopped { return out }
            cameraLog("EYE: stopped mid-reply (\(ForegroundGate.current)), \(out.count) characters in")
            guard await ForegroundGate.mayContinue() else { return nil }
            attempt += 1
            cameraLog("EYE: back in front; asking again (attempt \(attempt))")
        }
    }

    /// The eye restating its own words in fewer of them. See `Eye.condense` for the why and
    /// the whole design; this is the same step for the unguarded eye.
    ///
    /// Cheap: the container is already resident (the look just used it, and `Shot` condenses
    /// before the teardown), so this is a text-only generation — no image, no reload. Its own
    /// compression instruction, not the user's Layer 2. Returns nil on failure; the caller
    /// falls back to the full words under the tokenizer's hard cap.
    func condense(_ text: String, toAtMostWords maxWords: Int) async -> String? {
        do {
            let container = try await MLXEyeLoader.shared.container(for: repoID)
            let reply = try await Self.respondInFront("Rewrite this in no more than \(maxWords) words:\n\n\(text)",
                                                      session: {
                ChatSession(
                    container,
                    instructions: """
                        You shorten a description while keeping its concrete visual content — the \
                        things named, and their colors, textures, and arrangement. Remove nothing \
                        that could be drawn; drop only what couldn't. Output the shortened \
                        description and nothing else — no preamble.
                        """,
                    generateParameters: SamplerRecipe.forRepo(repoID).parameters(temperature: 0.3)
                )
            })
            guard let out = reply else { return nil }
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            return nil
        }
    }
}

/// Qwen3.5-2B — the reference MLX eye, and the first VLM anyone in the family ran. Kept as a
/// named namespace because its repo id is referenced from several places (the catalog, the memory
/// pre-flight, the antenna). Its published vision recipe lives on its catalog record (`sampler`).
///
/// ⚠️ Nobody in the family had run a VLM before this. Hal links MLXLLM (text only); Posey
/// doesn't do vision at all. The pieces below were verified against mlx-swift-lm 3.31.4 by
/// reading the source, not the docs:
///   - `qwen3_5` IS in MLXVLM's registry: `create(Qwen35Configuration.self, Qwen35.init)`
///     — that closed the open gate in Hal's own vision note.
///   - `ModelConfiguration(directory:)` loads from a local folder, so we never download.
///   - `Memory.cacheLimit = 20MB` is Hal's hard-won iOS setting. Without it MLX's buffer
///     cache balloons and iOS kills the app.
nonisolated enum Qwen {
    /// The repo id, as it sits in the shared container. Hal and Posey already downloaded
    /// this; we adopt it. Zero bytes, zero wait.
    static let repo = "mlx-community/Qwen3.5-2B-MLX-4bit"
}

/// An MLX eye's whole sampler: its own recipe (`CameraModel.sampler`, on the model's record with its
/// Layer 1) plus the temperature the user set. A model with no record gets the conservative floor.
nonisolated extension SamplerRecipe {
    static func forRepo(_ repoID: String) -> SamplerRecipe {
        ModelCatalog.model(id: repoID)?.sampler ?? .conservative
    }

    func parameters(temperature: Double) -> GenerateParameters {
        GenerateParameters(temperature: Float(temperature), topP: topP, topK: topK, minP: minP,
                           presencePenalty: presencePenalty)
    }
}

/// Holds the one loaded MLX eye.
///
/// Loading is **expensive** (gigabytes off disk and into memory), so we hold exactly one
/// model resident and unload it to switch — the model-ownership rule (the dark room queue
/// owns loading; see `Settings.seer`). Doing a load per shutter press would be absurd. An
/// actor because a load must happen exactly once even if two looks race to be first: the
/// second waits for the first rather than starting a second multi-GB load beside it, which
/// on a phone is how you get killed.
actor MLXEyeLoader {
    static let shared = MLXEyeLoader()

    private var loadedID: String?
    private var loaded: ModelContainer?
    private var loading: (id: String, task: Task<ModelContainer, Error>)?

    /// Whether a given model's weights are on disk right now (they are, if Hal or Posey
    /// fetched them, or the library downloaded them here).
    nonisolated static func isAvailable(_ repoID: String) -> Bool {
        SharedModelStore.isRepoReady(sharedStoreKey(forRepoID: repoID))
    }

    /// True once *some* eye is resident in memory.
    var isLoaded: Bool { loaded != nil }
    /// True when the resident eye is exactly this model.
    func isLoadedRepo(_ repoID: String) -> Bool { loaded != nil && loadedID == repoID }
    /// The repo id of the resident eye, if any.
    var residentRepoID: String? { loaded != nil ? loadedID : nil }

    func container(for repoID: String) async throws -> ModelContainer {
        // Already resident: hand it back.
        if let loaded, loadedID == repoID { return loaded }
        // The same model is mid-load: wait for that load rather than start a second one.
        if let loading, loading.id == repoID { return try await loading.task.value }
        // A *different* eye is resident or mid-load. One eye at a time: let any in-flight load
        // settle, then unload whatever's resident before loading the new one. (Heavy ops are
        // serialized by `ModelLane` upstream, so a concurrent different-id load isn't a path
        // the app actually takes; this is belt-and-braces so switching can never leave two
        // multi-GB models resident at once.)
        if let loading { _ = try? await loading.task.value }
        if loaded != nil { unload() }

        let task = Task<ModelContainer, Error> {
            // Hal's line, and not optional on a phone: cap MLX's buffer cache or it grows
            // until iOS jetsams the app. 20 MB is the documented iOS figure.
            MLX.Memory.cacheLimit = 20 * 1024 * 1024

            // The shared-store key (the version-stamped identity for this shared VLM) names the
            // on-disk folder, so we load the exact pinned commit and claim it by that identity.
            let key = sharedStoreKey(forRepoID: repoID)
            let directory = SharedModelStore.mlxModelDir(key)
            guard SharedModelStore.isRepoReady(key) else {
                throw MLXEyeError.notInstalled(repoID)
            }

            // PRE-FLIGHT REFUSAL. Everything below this line mmaps gigabytes of weights and
            // faults the pages in. If there isn't room, iOS kills the process — no error,
            // no message, the camera just vanishes from the user's hand. So we ask first.
            //
            // The requirement is computed from the weights' ACTUAL size on disk, not a
            // catalog figure (see ProcessMemoryGuard). If iOS hasn't finished reclaiming
            // from a previous unload, wait for it — that's the lazy-VM problem, and the
            // poll is the only honest way to know when it's done rather than sleeping a
            // fixed interval and hoping.
            let requiredMB = requiredMemoryMBForLoad(repo: repoID)
            var availableMB = processAvailableMemoryMB()
            cameraLog("MEMORY: pre-flight for \(repoID) requiredMB=\(formatMB(requiredMB)) availableMB=\(formatMB(availableMB))")

            if availableMB < requiredMB {
                cameraLog("MEMORY: short on headroom — waiting for iOS to reclaim")
                let result = await waitForMemoryHeadroom(requiredMB: requiredMB)
                availableMB = result.finalAvailableMB
                cameraLog("MEMORY: headroom wait \(result.success ? "succeeded" : "TIMED OUT") after \(result.pollsTaken) polls / \(String(format: "%.2f", result.elapsedSeconds))s — availableMB=\(formatMB(availableMB))")
            }

            // A timeout is not itself fatal; the number is. Refuse on the number.
            guard availableMB >= requiredMB else {
                let name = ModelCatalog.model(id: repoID)?.displayName ?? repoID
                let message = memoryRefusalMessage(modelName: name,
                                                   availableMB: availableMB,
                                                   requiredMB: requiredMB)
                cameraLog("MEMORY: REFUSED load — \(message)")
                throw MLXEyeError.notEnoughMemory(message: message)
            }

            // ⭐ CLAIM-ON-ADOPT (the shared-store contract's one rule — NEXT.md). Record our
            // claim BEFORE we rely on any release, INCLUDING for a model we didn't download
            // ourselves. `releaseClaim` returns true for a model with no manifest entry, so an
            // unclaimed-but-present ("adopted") model looks safe to delete to Hal's or Posey's
            // refcount — claiming here is what stops a sibling app deleting weights out from
            // under a shot in progress. Uniform across every eye, which is exactly what the
            // shared-store package needs. See SharedModelStore.
            SharedModelStore.claim(modelID: key, repo: repoID,
                                   sizeBytes: SharedModelStore.sizeOnDisk(key))
            SharedModelStore.excludeFromBackup(key)

            // The directory overload, NOT Hal's `configuration:` + `#hubDownloader()`
            // form. Hal passes a downloader it never uses (its own comment says so) and
            // needs it only to thread `extraEOSTokens` through — a text-model concern we
            // don't have. Taking the directory form means we never name a downloader here.
            // By this point the weights are already on disk either way (the library fetches
            // them through `MLXModelDownloader`); loading is not downloading.
            // Thomas's own copies of the Qwen 3.5 and SmolVLM recipes (Vendor/QwenVLM,
            // Vendor/SmolVLM), so the Developer Tray can show where the eye looked. Same code as
            // the library's; they only also record. Registered before every load: overwriting
            // the entries is idempotent.
            await registerInstrumentedQwen()
            await registerInstrumentedSmolVLM()
            return try await VLMModelFactory.shared.loadContainer(
                from: directory,
                using: #huggingFaceTokenizerLoader()
            )
        }
        loading = (id: repoID, task: task)
        defer { loading = nil }

        let container = try await task.value
        loaded = container
        loadedID = repoID
        return container
    }

    /// Drop the resident eye from memory — properly.
    ///
    /// This used to be `loaded = nil` and a comment saying it wasn't wired to anything.
    /// Both halves of that were bugs. Rebuilt 2026-07-15 from Hal's `unloadModel()`, which
    /// is what Mark asked for on day one.
    ///
    /// ⚠️ **The GPU drain is not optional and it is not a nicety.** Releasing the container
    /// while Metal command buffers from the last look are still in flight means their
    /// completion handlers fire against memory ARC has already freed; the buffers come back
    /// with `.error` set, MLX's `check_error` throws an uncaught C++ exception, and the app
    /// takes a SIGABRT. Hal has a crash log for exactly this. `loaded = nil` on its own was
    /// a latent crash waiting for someone to call it — which is the only reason it never
    /// crashed: nothing ever did.
    ///
    /// Order matters: drain, then release, then clear MLX's cache. The before/after
    /// snapshot goes to the log because iOS reclaims lazily — `iosAvail` at exit is usually
    /// about what it was at entry, and that is *expected*, not a failure. Whoever loads
    /// next is the one who has to wait for the OS to catch up (`waitForMemoryHeadroom`).
    func unload() {
        guard loaded != nil else {
            cameraLog("MEMORY: unload called with nothing resident — no-op")
            return
        }

        let mb = { (b: Int) -> String in String(format: "%.1f MB", Double(b) / (1024.0 * 1024.0)) }
        let before = MLX.Memory.snapshot()
        let availBefore = processAvailableMemoryMB()
        cameraLog("MEMORY: unload ENTRY active=\(mb(before.activeMemory)) cache=\(mb(before.cacheMemory)) peak=\(mb(before.peakMemory)) iosAvailMB=\(formatMB(availBefore))")

        // GPU SYNC BARRIER — see the warning above. Synchronous; usually milliseconds.
        cameraLog("MEMORY: draining in-flight GPU work before unload…")
        MLX.Stream.gpu.synchronize()
        cameraLog("MEMORY: GPU drain complete; releasing model")

        loaded = nil
        loadedID = nil
        MLX.Memory.clearCache()

        let after = MLX.Memory.snapshot()
        let availAfter = processAvailableMemoryMB()
        cameraLog("MEMORY: unload EXIT  active=\(mb(after.activeMemory)) cache=\(mb(after.cacheMemory)) peak=\(mb(after.peakMemory)) iosAvailMB=\(formatMB(availAfter)) | ΔiosAvailMB=\(formatMB(availAfter - availBefore))")
    }
}

/// Point the library's "qwen3_5" model type at Thomas's vendored copy (`TQwen35`, in
/// Vendor/QwenVLM) instead of its own. The copy is the same recipe, line for line, plus the
/// recorders the Developer Tray reads (`EyeTrace`): the vision encoder's numbers and where
/// each word looked. The weights are untouched and still come from the shared store, so Hal
/// and every other tenant see no difference. Only the qwen3_5 entry changes; SmolVLM and any
/// other family keep the library's own code.
nonisolated func registerInstrumentedQwen() async {
    await VLMTypeRegistry.shared.registerModelType("qwen3_5") { data in
        let config = try JSONDecoder.json5().decode(TQwen35Configuration.self, from: data)
        return TQwen35(config)
    }
}

/// The same for SmolVLM2: point the library's "smolvlm" model type at Thomas's vendored copy of its
/// Idefics3 recipe (`TIdefics3`, Vendor/SmolVLM), which also records the tiles' numbers and where each
/// word looked. The library's own processor (tiling, prompt) is unchanged.
nonisolated func registerInstrumentedSmolVLM() async {
    await VLMTypeRegistry.shared.registerModelType("smolvlm") { data in
        let config = try JSONDecoder.json5().decode(TIdefics3Configuration.self, from: data)
        return TIdefics3(config)
    }
}

enum MLXEyeError: LocalizedError {
    case notInstalled(String)
    case notEnoughMemory(message: String)

    var errorDescription: String? {
        switch self {
        case .notInstalled(let repo):
            // Was: "Download it in Hal or Posey and it appears here." True on day one, when
            // this app genuinely couldn't fetch a byte. It can now — Preferences → Models →
            // Browse Model Library. Sending a user to two unreleased apps is no longer an
            // answer, and it never should have been the shipping one.
            return "\(repo) isn't downloaded yet. Get it in Preferences → Models → Browse Model Library."
        case .notEnoughMemory(let message):
            return message
        }
    }
}

// ==== LEGO END: 15 The MLX Eye (Load Any VLM) ====
