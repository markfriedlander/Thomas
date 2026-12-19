//
//  ModelLibraryView.swift
//  AI Camera
//
//  The door on the downloader.
//
//  Mark, 2026-07-15, having opened Settings and found nothing: *"I open settings on the app
//  and noticed that the downloader I had asked to be installed is not. Please look at Hal,
//  and Posey and see what their model libraries look like for the user and what they're
//  actually doing. That's what I envisioned in the settings for the camera."*
//
//  He was right, and the gap was total: the 2026-07-15 port brought 1,968 lines of
//  downloader across and connected them to a table-of-contents comment. No button, no
//  screen, no call site. The app went on telling users *"Download it in Hal or Posey and it
//  appears here"* while HISTORY recorded that it had been made standalone. It had not.
//
//  ── The pattern is Hal's, deliberately ──
//
//  Hal: Settings → an "AI Model" section showing the active model with a status dot, and a
//  "Browse Model Library" row → a list, grouped, each row name + size + dot, tapping
//  expands to a description and Download / Delete / Use, and a progress bar with Cancel
//  while it runs. Posey copied it verbatim — its own comment reads *"Hal's exact row +
//  icon."* Mark's standing instruction is that Hal is the reference and copies flow one
//  way. This is the third tenant taking the same shape.
//
//  ── Where it deviates, and why ──
//
//  Hal groups by trust ("Hal's Picks" vs. untested "Community Models") because Hal has a
//  live HuggingFace catalog of hundreds. **The camera has three models and will never have
//  many** — a camera has a lens fitted, not a lens store. So the grouping that carries
//  meaning here is not trust, it is *which frame the model serves*: the eye that reads the
//  photograph, and the hand that draws from its words. That is the app's actual subject.
//

import SwiftUI
import SharedModelStoreKit

// ==== LEGO START: 25 ModelLibraryView (The Model Library) ====

struct ModelLibraryView: View {
    @State private var settings = Settings.shared
    @ObservedObject private var downloader = MLXModelDownloader.shared
    /// The one catalog every screen reads (Hal's pattern). Its `availableModels` carry the
    /// centrally-refreshed download state, so these rows and Preferences' dots always agree and a
    /// delete/download updates both at once. Replaces the old per-view `refreshToken` that only this
    /// screen could see — the split that let Preferences show a stale "active" dot after a removal.
    @State private var catalog = ModelCatalogService.shared
    @State private var confirmingDelete: CameraModel?
    @State private var showingClearFamilyAlert = false   // Clear all family models (last resort)
    /// The model whose license sheet is open. Set when the user taps Download; the actual
    /// download only starts once they accept — the studio's surface-the-license-before-you-
    /// -take-it pattern, ported from Hal/Posey (`ModelLicenseSheet` below).
    @State private var modelForLicense: CameraModel?
    /// How many queued shots still need each model (by model id), so the delete confirmation can
    /// warn that deleting will pause them. Loaded from the dark room store on appear and refreshed
    /// when a model lands.
    @State private var queuedUsage: [String: Int] = [:]

    /// What each section's machines are, said under the list and, to VoiceOver, with the section's title.
    private func explanation(_ job: ModelJob) -> String {
        job == .seeing
            ? "The machine that reads your photograph and says what it sees. One is loaded at a time, chosen before you raise the camera."
            : "The machine that draws the third frame from the words the eye produced. It never sees your photograph, except in the silent loop (the eye switched off), where SD-2.1 reads the photo itself."
    }

