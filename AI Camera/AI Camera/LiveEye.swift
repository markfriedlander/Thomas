//
//  LiveEye.swift
//  AI Camera
//
//  The live eye: point the camera and Thomas says what he sees, out loud, again and again, as you
//  move. Words only; the hand is far too slow to keep up. The shutter still takes a full shot.
//
//  Why it exists (Mark, 2026-12-16): "the thing I'm most excited about." For play, and for people
//  who can't see well: an old friend said so, unprompted, under Part 1 of the article, and so had
//  a Claude before him. Which is also why turning it on shows a warning: Thomas is sometimes wrong,
//  and he states what he sees with the same confidence when he is (Principle 3). In the art camera
//  the photo sits beside the words and the viewer judges; here the listener may not be able to.
//  Mark: "a real concern for a specific group of people using a specific portion of the app where
//  mistakes could be harmful if the tendency were not understood." The warning is for this feature,
//  once per start, never a disclaimer on each description.
//
//  THE RHYTHM. Look, speak, and look again only when the speaking is done. So the voice never falls
//  behind the camera: whatever Thomas says is about what the camera saw a moment ago, never a backlog.
//  Every look is a fresh look (the eye is never shown its last words: that anchored it, 2026-12-17); Thomas
//  himself skips a look when the picture hasn't moved, and holds back words too like the last ones.
//
//  THE EYE. The selected one (Mark, 2026-12-17/18). Apple's is built in, has nothing to load between looks, and
//  streams, so the first sentence is spoken while the rest is still being written. A downloaded eye (Qwen,
//  SmolVLM2) streams too, through the model lane, and is slower: a fair trade, since Thomas is for learning how
//  machines see, and anyone who wants speed can choose another eye. All run on the device. The user's system prompt
//  and temperature still apply; only the locked first line differs, asking for one or two short
//  sentences because listening is slower than reading.
//
//  THE VOICE. `AVSpeechSynthesizer`, with `prefersAssistiveTechnologySettings`: when VoiceOver or
//  Spoken Content is on, Thomas speaks in that voice at that rate, the one the listener chose. The
//  audio goes wherever the phone's sound goes (the speaker, or AirPods).
//
//  THE FRAMES. Taken from the camera's preview stream (`Lens.liveFrame`), not by photographing: no
//  shutter sound, nothing saved. Not offered on a Mac yet: its camera preview proved fragile with a
//  second consumer (NEXT, the Mac camera research), so CameraView hides the button there.
//

import SwiftUI
import AVFoundation
import FoundationModels

// ==== LEGO START: 44 The Live Eye (Looking And Speaking As You Point) ====

@MainActor
@Observable
final class LiveEye: NSObject {
    static let shared = LiveEye()

    enum Phase: String {
        case off, starting, looking, speaking, slowed, cooling
    }

    private(set) var phase: Phase = .off
    var isOn: Bool { phase != .off }
    /// What is on screen: the newest description, growing as its words arrive.
    private(set) var words = ""
    /// Looks finished since the live eye was turned on, and how long the last one took (frame to the
    /// end of its words, speaking not included). For the antenna, and to tune the rhythm.
    private(set) var looks = 0
    private(set) var lastLookSeconds: Double?
    /// The last thing that went wrong, said plainly (nil when nothing has).
    private(set) var lastProblem: String?
    /// Looks that found nothing new, so Thomas said nothing (Mark, 2026-12-16: stay quiet when nothing changed).
    private(set) var quietLooks = 0
    /// What the last look wrote, spoken or not (for the antenna: a quiet look's words are otherwise invisible).
    private(set) var lastHeard = ""
    /// How much the picture had changed at the last look, against the frame Thomas last spoke about (the
    /// average difference of a 16 x 16 gray thumbnail, 0 to 255), and how many looks were skipped because it
    /// hadn't changed enough. For the antenna, and to tune `stillBelow`.
    private(set) var lastChange: Double?
    private(set) var stillSkips = 0
    /// The thumbnail of the frame Thomas last spoke about (or last found nothing new in): "when he last spoke" in
    /// Signals. And the newest frame's: "now".
    private(set) var spokenPrint: [UInt8]?
    private(set) var nowPrint: [UInt8]?
    /// Where a downloaded eye looked during its last look (Signals on): drawn over the viewfinder, cool blue beside
    /// Thomas's orange. nil for Apple's eye, which doesn't reveal it, and so nothing is drawn.
    private(set) var lastGaze: LiveGaze?
    #if DEBUG
    /// The newest frame the live eye took: what it compared and, after a move, what it was shown. For the antenna,
    /// to check that the eye sees what the viewfinder shows (Mark, 2026-12-18: "it seems like Thomas has peripheral
    /// vision... Is the viewfinder accurate to what is being passed to him?").
    @ObservationIgnored private(set) var lastFrame: CGImage?
    #endif

    /// Show Signals: what Thomas checks before he looks and speaks (the change score against the line, the two
    /// thumbnails he compares, his latest decisions). Off by default (mockup, 2026-12-17; Mark named it 2026-12-18:
    /// "Signals... Thomas is kind of an instrument"). Remembered.
    var showsSignals: Bool = UserDefaults.standard.bool(forKey: "liveShowsSignals") {
        didSet { UserDefaults.standard.set(showsSignals, forKey: "liveShowsSignals") }
    }
    /// Which maps Signals draws over the viewfinder, each its own switch, either, both or neither (Mark,
    /// 2026-12-18: "allow people to make their own choice... not forcing a user to look one way or the other"):
    /// Change, Thomas's own check (orange), on to start; Gaze, where a downloaded eye looked (blue), off to start,
    /// found and turned on. Gaze off records nothing, so it costs a look nothing. Remembered.
    var showsChange: Bool = (UserDefaults.standard.object(forKey: "liveShowsChange") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showsChange, forKey: "liveShowsChange") }
    }
    var showsGaze: Bool = UserDefaults.standard.bool(forKey: "liveShowsGaze") {
        didSet { UserDefaults.standard.set(showsGaze, forKey: "liveShowsGaze") }
    }
    /// Show the words on the card (Mark, 2026-12-18: hide them to see more of the picture; the voice carries on).
    var showsWords: Bool = (UserDefaults.standard.object(forKey: "liveShowsWords") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showsWords, forKey: "liveShowsWords") }
    }

    /// The Diary: every decision the live eye made, newest first, including the times it chose to stay quiet and
    /// why (Mark, 2026-12-18: "a diary basically of everything that was seen... the coolest part"). Kept while
    /// Thomas runs, across turning live off and on; a run of skips is one entry. Capped, oldest dropped.
    struct DiaryEntry: Identifiable, Sendable, Codable {
        enum Kind: String, Sendable, Codable { case liveOn, liveOff, first, spoke, skipped, heldBack, problem, cooling }
        var id = UUID()
        let kind: Kind
        let at: Date
        var until: Date            // a run of skips: when the last one was
        var count = 1              // skips in the run
        var change: Double?        // how much the picture had changed (0 to 255), when it was measured
        var lookSeconds: Double?   // frame to the end of the words
        var alike: Double?         // held back: the share of meaningful words in common with the last spoken
        var words = ""
        var eye = ""               // which eye looked
        /// Spoken words cut short because the view moved on: how many characters were heard (all are kept). nil = all.
        var heardUpTo: Int?
        /// Where: the place name, or the GPS coordinates when place names are off, as a shot's footer stamps it
        /// (Mark, 2026-12-18). nil without a location (no permission, or no fix yet).
        var place: String?
    }
    private(set) var diary: [DiaryEntry] = []
    /// While Thomas is open, a few hours of looking; kept on the phone, a long while (entries are small).
    static var diaryCap: Int { keepsDiaryNow ? 20_000 : 2000 }
    private static var keepsDiaryNow: Bool { UserDefaults.standard.bool(forKey: "liveKeepsDiary") }

    /// Keep the Diary on this phone, across closing Thomas (Mark, 2026-12-18: temporary by default; "if you flip the
    /// switch to keep it, Thomas will keep it and you can export"). Off: what was saved is deleted (the switch says so
    /// first); this session's entries stay until Thomas closes.
    var keepsDiary: Bool = UserDefaults.standard.bool(forKey: "liveKeepsDiary") {
        didSet {
            UserDefaults.standard.set(keepsDiary, forKey: "liveKeepsDiary")
            if keepsDiary { saveDiaryNow() } else { try? FileManager.default.removeItem(at: Self.diaryFile) }
        }
    }

    /// Clear the Diary: this session's entries, and what was saved.
    func clearDiary() {
        diary.removeAll()
        if keepsDiary { saveDiaryNow() }
    }

    private static var diaryFile: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Diary.json")
    }
    private var saveScheduled = false

    private func loadKeptDiary() {
        guard keepsDiary, let data = try? Data(contentsOf: Self.diaryFile),
              let kept = try? JSONDecoder().decode([DiaryEntry].self, from: data) else { return }
        diary = kept
    }

    /// Saved at most every few seconds while Live runs, and at once when it stops (`stop` notes "Live off").
    private func scheduleDiarySave() {
        guard keepsDiary, !saveScheduled else { return }
        saveScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self else { return }
            self.saveScheduled = false
            self.saveDiaryNow()
        }
    }

    private func saveDiaryNow() {
        guard keepsDiary else { return }
        let entries = diary
        let file = Self.diaryFile
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(entries) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    private func note(_ kind: DiaryEntry.Kind, change: Double? = nil, lookSeconds: Double? = nil,
                      alike: Double? = nil, words: String = "") {
        let now = Date()
        defer { if kind == .liveOff { saveDiaryNow() } else { scheduleDiarySave() } }
        if kind == .skipped, var last = diary.first, last.kind == .skipped {
            last.count += 1; last.until = now; last.change = change
            diary[0] = last
            return
        }
        diary.insert(DiaryEntry(kind: kind, at: now, until: now, change: change, lookSeconds: lookSeconds,
                                alike: alike, words: words, eye: Settings.shared.seer.name,
                                place: place.flatMap { $0.placeStamp ?? $0.rawStamp }), at: 0)
        if diary.count > Self.diaryCap { diary.removeLast(diary.count - Self.diaryCap) }
    }

    /// Speak the words aloud (the default), or only show them (Mark, 2026-12-16: "a silent version where the
    /// words are printed to screen but not said out loud... useful in some environments"). Remembered.
    var speaks: Bool = (UserDefaults.standard.object(forKey: "liveEyeSpeaks") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(speaks, forKey: "liveEyeSpeaks")
            if !speaks {
                synth.stopSpeaking(at: .immediate)   // muting stops the sentence in progress
            } else if oldValue == false, isOn, !synth.isSpeaking, !words.isEmpty {
                // Unmuting says what is on screen now, rather than waiting for the next new thing (Mark,
                // 2026-12-16: "it didn't speak for a moment").
                speak(words)
            }
        }
    }

    /// Thomas's own marker for a look whose words match the last spoken ones: never shown, never spoken.
    /// (The eye is never asked to say it; see `describe`.)
    static let nothingNew = "SAME"

    /// The locked first line for a live look (the user's own system prompt follows it, as in a shot).
    static let liveLayerOne = "Describe what you see in one or two short sentences. Your words are spoken aloud while the camera moves."

    private var lastSaid = ""
    /// Said "I'll look less often" for the current warm spell (said once, again only after it has cooled).
    private var announcedSlowing = false
    private var loop: Task<Void, Never>?
    private weak var lens: Lens?
    private weak var place: Place?
    private let synth = AVSpeechSynthesizer()
    /// Utterances queued and not yet finished, and who is waiting for them to finish.
    private var unspoken = 0
    private var allSpoken: CheckedContinuation<Void, Never>?
    /// Thomas's own voice speaks one sentence at a time from this queue, so when the view moves on he can finish
    /// the sentence he's in and drop the rest (Mark, 2026-12-18). Each line carries where it ends in the look's
    /// words; `voicedUpTo` is where the line now being spoken ends: what will have been heard.
    private var voiceQueue: [(line: String, endsAt: Int)] = []
    private var voicedUpTo = 0
    /// The sentence Thomas's voice is saying now (kept until the next one): the card shows it, in time with the
    /// speech, instead of the whole paragraph, whose last words were often not the ones being heard, or about a
    /// view already left behind (Mark, 2026-12-18). nil when the voice isn't Thomas's own (muted, or VoiceOver).
    private(set) var speakingLine: String?
    /// Lines handed to VoiceOver and not yet finished (see `speak`), and how many ever were (for the antenna).
    private var announcing = 0
    private(set) var announced = 0
    /// Which wait is current, so a stale safety timer can't end a newer wait.
    private var waitID = 0

    private override init() {
        super.init()
        synth.delegate = self
        loadKeptDiary()
        // VoiceOver reports each announcement finished (or cut off by a touch): that is when a line handed to it
        // is done, as the synthesizer's didFinish is for Thomas's own voice.
        NotificationCenter.default.addObserver(forName: UIAccessibility.announcementDidFinishNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.announcing > 0 else { return }
                self.announcing -= 1
                self.utteranceEnded()
            }
        }
    }

    // MARK: On and off

    func start(with lens: Lens, place: Place? = nil) {
        guard phase == .off else { return }
        self.lens = lens
        self.place = place
        phase = .starting
        words = ""
        lastSaid = ""
        looks = 0
        lastLookSeconds = nil
        lastProblem = nil
        quietLooks = 0
        lastHeard = ""
        lastChange = nil
        stillSkips = 0
        announced = 0
        spokenPrint = nil
        nowPrint = nil
        lastGaze = nil
        speakingLine = nil
        announcedSlowing = false
        note(.liveOn)
        // The screen stays on while Thomas is describing: a phone that locks itself stops the camera.
        UIApplication.shared.isIdleTimerDisabled = true
        // Spoken audio: plays with the ring switch on silent (someone relying on it needs to hear it),
        // and other sound ducks under it rather than stopping.
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? audio.setActive(true)
        lens.startFrameTap()
        DarkRoomWorker.shared.holdForLive(true)   // live and developing take turns (DarkRoomWorker.heldForLive)
        loop = Task { await run() }
    }

    func stop() {
        guard phase != .off else { return }
        loop?.cancel()
        loop = nil
        synth.stopSpeaking(at: .immediate)
        everythingSpoken()
        lens?.stopFrameTap()
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        phase = .off
        words = ""
        speakingLine = nil
        note(.liveOff)
        // A downloaded eye leaves memory when Live stops (Mark, 2026-12-18: "there's no reason to keep it on board
        // unless it's in current use"), as a shot's eye does: about 2 GB for Qwen. Through the lane, so it never
        // unloads under a shot's look.
        if case .mlx = Settings.shared.seer {
            Task { await ModelLane.shared.run("live unload") { await MLXEyeLoader.shared.unload() } }
        }
        DarkRoomWorker.shared.holdForLive(false)   // develop what waited
    }

    // MARK: The loop

    private func run() async {
        while !Task.isCancelled {
            // Continuous looking warms the phone. Apple's levels: at "serious" reduce work, at "critical" as much
            // as possible. So (Mark, 2026-12-16: "backing off, but still being useful"): at serious, keep looking
            // but rest 15 s between looks, and say so once; only at critical, stop until it cools.
            let heat = processThermalState()   // the one heat reading (DEBUG: forceable by POST /thermal)
            if heat == .critical {
                if phase != .cooling {
                    phase = .cooling
                    words = ""
                    // After cooling, describe the view afresh: the words were cleared, so "the view hasn't moved"
                    // must not keep Thomas quiet (the warm test, 2026-12-18: the panel stayed empty after cooling).
                    spokenPrint = nil
                    lastSaid = ""
                    note(.cooling, words: "The phone is too hot. I'll keep looking when it cools.")
                    speak("The phone is too hot. I'll keep looking when it cools.")
                    await waitUntilSpoken()
                }
                try? await Task.sleep(for: .seconds(5))
                continue
            }
            let slowed = heat == .serious
            if slowed && !announcedSlowing {
                announcedSlowing = true
                speak("The phone is warm, so I'll look less often.")
                await waitUntilSpoken()
            } else if !slowed {
                announcedSlowing = false
            }
            guard let lens, let frame = await lens.liveFrame() else {
                try? await Task.sleep(for: .milliseconds(300))
                continue
            }
            if Task.isCancelled { break }
            // Has the picture changed since the last thing Thomas said? If not, don't look at all. Comparing
            // words wasn't enough: a still countertop got "a beige towel on a speckled countertop", then "a
            // white cord, a brown cloth, and a mottled countertop", and each counted as new (Mark, 2026-12-17,
            // phone lying still). Not looking also saves the heat of a look.
            let print = Self.thumbnail(frame)
            nowPrint = print
            #if DEBUG
            lastFrame = frame   // the instrument: exactly what the eye is shown (GET /live/frame)
            #endif
            var change: Double?
            if let spokenPrint {
                let measured = Self.difference(print, spokenPrint)
                change = measured
                lastChange = measured
                if measured < Self.stillBelow {
                    stillSkips += 1
                    note(.skipped, change: measured)
                    phase = slowed ? .slowed : .looking
                    try? await Task.sleep(for: .seconds(slowed ? 15 : 1))
                    continue
                }
            }
            phase = .looking
            let started = Date()
            guard let said = await describe(frame) else {
                // The eye can't look at all (Apple Intelligence off or not on this device; a downloaded eye
                // missing or too big for the memory free): it has said why; nothing will change by trying again.
                note(.problem, change: change, words: lastProblem ?? "")
                await waitUntilSpoken()
                stop()
                return
            }
            if Task.isCancelled { break }
            lastLookSeconds = Date().timeIntervalSince(started)
            looks += 1
            if Self.isNothingNew(said) {
                note(.heldBack, change: change, lookSeconds: lastLookSeconds,
                     alike: Self.likeness(lastHeard, lastSaid), words: lastHeard)
                // The scene hasn't changed: say nothing, keep the last words on screen, look again after a
                // short rest (a still scene needn't be looked at as fast as a moving one).
                quietLooks += 1
                spokenPrint = print   // this view is accounted for: wait for the picture to move on from it
                phase = slowed ? .slowed : .looking
                try? await Task.sleep(for: .seconds(slowed ? 15 : 1.5))
                continue
            }
            if said.isEmpty {
                note(.problem, change: change, lookSeconds: lastLookSeconds, words: lastProblem ?? "The eye said nothing.")
            } else {
                // First words since live was turned on (or since it cooled down and began afresh).
                note(lastSaid.isEmpty ? .first : .spoke, change: change, lookSeconds: lastLookSeconds, words: said)
                lastSaid = said; spokenPrint = print
            }
            await speakWatching(since: print, entry: said.isEmpty ? nil : diary.first?.id)
            if slowed {
                phase = .slowed
                try? await Task.sleep(for: .seconds(15))
            }
            // Words only: nothing to wait for, so leave time to read before the next words replace these.
            if !speaks && !said.isEmpty {
                let wordCount = said.split(separator: " ").count
                try? await Task.sleep(for: .seconds(max(2.5, Double(wordCount) * 0.3)))
            }
        }
    }

    /// One look: the words stream in, each finished sentence is spoken as soon as it is complete, and
    /// the rest when the stream ends. Returns what was said ("" when nothing was), or nil when Apple's
    /// eye cannot look at all. A block from Apple's filter is asked once more with the filter relaxed,
    /// as a shot's look is (`Eye.lookWithRetry`); a refusal is the machine's own answer and is spoken.
    private func describe(_ image: CGImage) async -> String? {
        voicedUpTo = 0
        // A downloaded eye is the selected one: live looks through it (Mark, 2026-12-17/18).
        if case .mlx(let repoID) = Settings.shared.seer { return await describe(image, withDownloaded: repoID) }
        lastGaze = nil   // Apple's eye doesn't reveal where it looked: nothing is drawn
        let readiness = Readiness.current
        guard readiness.isReady else {
            lastProblem = readiness.explanation
            words = readiness.explanation
            speak(readiness.explanation)
            return nil
        }
        let settings = Settings.shared
        let instructions = PromptLayers.compose(layerOne: Self.liveLayerOne, userPrompt: settings.systemPrompt)
        // Every look is a fresh look. Showing the eye its last words (and asking for "SAME" when nothing had
        // changed) anchored it: on 2026-12-16, walking through the house, it repeated its first description 17
        // looks running while the camera moved, so Thomas went quiet for good (measured: GET /live). Apple's eye
        // also ignored "SAME" on a still scene. So the eye is never told what it said; Thomas compares the new
        // words with the last spoken ones himself (`saysTheSame`) and stays quiet only when they match.
        let ask = "Describe what you see."
        // After the first look, hold the words until they are all written, then speak them only if they say
        // something new.
        let holdUntilDone = !lastSaid.isEmpty
        var guardrails = SystemLanguageModel.Guardrails.default
        for attempt in 0..<2 {
            let session = LanguageModelSession(
                model: SystemLanguageModel(useCase: .general, guardrails: guardrails),
                instructions: Instructions(instructions))
            var text = ""
            var spokenUpTo = 0
            do {
                let stream = session.streamResponse(options: GenerationOptions(temperature: settings.temperature)) {
                    ask
                    Attachment(image)
                }
                for try await snapshot in stream {
                    if Task.isCancelled { return text }
                    text = snapshot.content
                    // Hold back anything that may still turn out to be the "nothing new" answer.
                    if holdUntilDone { continue }
                    words = text
                    spokenUpTo = speakFinishedSentences(of: text, from: spokenUpTo)
                }
                lastHeard = text
                if holdUntilDone && Self.saysTheSame(text, as: lastSaid) { return Self.nothingNew }
                words = text
                speak(String(Array(text)[min(spokenUpTo, text.count)...]), endsAt: text.count)
                return text
            } catch let error as LanguageModelError {
                switch error {
                case .guardrailViolation where attempt == 0:
                    guardrails = .permissiveContentTransformations
                    continue
                case .refusal(let refusal):
                    let own = (try? await refusal.explanation)?.content ?? refusal.debugDescription
                    words = own
                    speak(own)
                    return own
                default:
                    lastProblem = error.errorDescription ?? error.debugDescription
                    return ""
                }
            } catch {
                lastProblem = error.localizedDescription
                return ""
            }
        }
        return ""
    }

    /// Characters of the current downloaded-eye look already spoken (the stream's callback updates it).
    private var streamSpokenUpTo = 0

    /// One look through a downloaded eye (Qwen, SmolVLM2): the same rules as Apple's eye above. Words stream in and
    /// each finished sentence is spoken; after the first look they are held until complete and spoken only if new.
    /// There is no filter to block or relax; a refusal arrives as the model's own words. Returns nil (live stops)
    /// only when the eye can't be used at all (not downloaded, or not enough memory to load it).
    private func describe(_ image: CGImage, withDownloaded repoID: String) async -> String? {
        guard Seer.mlx(repoID: repoID).isAvailable else {
            let why = "The selected eye isn't downloaded. Choose an eye in Preferences."
            lastProblem = why; words = why; speak(why)
            return nil
        }
        let settings = Settings.shared
        let eye = MLXVLMEye(repoID: repoID, systemPrompt: settings.systemPrompt, temperature: settings.temperature)
        let holdUntilDone = !lastSaid.isEmpty
        streamSpokenUpTo = 0
        do {
            let (text, gaze) = try await eye.liveLook(at: image, layerOne: Self.liveLayerOne,
                                                      recordGaze: showsSignals && showsGaze) { [weak self] text in
                guard let self, self.isOn else { return false }
                if holdUntilDone { return true }
                self.words = text
                self.streamSpokenUpTo = self.speakFinishedSentences(of: text, from: self.streamSpokenUpTo)
                return true
            }
            guard let text else { return "" }   // stopped mid-look: live turned off, or Thomas left the front
            lastGaze = gaze
            lastHeard = text
            if holdUntilDone && Self.saysTheSame(text, as: lastSaid) { return Self.nothingNew }
            words = text
            speak(String(Array(text)[min(streamSpokenUpTo, text.count)...]), endsAt: text.count)
            return text
        } catch MLXEyeError.notEnoughMemory(let message) {
            lastProblem = message; words = message; speak(message)
            return nil
        } catch {
            lastProblem = "\(error)"
            return ""
        }
    }

    /// Speak every sentence that has finished since `spoken` (a count of characters), and return the new
    /// count. A sentence has finished when its end mark is followed by a space, so "4.9" mid-number and a
    /// last sentence still being written are left for later.
    private func speakFinishedSentences(of text: String, from spoken: Int) -> Int {
        let chars = Array(text)
        guard chars.count > spoken + 1 else { return spoken }
        var cut = spoken
        for i in spoken..<(chars.count - 1) where ".!?".contains(chars[i]) && chars[i + 1] == " " {
            cut = i + 1
        }
        if cut > spoken { speak(String(chars[spoken..<cut]), endsAt: cut) }
        return cut
    }

    /// The look's answer was "nothing new" (with or without a final full stop).
    static func isNothingNew(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).uppercased() == nothingNew
    }

    /// Below this average change (0 to 255) the picture counts as the same view. Measured 2026-12-17 on Mark's
    /// walk: phone lying still 1.2 to 3.1; held by hand on one laptop 14 to 25 (Thomas re-described it three
    /// times at the first guess, 8); turning to something new 28 to 41. Mark chose 20 ("sounds like a reasonable
    /// number"). Later, maybe a setting (Mark: let people adjust "the sensitivity... to recognize a change").
    static let stillBelow = 20.0

    /// A 16 x 16 gray thumbnail of a frame: enough to tell a moved camera from a still one, too coarse to
    /// notice sensor noise.
    static func thumbnail(_ image: CGImage) -> [UInt8] {
        let side = 16
        var bytes = [UInt8](repeating: 0, count: side * side)
        bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return bytes
    }

    /// The average difference between two thumbnails, 0 (identical) to 255, after taking away each one's
    /// overall brightness: a phone lying still read 5.6 to 7.5 without that (2026-12-17), most likely the room's
    /// lights flickering or the exposure drifting, so only the picture's arrangement is compared.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        let n = Double(a.count)
        let meanA = a.reduce(0.0) { $0 + Double($1) } / n
        let meanB = b.reduce(0.0) { $0 + Double($1) } / n
        var total = 0.0
        for i in a.indices { total += abs((Double(a[i]) - meanA) - (Double(b[i]) - meanB)) }
        return total / n
    }

    /// Whether a new description says substantially what the last one said: the share of their meaningful
    /// words (three letters or more, not "see"/"the"/"and"...) they have in common, 0.6 or more. Measured on
    /// the phone 2026-12-16: the still countertop's three looks shared almost every such word.
    static func saysTheSame(_ new: String, as old: String) -> Bool { likeness(new, old) >= 0.6 }

    /// The share (0 to 1) of meaningful words two descriptions have in common, shown in the Diary as "N% alike".
    static func likeness(_ new: String, _ old: String) -> Double {
        func words(_ s: String) -> Set<String> {
            let skip: Set<String> = ["see", "the", "and", "with", "are", "its", "this", "that", "there", "from", "into", "has", "have"]
            return Set(s.lowercased().split { !$0.isLetter }.map(String.init).filter { $0.count >= 3 && !skip.contains($0) })
        }
        let a = words(new), b = words(old)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }

    /// Each of the 256 squares' own change (0 to 255), on the same terms as `difference`: what Signals lights up.
    static func squareChanges(_ a: [UInt8], _ b: [UInt8]) -> [Double] {
        guard a.count == b.count, !a.isEmpty else { return [] }
        let n = Double(a.count)
        let meanA = a.reduce(0.0) { $0 + Double($1) } / n
        let meanB = b.reduce(0.0) { $0 + Double($1) } / n
        return a.indices.map { abs((Double(a[$0]) - meanA) - (Double(b[$0]) - meanB)) }
    }

    // MARK: The voice

    private func speak(_ text: String, endsAt: Int = 0) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Speech off means silent, VoiceOver or not (Mark, 2026-12-17, with VoiceOver on: handing the words to
        // VoiceOver to say made the mute switch look broken). A VoiceOver user can touch the words to hear them.
        guard !line.isEmpty, speaks else { return }
        // With VoiceOver on, the words go to VoiceOver instead of Thomas's own voice (Mark, 2026-12-17: "yes"). Both
        // at once competed ("two voices were just competing"); VoiceOver's own voice is at the person's own speed,
        // and a touch interrupts it the way they expect. Queued, so one sentence doesn't cut off the last.
        if UIAccessibility.isVoiceOverRunning {
            unspoken += 1
            announcing += 1
            announced += 1
            if phase == .looking { phase = .speaking }
            UIAccessibility.post(notification: .announcement, argument: NSAttributedString(
                string: line, attributes: [.accessibilitySpeechQueueAnnouncement: true]))
            return
        }
        if phase == .looking { phase = .speaking }
        // One sentence per line, each knowing where it ends in the look's words: a description held until it was
        // complete arrives here whole, and as one line it couldn't be cut short (walk, 2026-12-18: 25 s of old
        // words while Mark moved on). `endsAt` 0 = not a look's words (a notice): one line.
        let lines = endsAt > 0 ? Self.sentences(of: text, endingAt: endsAt) : [(line, 0)]
        for (sentence, end) in lines {
            unspoken += 1
            voiceQueue.append((sentence, end))
        }
        if !synth.isSpeaking && unspoken == voiceQueue.count { speakNextLine() }
    }

    /// `text`'s sentences, each with where it ends in the look's words (the text itself ends at `endingAt`).
    static func sentences(of text: String, endingAt: Int) -> [(String, Int)] {
        let chars = Array(text)
        let base = endingAt - chars.count
        var out: [(String, Int)] = []
        var start = 0
        for i in chars.indices where ".!?".contains(chars[i]) && (i + 1 == chars.count || chars[i + 1] == " ") {
            let piece = String(chars[start...i]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { out.append((piece, base + i + 1)) }
            start = i + 1
        }
        let rest = String(chars[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { out.append((rest, endingAt)) }
        return out
    }

    private func speakNextLine() {
        guard speaks else { everythingSpoken(); return }   // muted mid-description: the rest stays unsaid
        guard !voiceQueue.isEmpty else { return }
        let next = voiceQueue.removeFirst()
        voicedUpTo = max(voicedUpTo, next.endsAt)
        speakingLine = next.line
        let utterance = AVSpeechUtterance(string: next.line)
        utterance.prefersAssistiveTechnologySettings = true
        synth.speak(utterance)
    }

    /// The view moved on while Thomas was speaking: the sentence he's in finishes, the rest is dropped, and the
    /// Diary keeps every word with a mark where hearing stopped (Mark, 2026-12-18: "keep all the words... mark
    /// those words with a notation that explains where they were cut off"). Whole sentences: cutting at the word
    /// was tried the same evening and Mark took it back ("That doesn't work we have to go back to full
    /// sentences"). Thomas's own voice only: lines given to VoiceOver can't be taken back.
    private func cutShort(entry: UUID?) {
        let dropped = voiceQueue.count
        guard dropped > 0 else { return }
        voiceQueue.removeAll()
        unspoken = max(0, unspoken - dropped)
        if let entry, let i = diary.firstIndex(where: { $0.id == entry }), voicedUpTo < diary[i].words.count {
            diary[i].heardUpTo = voicedUpTo
        }
        if unspoken == 0 { everythingSpoken() }
    }

    /// While Thomas speaks, keep checking the camera, so Signals stays live and a move cuts the old words short.
    private func speakWatching(since print: [UInt8], entry: UUID?) async {
        var cut = false
        while unspoken > 0, !Task.isCancelled {
            if let lens, let frame = await lens.liveFrame() {
                let now = Self.thumbnail(frame)
                nowPrint = now
                if !cut && !voiceQueue.isEmpty && Self.difference(now, print) >= Self.stillBelow {
                    cutShort(entry: entry)
                    cut = true
                }
            }
            if unspoken > 0 { try? await Task.sleep(for: .milliseconds(250)) }
        }
        await waitUntilSpoken()
    }

    private func waitUntilSpoken() async {
        guard unspoken > 0 else { return }
        // A safety net: if a "finished" never comes (VoiceOver turned off mid-line, say), don't wait forever.
        waitID += 1
        let id = waitID
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, self.waitID == id, self.allSpoken != nil else { return }
            self.everythingSpoken()
        }
        await withCheckedContinuation { allSpoken = $0 }
    }

    private func utteranceEnded() {
        unspoken = max(0, unspoken - 1)
        if unspoken == 0 { everythingSpoken() } else if !UIAccessibility.isVoiceOverRunning { speakNextLine() }
    }

    private func everythingSpoken() {
        voiceQueue.removeAll()
        unspoken = 0
        announcing = 0
        allSpoken?.resume()
        allSpoken = nil
    }

    #if DEBUG
    /// The antenna's reading of the live eye (`GET /live`).
    var report: [String: Any] {
        ["on": isOn, "phase": phase.rawValue, "words": words, "looks": looks, "quietLooks": quietLooks, "speaks": speaks,
         "lastLookSeconds": lastLookSeconds as Any, "lastHeard": lastHeard, "announced": announced, "lastChange": lastChange as Any, "stillSkips": stillSkips,
         "voiceOverRunning": UIAccessibility.isVoiceOverRunning, "lastProblem": lastProblem as Any,
         "speaking": synth.isSpeaking, "framesTapped": lens?.isTappingFrames ?? false,
         "eye": Settings.shared.seer.token, "showsSignals": showsSignals,
         "showsChange": showsChange, "showsGaze": showsGaze, "showsWords": showsWords,
         "gaze": lastGaze.map { g -> [String: Any] in
             ["rows": g.rows, "cols": g.cols, "recorderMS": g.recorderMS,
              "imageShare": g.values.reduce(0, +), "max": g.values.max() ?? 0] } as Any,
         "spokenPrint": spokenPrint.map { $0.map(Int.init) } as Any, "nowPrint": nowPrint.map { $0.map(Int.init) } as Any,
         "diaryCount": diary.count,
         "diary": diary.prefix(40).map { e -> [String: Any] in
             ["kind": e.kind.rawValue, "at": ISO8601DateFormatter().string(from: e.at), "count": e.count,
              "change": e.change as Any, "lookSeconds": e.lookSeconds as Any, "alike": e.alike as Any,
              "words": e.words, "eye": e.eye, "heardUpTo": e.heardUpTo as Any]
         }]
    }
    #endif
}

extension LiveEye: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.utteranceEnded() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.utteranceEnded() }
    }
}