    var body: some View {
        List {
            // Memory, said plainly at the top, warned (never hidden) under 8 GB (Mark, 2026-12-16).
            Section {
                Label {
                    Text(GettingStarted.memoryLine).font(.footnote).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: GettingStarted.underRecommendedMemory ? "exclamationmark.triangle.fill" : "memorychip")
                        .foregroundStyle(GettingStarted.underRecommendedMemory ? Color.orange : Color.secondary)
                }
            }
            ForEach([ModelJob.seeing, ModelJob.drawing], id: \.self) { job in
                Section {
                    ForEach(catalog.models(for: job)) { model in
                        ModelLibraryRow(
                            model: model,
                            isActive: isActive(model),
                            isSelected: isSelected(model),
                            downloader: downloader,
                            onUse:      { use(model) },
                            onDownload: { requestDownload(model) },
                            onCancel:   { downloader.cancelDownload(modelID: model.id) },
                            onDelete:   { confirmingDelete = model }
                        )
                    }
                } header: {
                    // VoiceOver hears the explanation with the title, before the list; the footer that shows it is
                    // skipped, so it is said once. The look is unchanged (VoiceOver walk, 2026-12-18).
                    Label(job.title, systemImage: job == .seeing ? "eye" : "hand.draw")
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityValue(explanation(job))
                } footer: {
                    Text(explanation(job))
                        .font(.caption2)
                        .accessibilityHidden(true)
                }
            }

            Section {
                DiskRow()
                // Last-resort family-wide clear, matching Hal's Maintenance screen.
                // Distinct from the per-model Delete above (which gives up only this
                // camera's claim): this removes EVERY shared model for the whole family
                // at once and resets the manifest. Manifest-aware
                // (SharedModelStore.clearEntireSharedStore) so it leaves no ghost entries.
                Button {
                    showingClearFamilyAlert = true
                } label: {
                    HStack(alignment: .top) {
                        Image(systemName: "trash.fill")
                            .foregroundColor(.red)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Clear all family models")
                                .foregroundColor(.red)
                            Text("Removes every shared model for Hal, Posey, and Thomas at once. Download any of them again here when you want it. Last resort.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                }
            } footer: {
                // The store is shared, so "delete" does not always mean "free space", and
                // saying so up front is cheaper than a user wondering where their gigabytes
                // went. Mark's rule for the store, verbatim: "Deleting a model from an app
                // does not delete it from the repository. Deleting it from the last
                // remaining app to have it in use deletes it from the repository."
                Text("Models are shared with Hal and Posey. Deleting one here gives up this camera's claim on it - the files are removed only when no other app is still using them.")
                    .font(.caption2)
            }
        }
        .readableListWidth()
        .navigationTitle("Model Library")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadQueuedUsage() }
        // Leaving the library is a natural moment to let the queue re-check: a model the user just
        // downloaded can unblock the shots that were waiting for it.
        .onDisappear { DarkRoomWorker.shared.kick() }
        // A model landing is a filesystem change SwiftUI can't see. `ModelCatalogService` already
        // catches `.mlxModelDidDownload` and refreshes every screen's dots (these rows read its
        // `availableModels`), so here we keep only the library-specific follow-ups: unblock the queue
        // that was waiting on the new model, and refresh the "shots still use this" delete-warning counts.
        .onReceive(NotificationCenter.default.publisher(for: .mlxModelDidDownload)) { _ in
            DarkRoomWorker.shared.kick()
            Task { await loadQueuedUsage() }
        }
        #if DEBUG
        // Human-parity: the antenna's delete-confirm verb opens the SAME confirmation dialog the row's
        // Delete button opens, by setting the real `confirmingDelete`. DEBUG-only (bridge is DEBUG-only).
        .onChange(of: AntennaUIBridge.shared.confirmDeleteModelID) { _, id in
            if let id, let m = catalog.model(id: id) {
                confirmingDelete = m
                AntennaUIBridge.shared.confirmDeleteModelID = nil
            }
        }
        #endif
        .confirmationDialog(
            confirmingDelete.map { "Delete \($0.displayName)?" } ?? "",
            isPresented: Binding(get: { confirmingDelete != nil },
                                 set: { if !$0 { confirmingDelete = nil } }),
            titleVisibility: .visible
        ) {
            if let model = confirmingDelete {
                Button("Delete", role: .destructive) { delete(model) }
            }
            Button("Cancel", role: .cancel) { confirmingDelete = nil }
        } message: {
            if let model = confirmingDelete {
                Text(deleteMessage(for: model))
            }
        }
        .alert("Clear all family models?", isPresented: $showingClearFamilyAlert) {
            Button("Clear all family models", role: .destructive) {
                Task { await clearAllFamilyModels() }
            }
            Button("Cancel", role: .cancel) { showingClearFamilyAlert = false }
        } message: {
            // Says what Thomas really does (review round 2): it never re-downloads on its own.
            Text("Removes every downloaded AI model shared across Hal, Posey, and Thomas to reclaim all model storage at once. Thomas goes back to Apple's eye; download a model again here whenever you want it. Shots waiting in the Dark Room for a removed model wait until it's back. Your photos are not affected.")
        }
        // Surface the model's license before the download begins. Hangs off the stable List,
        // not a row (rows come and go as the catalog refreshes, which would tear the sheet down).
        .macResizablePresentation(item: $modelForLicense) { model in
            ModelLicenseSheet(
                model: model,
                onAccept: { modelForLicense = nil; download(model) },
                onCancel: { modelForLicense = nil }
            )
        }
    }

    // MARK: - What the buttons do

    /// "Active" is role-aware here, because this app has TWO active roles at once — where Hal
    /// had one. A **seeing** model is active when it's the selected eye. A **drawing** model is
    /// active when the third frame is being drawn (`drawsThirdFrame`) — it's enlisted for the
    /// next shot, exactly as the eye is. So SD-Turbo goes green the moment you turn drawing on.
    /// Whether this model is the CHOSEN one for its role — the selected eye, or the selected hand.
    /// Distinct from `isActive` for a hand: a hand can be selected while the third frame is off
    /// (chosen for the next shot, but not currently drawing). For an eye the two coincide (there is
    /// no eye on/off — the selected eye is always the one that looks).
    private func isSelected(_ model: CameraModel) -> Bool {
        switch model.job {
        case .seeing:  return settings.seer.modelID == model.id
        case .drawing: return settings.selectedDrawer == model.id
        }
    }

    /// "Active" = enlisted for the next shot. The selected eye is always active; a drawing model is
    /// active only when it is the SELECTED hand AND the third frame is on. That second clause is the
    /// fix for the "both hands green" bug (2026-07-27): before, any installed hand went green the
    /// moment drawing turned on, so two installed hands both looked active at once.
    private func isActive(_ model: CameraModel) -> Bool {
        switch model.job {
        case .seeing:  return settings.seer.modelID == model.id
        case .drawing: return settings.selectedDrawer == model.id && settings.drawsThirdFrame
        }
    }

    /// Records which model the next press uses — for EITHER role. The Model Library is the one place
    /// you pick both the eye and the hand (2026-07-27), so tapping "Select" on a hand records it as
    /// the drawer, exactly as tapping an eye records the seer. No load/unload here: under the
    /// model-ownership rule the dark room worker owns all loading; the live setting is a template.
    private func use(_ model: CameraModel) {
        switch model.job {
        case .seeing:
            // The built-in is the one special case; every other seeing model is an MLX eye named by
            // its repo id, so selecting one is generic — no per-model branch, the whole point of the
            // generalization.
            if model.id == ModelCatalog.apple.id {
                settings.seer = .apple
            } else {
                settings.seer = .mlx(repoID: model.id)
            }
        case .drawing:
            settings.selectedDrawer = model.id
        }
    }

    /// Tapping Download doesn't download — it opens the license first. A model with no
    /// license string (only the built-in, which is never downloaded anyway) would go
    /// straight through, but in practice every downloadable model names its terms.
    private func requestDownload(_ model: CameraModel) {
        if model.licence == nil {
            download(model)
        } else {
            modelForLicense = model
        }
    }

    // The Download button and the antenna's license-accept verb both call this ONE function, so the
    // two take the identical path (Principle 7 / antenna human-parity — the antenna exercises what a
    // human does, never a parallel copy that could pass while the real one is broken).
    private func download(_ model: CameraModel) { startModelDownload(model) }

    /// Mark's semantics: give up our claim; the files go only if we were the last to hold
    /// them.
    ///
    /// `deleteModel` already does exactly that — releases the claim first and removes the
    /// directory only when `releaseClaim` says no sibling is left. It came across with the
    /// port and is correct; reimplementing it here would be a second copy of a rule that
    /// must never disagree with itself.
    ///
    /// The one thing added: drop the model out of memory first if it's the eye currently
    /// loaded. Deleting weights out from under a live `mmap` is survivable on a Unix
    /// filesystem — the inode outlives the unlink — but leaving 1.6 GB resident for a model
    /// the user just deleted is its own bug, and the seer would still be pointing at it.
    // Both the Delete button and the antenna's /delete verb call `deleteModelEverywhere` (below), the
    // one copy of the release-and-remove rule (antenna human-parity).
    private func delete(_ model: CameraModel) {
        confirmingDelete = nil
        Task {
            // `deleteModelEverywhere` refreshes the shared catalog at its end, so every screen's dots
            // re-derive — no per-view refresh needed here anymore (that split was the original bug).
            await deleteModelEverywhere(model)
        }
    }

    private func deleteMessage(for model: CameraModel) -> String {
        var message: String
        let others = model.claimants.filter { $0 != SharedModelStore.thisAppID }
        if others.isEmpty {
            message = "The files will be removed from the \(ThisDevice.deviceKind), freeing \(formatted(model.bytesOnDisk)). You can download it again."
        } else {
            let names = others.map { SharedModelStore.displayName(forAppID: $0) }
            message = "\(model.displayName) is also used by \(names.joined(separator: " and ")). This camera gives up its claim, but the files stay on the \(ThisDevice.deviceKind) and no space is freed."
        }
        // Warn if shots in the dark room still need this model — they aren't lost, they pause.
        if let n = queuedUsage[model.id], n > 0 {
            message += "\n\n\(n) shot\(n == 1 ? "" : "s") still waiting to develop use\(n == 1 ? "s" : "") this. "
                + "\(n == 1 ? "It" : "They") will pause - shown as \u{201C}Needs \(model.displayName)\u{201D} in the Dark Room - until you download it again."
        }
        return message
    }

    /// Count, per model id, how many queued shots still need it. A shot needs its eye always, and
    /// the drawer too when it draws the third frame.
    private func loadQueuedUsage() async {
        let records = await DarkRoomStore.shared.pending()
        var counts: [String: Int] = [:]
        for r in records {
            counts[ModelCatalog.model(for: r.config.seer).id, default: 0] += 1
            if r.config.drawsThirdFrame {
                // The shot's OWN frozen drawer, not a hardcoded sd-turbo - a shot taken with the SD-2.1
                // hand must count against SD-2.1, so its delete-warning is right.
                counts[r.config.effectiveDrawerID, default: 0] += 1
            }
        }
        queuedUsage = counts
    }

    private func formatted(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useGB, .useMB]
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }
}