/// Hands over the newest camera frame when asked: the live eye's window onto the preview stream.
/// The capture queue offers every frame; only the one after a request is converted, scaled to at most
/// 1,280 pixels on its long side (plenty for the eye, and cheap), and handed back. No frame is held,
/// so the camera's own buffers are never starved.
nonisolated final class LiveFrameTap: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.MarkFriedlander.AI-Camera.LiveFrames")
    private let lock = NSLock()
    private var waiting: CheckedContinuation<CGImage?, Never>?
    private let context = CIContext()

    func nextFrame() async -> CGImage? {
        await withCheckedContinuation { continuation in
            lock.lock()
            let older = waiting
            waiting = continuation
            lock.unlock()
            older?.resume(returning: nil)
        }
    }

    /// Release anyone waiting (the tap is closing).
    func cancelPending() {
        lock.lock()
        let w = waiting
        waiting = nil
        lock.unlock()
        w?.resume(returning: nil)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        lock.lock()
        guard let continuation = waiting else { lock.unlock(); return }
        waiting = nil
        lock.unlock()
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            continuation.resume(returning: nil)
            return
        }
        var image = CIImage(cvPixelBuffer: pixels)
        let longest = max(image.extent.width, image.extent.height)
        if longest > 1280 {
            let scale = 1280 / longest
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        continuation.resume(returning: context.createCGImage(image, from: image.extent))
    }
}

// ==== LEGO END: 44 The Live Eye (Looking And Speaking As You Point) ====