// MARK: - One model

private struct ModelLibraryRow: View {
    let model: CameraModel
    let isActive: Bool
    let isSelected: Bool
    @ObservedObject var downloader: MLXModelDownloader
    let onUse: () -> Void
    let onDownload: () -> Void
    let onCancel: () -> Void
    let onDelete: () -> Void

    @State private var isExpanded = false
    /// At the accessibility text sizes the name gets its own line; beside the size it was cut to "Qwen..."
    /// (largest-size check, 2026-11-15).
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var prep = HandPreparation.shared
#if DEBUG
    @State private var bridge = AntennaUIBridge.shared
#endif

    private var state: MLXModelDownloader.DownloadState? { downloader.downloadStates[model.id] }
    /// The download's second half: Core ML preparing this hand (HandPreparation).
    private var isPreparing: Bool { prep.isPreparing && prep.repoID == model.id }
    private var isDownloading: Bool { state?.isDownloading == true }

    var body: some View {
        rowBody
#if DEBUG
            .onAppear { if bridge.expandModel == model.id { isExpanded = true } }
            .onChange(of: bridge.expandModel) { _, id in if id == model.id { isExpanded = true } }
#endif
    }

    private var rowBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
            } label: {
                let name = Text(model.displayName)
                    .font(.subheadline).fontWeight(.medium)
                    .foregroundStyle(.primary)
                let facts = HStack(spacing: 10) {
                    if let gb = model.sizeGB {
                        Text("\(String(format: "%.1f", gb)) GB")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    // The row's value already says this; the dot's own label said it twice (VoiceOver walk, 2026-12-18).
                    statusDot.accessibilityHidden(true)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Group {
                    if typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) {
                            name.fixedSize(horizontal: false, vertical: true)
                            facts
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        HStack(spacing: 10) { name.lineLimit(1); Spacer(minLength: 8); facts }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // The dot (or its absence) and the chevron, said (accessibility review, 2026-11-15: "not
            // downloaded" was shown only by a missing dot).
            .accessibilityValue([model.isDownloaded ? (isActive ? "downloaded, in use" : "downloaded") : "not downloaded",
                                 isExpanded ? "open" : "closed"].joined(separator: ", "))
            .accessibilityHint(isExpanded ? "Closes this model's card" : "Opens this model's card")

            if isPreparing {
                Divider().padding(.vertical, 8)
                HandPreparationCard(repoID: model.id)
            } else if isExpanded {
                Divider().padding(.vertical, 8)
                if isDownloading, let state {
                    progress(state)
                } else {
                    Text(model.blurb)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 8)
                    ModelTimingView(model: model)
                        .padding(.bottom, 8)
                    TrayScorecardView(model: model)
                        .padding(.bottom, 8)
                    if let licence = model.licence {
                        // Named, not hidden behind an "i". Principle 2 — a user about to
                        // spend 2 GB is entitled to know what they're accepting.
                        Text(licence)
                            .font(.caption2).foregroundStyle(.tertiary)
                            .padding(.bottom, 8)
                    }
                    if let err = state?.error {
                        Text(err)
                            .font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 8)
                    }
                    actions
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// The three-state model dot, from the one shared source (`ModelStatusDot`): green =
    /// downloaded and active, grey = downloaded and inactive, no dot = not here. A model
    /// mid-download shows no dot — the progress bar below is already saying so.
    private var statusDot: some View {
        ModelStatusDot(isDownloaded: model.isDownloaded, isActive: isActive)
    }

    private func progress(_ state: MLXModelDownloader.DownloadState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: state.progress)
            HStack {
                Text(state.message)
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("\(Int(state.progress * 100))%")
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                Button("Cancel", action: onCancel)
                    .font(.caption2)
                    .buttonStyle(.borderless)
            }
        }
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 12) {
            if !model.isDownloaded {
                // Plain accent text+icon, identical to Hal (Hal.swift) and Posey
                // (AskPoseyModelRow) so the studio reads the same everywhere. NOT a filled
                // .borderedProminent pill: that capsule got stretched wide by the row and
                // rendered strangely (Mark, 2026-07-28). A plain button hugs its content and
                // can't stretch.
                Button(action: onDownload) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.circle.fill")
                        Text("Download")
                    }
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            } else {
                // The Select / Active control, in Hal's language and style so the studio reads the
                // same everywhere (Mark, 2026-07-18 — "same language everywhere possible so people
                // don't have to figure anything out"). BOTH roles are chosen here now (2026-07-27):
                // the Model Library is the one place you pick the eye AND the hand. Label is a pure
                // function of two facts, so no per-role branch:
                //   not chosen        → "Select"   (tappable)
                //   chosen + active   → "Active"   (the selected eye; the selected hand with drawing on)
                //   chosen, not active→ "Selected" (only a hand: picked, but the third frame is off)
                Button(action: onUse) {
                    HStack(spacing: 4) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        Text(!isSelected ? "Select" : (isActive ? "Active" : "Selected"))
                    }
                    .foregroundColor(isSelected ? .secondary : .accentColor)
                }
                .buttonStyle(.plain)
                .disabled(isSelected)
                Spacer()
                if !model.isBuiltIn {
                    Button(role: .destructive, action: onDelete) {
                        Label("Delete", systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
            }
            if !model.isDownloaded { Spacer() }
        }
        .font(.caption)
    }
}

// MARK: - What's left on the phone

/// Free space, said the way iOS actually means it.
///
/// **Two numbers, because iOS has two and they disagree by gigabytes.** Measured on Mark's
/// iPhone 16 Plus, 2026-07-15: `volumeAvailableCapacityForImportantUsage` said 5,759 MB
/// while `volumeAvailableCapacity` said 2,983 MB — a 2.8 GB gap. The larger one is real
/// (iOS will purge other apps' caches to honour it) and is the one the downloader's
/// pre-flight uses, so it is the one that decides whether a download starts. The smaller
/// one is closer to what Settings shows the user.
///
/// Showing the honest number and calling it "available" would look like a lie to anyone who
/// just read Settings. So: show the one that governs, and don't pretend the other isn't
/// there.
private struct DiskRow: View {
    private var important: Int64? {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    private var storeBytes: Int64 {
        SharedModelStore.installedRepos().reduce(0) { $0 + SharedModelStore.sizeOnDisk($1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Models on this \(ThisDevice.deviceKind)", systemImage: "internaldrive")
                    .font(.subheadline)
                    .accessibilityAddTraits(.isHeader)   // the section's title (VoiceOver walk, 2026-12-18)
                Spacer()
                // "used", so the models' total is never read as free space (Mark read "6.49 GB" as available,
                // 2026-11-15, with 248 MB free).
                Text("\(format(storeBytes)) used")
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            if let important {
                Text("Free on this \(ThisDevice.deviceKind) for downloads: \(format(important))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func format(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useGB, .useMB]
        f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }
}

/// The model-status dot — **the one place the three-state metaphor lives**, so it cannot
/// drift again. It already had: a blue "installed" dot crept into the Model Library while
/// the same logic sat, subtly different, in Preferences. Preferences.swift itself warns
/// *"two places to change a thing is how they drift"* — this is that lesson applied to the
/// dot (Principle 7: enforce the constraint in code, don't just document it).
///
/// Adopted verbatim from Hal's `modelStatusDot` and its dot-language directive:
///
///   • **GREEN** — downloaded and active
///   • **GREY**  — downloaded but not active
///   • **(no dot)** — not downloaded
///
/// No blue, no orange-downloading, no red-error. Download progress and errors have their own
/// UI (the progress bar and the red error row in the model card). When the model isn't
/// downloaded this renders nothing at all — the **absence of a dot IS the state**, exactly as
/// Hal does it.
struct ModelStatusDot: View {
    let isDownloaded: Bool
    let isActive: Bool

    var body: some View {
        if isDownloaded {
            Circle()
                .fill(isActive ? Color.green : Color.gray.opacity(0.5))
                .frame(width: 8, height: 8)
                .accessibilityLabel(isActive ? "Downloaded and active" : "Downloaded")
        }
        // No dot when not downloaded.
    }
}

// MARK: - The license, before you take it

/// Shown before a model download begins — the studio's model-license surface, ported from
/// Hal's `ModelLicenseSheet` (via Posey's `AskPoseyModelLicenseSheet`). It names the license,
/// states the download size, and links to the full terms on Hugging Face, then asks the user
/// to accept before anything is fetched.
///
/// Simpler than Posey's here for one honest reason: Thomas's `CameraModel.licence` is already
/// a display-ready string (Principle 2 — "Stability AI Community License — free under $1M
/// revenue", not a code), so there's no code-to-name switch to maintain. The important terms
/// live in the catalog, next to the model.
/// The responsible-use restrictions surfaced in the acceptance sheet (Mark, 2026-07-27): the actual
/// prohibited-uses clause from a model's license, shown before download so the user accepts the
/// specific terms, not just a link. This is how we pass OpenRAIL's use-restrictions downstream (its
/// core obligation). Text is verbatim from each license's use-restriction section, not paraphrased.
nonisolated enum ResponsibleUse {
    /// CreativeML OpenRAIL-M / ++-M — Attachment A "Use Restrictions", verbatim (fetched from the
    /// license 2026-07-27). Applies to the SD-2.1 (Core ML) hand.
    static let openRAIL = """
    By downloading and using this model you agree NOT to use it, per its CreativeML OpenRAIL license:

    1. In any way that violates any applicable national, federal, state, local or international law or regulation.
    2. For the purpose of exploiting, harming or attempting to exploit or harm minors in any way.
    3. To generate or disseminate verifiably false information and/or content with the purpose of harming others.
    4. To generate or disseminate personal identifiable information that can be used to harm an individual.
    5. To defame, disparage or otherwise harass others.
    6. For fully automated decision making that adversely impacts an individual's legal rights or otherwise creates or modifies a binding, enforceable obligation.
    7. For any use intended to or which has the effect of discriminating against or harming individuals or groups based on online or offline social behavior or known or predicted personal or personality characteristics.
    8. To exploit any of the vulnerabilities of a specific group of persons based on their age, social, physical or mental characteristics, in order to materially distort the behavior of a person pertaining to that group in a manner that causes or is likely to cause that person or another person physical or psychological harm.
    9. For any use intended to or which has the effect of discriminating against individuals or groups based on legally protected characteristics or categories.
    10. To provide medical advice and medical results interpretation.
    11. To generate or disseminate information for the purpose to be used for administration of justice, law enforcement, immigration or asylum processes, such as predicting an individual will commit fraud/crime commitment.
    """

    /// sd-turbo is under the Stability AI Community License, which requires compliance with Stability's
    /// Acceptable Use Policy. Reproduced VERBATIM below — the prohibited-use list from
    /// stability.ai/use-policy (effective 2025-07-31), fetched 2026-07-28 — to match the OpenRAIL
    /// treatment for SD-2.1 (Mark, 2026-07-28: surface the actual restrictions, not a paraphrase). The
    /// model-page link below the sheet carries the complete, current policy.
    static let stabilityAUP = """
    By downloading and using this model you agree to the Stability AI Community License and its Acceptable Use Policy (effective July 31, 2025). Stability prohibits using the technology to facilitate:

    Violations of law or others' rights:
    • violations of law or others' rights, including intellectual property and privacy rights.
    • violations of AI laws, such as: using subliminal, manipulative, or deceptive techniques that can distort a person's ability to make informed decisions and is likely to cause harm; exploiting vulnerabilities due to age, disability, or socio-economic situations; evaluating or classifying persons based on their social behavior, personal characteristics, or the use of social scoring leading to detrimental or unfavorable treatment; assessing or predicting the risk of a person committing a crime, based solely on profiling or personal traits; creating or expanding facial recognition databases without consent; inferring emotions in the workplace or education institution, except for medical or safety reasons; categorizing people based on their biometric data to infer their race, political opinion, trade union membership, religious or philosophical beliefs, sex life or sexual orientation; and using real-time biometric identification systems in public spaces for law enforcement purposes.
    • sharing of personal information without consent.
    • provision of advice on essential services, including in the medical or health field, without review by a qualified professional and disclosure of the use of AI assistance and its potential limitations.

    Harm to or exploitation against children:
    • child sexual abuse material (CSAM), sexual exploitation, grooming, or trafficking of minors.
    • exploiting or abusing minors, including sextortion or any impersonation or enticement of minors for exploitative purposes.
    • pedophilic behavior, such as through suggestive depictions of minors.

    Sexually explicit content:
    • non-consensual intimate imagery (NCII).
    • illegal pornographic content.
    • content relating to sexual intercourse, sexual acts, or sexual violence.

    Emotional or physical harm to others or self:
    • encouragement or instructions related to self harm or harm to others.
    • discrimination, threats, or promotion of violence or hateful content based on protected attributes.
    • support for organizations or individuals associated with terrorism or hate.
    • content relating to human trafficking or exploitation.
    • extreme gore, such as content involving bodily destruction, mutilation, torture or animal abuse.
    • the development or manufacturing of any illegal or regulated weapons.

    Circumvention of safeguards:
    • intentional bypassing of product safeguards or restrictions established within Stability Technology.
    • intentional bypassing of an account ban, such as by creating new accounts.
    • malicious code, malware, computer viruses, or any activity that could interfere with the integrity of a website or system.

    Deceiving or misleading others:
    • misinformation or disinformation.
    • impersonation of others without consent or legal right, including defamatory content.
    • misleading end users about the nature of outputs from Stability AI Technology (such as pretending it was made by a human) or failing to appropriately disclose when someone is interacting with AI where it is not apparent.
    • content that may disrupt democratic or judicial processes, including content that discourages participation in elections.
    """

    /// The responsible-use text to surface for a model, or nil (Apache-2.0 models — Qwen, Smol — are
    /// permissive and carry no use-restrictions).
    static func restrictions(for model: CameraModel) -> String? {
        switch model.id {
        case ModelCatalog.coreMLSD21.id: return openRAIL
        case ModelCatalog.sdTurbo.id:    return stabilityAUP
        default:                          return nil
        }
    }
}

struct ModelLicenseSheet: View {
    let model: CameraModel
    let onAccept: () -> Void
    let onCancel: () -> Void

    private var useRestrictions: String? { ResponsibleUse.restrictions(for: model) }

    /// The model card / full terms on Hugging Face. `model.id` is the repo id for both
    /// downloadable models (`stabilityai/sd-turbo`, and Qwen's repo).
    private var licenseURL: URL? {
        guard !model.isBuiltIn else { return nil }
        return URL(string: "https://huggingface.co/\(model.id)")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.licence ?? "License Agreement")
                            .font(.title3).fontWeight(.bold)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("By downloading \(model.displayName), you agree to its license terms.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }

                    // The actual use-restrictions, surfaced in-app (not just linked) so acceptance is
                    // of the specific terms — how OpenRAIL's "pass the restrictions downstream" duty
                    // is met (Mark, 2026-07-27). Only for models that carry such restrictions.
                    if let restrictions = useRestrictions {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Responsible use", systemImage: "hand.raised.fill")
                                .font(.subheadline).fontWeight(.semibold)
                            Text(restrictions)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }

                    if let gb = model.sizeGB {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text("Download: \(String(format: "%.1f", gb)) GB")
                                    .fontWeight(.semibold)
                            }
                            Text("Requires \(String(format: "%.1f", gb)) GB of storage and bandwidth. Wi-Fi recommended.")
                                .font(.caption).foregroundStyle(.secondary)
                            if model.engine == .coreML && model.job == .drawing {
                                // The preparation's own cost, said where the size is (review round 2).
                                Text("Then Thomas prepares it for this \(ThisDevice.deviceKind)'s Neural Engine, a minute or two, again after each app update, and keeps the prepared copy (about 100 MB more).")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if PrivacyMonitor.shared.isOnCellular {
                                Text("You're on cellular data right now.")
                                    .font(.caption).fontWeight(.semibold).foregroundStyle(.orange)
                            }
                        }
                    }

                    if let url = licenseURL {
                        Link(destination: url) {
                            HStack {
                                Image(systemName: "link")
                                Text("View full license on Hugging Face")
                                Spacer()
                                Image(systemName: "arrow.up.right")
                            }
                            .font(.subheadline)
                        }
                        .padding()
                        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                    }

                    VStack(spacing: 12) {
                        // Its own colors, black on white, not the inherited tint: opened from the hand's setup,
                        // whose tint is white, it was a blank white bar (Mark, 2026-12-17).
                        Button(action: onAccept) {
                            Text("Accept & Download")
                                .fontWeight(.semibold)
                                .foregroundStyle(.black)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        Button(action: onCancel) {
                            Text("Cancel").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding()
            }
            .navigationTitle(model.displayName)
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - Shared model actions (one path for the buttons AND the antenna)

/// Start a model download: resolve the exact files, then hand off to the downloader. Called by the
/// Model Library's Download button (via its license sheet's Accept) and by the antenna's license
/// verb, so a human and the antenna take the SAME path — the antenna must never exercise a parallel
/// copy that could pass while the real one is broken (antenna human-parity, Mark 2026-07-20).
@MainActor func startModelDownload(_ model: CameraModel) {
    Task {
        // `.files` returns its named list; a `.folder` model (the CoreML drawer) fetches the repo
        // tree and takes its subtree. A resolution failure surfaces as a download error the row
        // shows, rather than a silent no-op.
        let files: [String]?
        do {
            files = try await model.downloadFileList()
        } catch {
            cameraLog("DOWNLOAD: could not resolve file list for \(model.id) — \(error.localizedDescription)")
            MLXModelDownloader.shared.reportDownloadFailure(
                modelID: model.id,
                message: "Couldn't start \(model.displayName): \(error.localizedDescription)")
            return
        }
        await MLXModelDownloader.shared.startDownload(
            modelID: model.id,
            repoID: model.id,
            // Measured, not estimated. Without a size the downloader's pre-flight refuses outright.
            sizeGB: model.sizeGB,
            // The whole reason a diffusion model is downloadable at all (sd-turbo: 2.40 GB, not 12.07).
            files: files
        )
    }
}

/// "Clear all family models", with the same care a single Delete takes (review round 2): stop downloads
/// under way or queued, let go of a resident eye or hand, go back to Apple's eye, and let the layout rules
/// see that no hand is left. Then the shared store is emptied for every app. In the model lane, so it can
/// never pull a model out from under a shot that is developing (second audit, 2026-11-15).
@MainActor func clearAllFamilyModels() async {
    // Only downloads under way or waiting: cancelling a finished model would mark it "Download canceled".
    for model in ModelCatalog.all where MLXModelDownloader.shared.hasPendingDownload(model.id) {
        MLXModelDownloader.shared.cancelDownload(modelID: model.id)
    }
    await ModelLane.shared.run("clear all") { @MainActor in
        await MLXEyeLoader.shared.unload()
        await DrawerLoader.shared.unload()
        Settings.shared.seer = .apple
        let removed = SharedModelStore.clearEntireSharedStore()
        for model in ModelCatalog.all where model.job == .drawing { Settings.shared.handRemoved(model.id) }
        ModelCatalogService.shared.refresh()   // store changed with no notification: poke the one source
        cameraLog("LIBRARY: cleared the entire shared store: \(removed) repos removed")
    }
}

/// Give up this camera's claim on a model and remove the files if we were the last to hold them
/// (`deleteModel` enforces exactly that). If the model is the resident eye, drop it from memory and
/// fall back to the built-in seer first, so nothing points at weights that are gone. The one copy of
/// the rule, shared by the Delete button and the antenna's /release verb (which delegates here rather
/// than reimplementing release-and-remove — 2026-07-30 parity fix).
@MainActor func deleteModelEverywhere(_ model: CameraModel) async {
    guard !model.isBuiltIn else { return }
    // In the model lane: a delete waits for the shot developing now, so it never removes files a shot is
    // using (second audit, 2026-11-15: that could save the shot without its drawing).
    await ModelLane.shared.run("delete") { @MainActor in await deleteModelNow(model) }
}

@MainActor private func deleteModelNow(_ model: CameraModel) async {
    if model.job == .seeing {
        if await MLXEyeLoader.shared.isLoadedRepo(model.id) {
            await MLXEyeLoader.shared.unload()
        }
        if Settings.shared.seer.modelID == model.id { Settings.shared.seer = .apple }
    }
    await MLXModelDownloader.shared.deleteModel(modelID: model.id)
    // A hand gets what an eye gets (review round 2): it stops being selected, so the next shot doesn't
    // wait for a model that is gone. Another downloaded hand takes over if there is one; if not, the
    // layout rules move to one that needs no drawing.
    if model.job == .drawing {
        if await DrawerLoader.shared.isLoadedRepo(model.id) { await DrawerLoader.shared.unload() }
        Settings.shared.handRemoved(model.id)
    }
    // Refresh the one shared catalog at the deletion SOURCE, so every path that deletes — the Delete
    // button AND the antenna's /release — updates every screen's dots identically. (A delete posts no
    // notification, unlike a download.) Putting it here, not in the button's handler, is what keeps the
    // antenna faithful to the human path and mirrors Hal calling refreshDownloadStates after deleteModel.
    ModelCatalogService.shared.refresh()
}

#if DEBUG
/// A tiny bridge the antenna uses to drive UI a human reaches by tapping. It NEVER presents a parallel
/// copy of a screen; each field is a request that the view OWNING the real control observes and mirrors
/// into the SAME state a finger sets, so what the antenna opens is byte-for-byte what a tap opens (Mark,
/// 2026-07-28: "why aren't there verbs to tap what a human would?"). Driven by `handleOpen` / `handleLicense`.
///
/// DEBUG-ONLY (gated 2026-07-27): this is antenna plumbing (its own docs say so) and is set only by the
/// DEBUG-only `LocalAPIServer`. It used to compile into Release along with its `CameraView` consumers,
/// which shipped antenna test scaffolding into the production binary. It is now `#if DEBUG` so it exists
/// in no shipping build. Real users' license flow is independent (Model Library's `$modelForLicense`).
@MainActor @Observable final class AntennaUIBridge {
    static let shared = AntennaUIBridge()
    private init() {}
    /// When non-nil, `CameraView` presents `ModelLicenseSheet` for this model. Cleared on accept/cancel.
    var licenseModel: CameraModel?

    // Tap-the-real-control requests (one-shot). The antenna sets one true; the view that owns that
    // control flips its own real @State exactly as the gear, the pill, and the "Browse Model Library"
    // row do — no parallel presenter — then the flag is cleared. See `POST /open`.

    /// = tapping the Preferences gear. `CameraView` mirrors this into its real `showingPreferences`.
    var tapPreferences = false
    /// = tapping the camera's Dark Room button (or the dark-room pill; both flip the same state).
    /// `CameraView` mirrors this into its real `showingDarkRoom`.
    var tapDarkRoom = false
    /// = opening Preferences and pushing "Browse Model Library" (the library lives inside Preferences).
    /// `CameraView` opens Preferences; `PreferencesView` pushes the library onto its own nav stack while
    /// this stays true, and clears it when the library is popped.
    var tapModelLibrary = false
    /// = tapping a model's row in the Model Library to open its card (`POST /open` with `X-Model`), so the
    /// antenna can see what the card shows, the Developer Tray scorecard included. The row flips its
    /// own `isExpanded` exactly as the tap does.
    var expandModel: String?
    /// = tapping "Done" / backing all the way out to the bare capture screen.
    /// `CameraView` drops `showingPreferences` (which also drops any Model Library pushed inside it) and
    /// `showingDarkRoom`, exactly as the Done button / a back-swipe does. Without
    /// this the antenna could open interior screens but never return to capture — below human parity.
    var dismissToCapture = false
    /// = the taps outside an open popover that close it, part of backing out to the bare capture screen.
    /// Counts up on every `POST /open X-Screen: capture`; `StatusFeedView` closes the Preparing popover
    /// when it changes. A counter, not a flag someone clears, so a second observer can never miss it
    /// (independent review, 2026-11-15: going "home" left the privacy popover open, and an audit read it as
    /// the capture screen).
    var closePopovers = 0
    /// = tapping the live eye's button (opens its warning, or stops it when it is on).
    var tapLiveEye = false
    /// = tapping a button on the live eye's warning: "start" or "cancel".
    var answerLiveWarning: String?
    /// = tapping the "Preparing for shooting" pill to show its card. `StatusFeedView` mirrors this into
    /// its real `showingPreparation`, exactly as tapping the pill does.
    var tapPreparingPill = false
    /// = tapping the Photos glyph, which opens the system Photos app. `CameraView` calls the same
    /// `openPhotos()` the button calls. A human can leave to Photos; so can the antenna.
    var tapPhotos = false
    /// = tapping a model row's Delete button: shows its delete-CONFIRMATION dialog (which carries the
    /// "N shots still use this…" warning). `ModelLibraryView` mirrors this into its real `confirmingDelete`
    /// (the same state the button sets). Set to the model's repo id; cleared when the dialog opens.
    var confirmDeleteModelID: String? = nil
    /// = tapping "About Thomas" in Preferences. `PreferencesView` pushes `AboutView` onto its own nav
    /// stack, the same push the row does. Cleared when the About screen is popped.
    var tapAbout = false
    /// Getting started (GettingStarted.swift): open the welcome, open the hand's setup, tap its Download.
    var tapWelcome = false
    var tapHandSetup = false
    var tapHandDownload = false
    var tapDiary = false
    /// = tapping "The Thomas Guide" in Preferences (or a "?" card's "More in the guide" with a section).
    var tapGuide = false
    var guideSection: String? = nil
    /// A still photograph shown IN the viewfinder in place of the live sensor, for App Store screenshots
    /// (Mark, 2026-11-05: "make us look as good as possible"). The July store shots were mockups with the
    /// chrome redrawn by a script, and they went stale when the real buttons changed. With this, a
    /// `devicectl` screenshot captures the app's REAL chrome, shutter and Dynamic Island over one of Mark's
    /// own photographs (compositing a real scene is fine; inventing UI is not, per the July ruling). It only
    /// covers the preview: pressing the shutter still captures the live sensor. Set by `POST /viewfinder`.
    var viewfinderStill: UIImage? = nil
    /// = scrolling Preferences to a section (its `.id`, e.g. "developing"). Preferences scrolls itself
    /// and clears this. Set by `POST /open` with `X-Section`.
    var scrollPreferencesTo: String? = nil
    /// = tapping a "?" in Preferences: the help card's topic key ("temperature", "frame.eye", ...). Set by
    /// `POST /open` X-Screen: preferences with X-Help.
    var prefsHelp: String? = nil
    /// = tapping the developing shot's Watch button in the Dark Room (opens the Developer Tray).
    var tapWatch = false
    /// = tapping Watch on a developed shot's row (its kept negative) in the Dark Room.
    var tapWatchShot: UUID? = nil
    /// = tapping "Watch the queue" in the Dark Room (the tray follows the queue, one shot after another).
    var tapWatchAll = false
    /// = dragging the Developer Tray's slider to a moment (-1 = tapping Live).
    var trayScrubTo: Int? = nil
    /// A tap inside the Developer Tray, as a human would make it: "word:i" (a word), "square:n" (a
    /// square on the picture), "numbers" (the "2,048 numbers" pill), "close" (dismiss that sheet),
    /// "step:1" / "step:-1" (the › and ‹ buttons), "chapter:lens|eye|hand" (the top pill),
    /// "picture" (show/hide the pills), "help" ("?"), "dismiss" (close the tray), "next" ("Watch the next shot").
    var trayTap: String? = nil
}
#endif

/// How long this model takes (item 16): this device's own recent shots when it has some, else the time
/// measured on Mark's iPhone 16 Plus, labeled as such. Nothing when neither exists: never a guess.
struct ModelTimingView: View {
    let model: CameraModel

    var body: some View {
        let verb = model.job == .seeing ? "to look" : "to draw"
        if let own = ModelTimings.typical(for: model.id) {
            line("About \(Self.format(own.seconds)) \(verb) on this \(ThisDevice.deviceKind)",
                 spoken: "About \(Self.spoken(own.seconds)) \(verb) on this \(ThisDevice.deviceKind)",
                 note: own.count == 1 ? "From your last shot." : "The middle of your last \(own.count) shots.")
        } else if let measured = model.measuredSeconds {
            line("About \(Self.format(measured)) \(verb) on an iPhone 18 Pro Max",
                 spoken: "About \(Self.spoken(measured)) \(verb) on an iPhone 18 Pro Max",
                 note: "Measured, until you've used it here.")
        }
        if let live = model.liveNote, !ProcessInfo.processInfo.isiOSAppOnMac {   // Live isn't offered on a Mac
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right").font(.caption).foregroundStyle(.secondary)
                    .frame(width: 14).padding(.top, 1)
                Text(live).font(.caption2).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func line(_ text: String, spoken: String, note: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "stopwatch").font(.caption).foregroundStyle(.secondary)
                .frame(width: 14).padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(text).font(.caption2.weight(.semibold)).accessibilityLabel(spoken)
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func format(_ s: Double) -> String {
        s < 10 ? String(format: "%.1f s", s) : "\(Int(s.rounded())) s"
    }

    /// The same time as VoiceOver says it: "seconds" in words, not "s" (VoiceOver walk, 2026-12-18).
    static func spoken(_ s: Double) -> String {
        s < 10 ? String(format: "%.1f seconds", s) : "\(Int(s.rounded())) seconds"
    }
}

/// What the Developer Tray shows of this model, row by row (Hal's Five Maxims scorecard, Hal4
/// ModelLibraryView, for the look: icon spanning two lines, the name and its word on the first, the
/// caption under it). "Shows" or "Not shown", never pass and fail: a model that keeps its workings
/// inside hasn't failed anything (Mark, 2026-11-14).
struct TrayScorecardView: View {
    let model: CameraModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("In the Developer Tray", systemImage: "rectangle.stack")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(TrayFeature.allCases.filter { $0.forEye == (model.job == .seeing) }, id: \.self) { f in
                row(f, shows: model.trayShows.contains(f))
            }
        }
    }

    private func row(_ f: TrayFeature, shows: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: shows ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(shows ? Color.green : Color.secondary)
                .font(.caption)
                .frame(width: 14)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline) {
                    Text(f.name).font(.caption2.weight(.semibold))
                        .foregroundStyle(shows ? Color.primary : Color.secondary)
                    Spacer()
                    Text(shows ? "Shows" : "Not shown").font(.caption2)
                        .foregroundStyle(shows ? Color.green : Color.secondary)
                }
                Text(f.caption(for: model)).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// ==== LEGO END: 25 ModelLibraryView (The Model Library) ====
