import AppKit
import Foundation

struct AppleNotesPreferences {
    enum Mode: String { case off, manual, automatic }
    let defaults: UserDefaults
    let domain: String
    private let key = "appleNotesIntegrationMode"

    @MainActor static let app = AppleNotesPreferences(defaults: .standard,
        domain: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)

    // Only the saved choice counts. Neither an old mirror, appleNotesAutoSync nor a launch argument grants access.
    var mode: Mode {
        get {
            guard let value = defaults.persistentDomain(forName: domain)?[key] as? String else { return .off }
            return Mode(rawValue: value) ?? .off
        }
        nonmutating set { defaults.set(newValue.rawValue, forKey: key) }
    }

    func requireEnabled() throws {
        guard mode != .off else {
            throw NotesError.message("Apple Notes integration is off. Enable it in Samsung Cloud Notes → Settings first.")
        }
    }
}

/// Automatic Apple Notes sync (1.2.0-beta.8), active once Sync with Apple Notes has set up the mirror.
/// - Edits made in Notes are read from its database while it runs (read-only, no relaunch), shown here
///   as a local draft and saved to Samsung Cloud after a minute without changes.
/// - Samsung changes (other devices, or saves here) are written into Notes as soon as Notes has been
///   quiet for a few seconds. Writing needs Notes closed for a moment; it comes back behind the current
///   app, or in front if it was.
/// - Typing a note here closes Notes, so a note is never edited in two places at once. Notes comes back
///   in the background once that edit is saved and written.
@MainActor final class AppleNotesLive: ObservableObject {
    private let preferences: AppleNotesPreferences
    @Published private var mode: AppleNotesPreferences.Mode
    var enabled: Bool {
        get { mode != .off }
        set { if newValue != enabled { setMode(newValue ? .manual : .off) } }
    }
    var automatic: Bool {
        get { mode == .automatic }
        set { if enabled { setMode(newValue ? .automatic : .manual) } }
    }
    /// Check for Changes Now is running (shown in the menu bar).
    @Published private(set) var checking = false
    private weak var model: NotesModel?
    @Published private var timer: Timer?
    private let hasMirror: () -> Bool
    private let access: AppleNotesAccess
    private var stamp: [Date?] = []
    /// Notes' database last changed (typing there), and whether that change still needs reading.
    private var storeActivity = Date.distantPast
    private var unread = false
    @Published private var running = false
    private var writeWanted: Date?
    private var lastWrite = Date.distantPast, lastBackup = Date.distantPast
    private var pausedUntil = Date.distantPast
    /// A Samsung Cloud refresh can replace the shared status while Apple Notes is still paused.
    @Published private(set) var pauseReason: String?
    /// Apple edits awaiting upload, including the open note. Each entry records the last change seen.
    private var pending: [String: Date] = [:]
    private var closedForEditing = false
    @Published private var quitting = false
    private var lastLocalEdit = Date.distantPast

    init(preferences: AppleNotesPreferences, path: String = AppleNoteStore.defaultPath,
         hasMirror: @escaping () -> Bool = { (try? AppleMirror.load(AppleMirror.url()).folder) != nil }) {
        self.preferences = preferences
        self.mode = preferences.mode
        self.access = AppleNotesAccess(path: path)
        self.hasMirror = hasMirror
    }

    // Finish any active transaction (including restoring Notes) before accepting a change of mode.
    var busy: Bool { running || quitting }

    private func setMode(_ value: AppleNotesPreferences.Mode) {
        guard !busy, mode != value else { return }
        preferences.mode = value
        mode = value
        updateMonitoring()
        // Compare changes made while sync was off, even when neither side changes again.
        if syncing { requestWrite() }
    }

    func attach(_ model: NotesModel) {
        self.model = model
        updateMonitoring()
    }

    private func updateMonitoring() {
        guard let model else { return }
        guard automatic, hasMirror() else {
            guard timer != nil else { return }
            timer?.invalidate()
            timer = nil
            model.onSaved = nil
            model.onCloudChanges = nil
            model.onLocalEdit = nil
            if model.status == pauseReason { model.status = "Automatic sync stopped." }
            if !pending.isEmpty { model.status = "Automatic sync stopped. Unsaved edits remain in local drafts." }
            pending.removeAll()
            writeWanted = nil
            unread = false
            pausedUntil = .distantPast
            pauseReason = nil
            restoreNotesIfNeeded()
            return
        }
        guard timer == nil else { return }
        model.onSaved = { [weak self] _ in self?.requestWrite() }
        model.onCloudChanges = { [weak self] in self?.requestWrite() }
        model.onLocalEdit = { [weak self] in self?.localEdit() }
        do { stamp = try access.modificationDates() }
        catch { pause(error) }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in Task { @MainActor in await self?.tick() } }
    }

    var syncing: Bool { timer != nil }
    private var active: Bool { automatic && syncing && hasMirror() }

    func willAutosave(_ model: NotesModel) -> Bool {
        guard model.dirty, model.editable, let id = model.document?.serverID else { return false }
        return model.canAutosave || pending[id] != nil
    }

    func syncNow() async {
        guard enabled, !busy, let model, !model.busy else { return }
        running = true
        defer { running = false }
        guard let report = await model.syncAppleNotes() else { return }
        pausedUntil = .distantPast
        pauseReason = nil
        updateMonitoring()
        if syncing { show(report) }
        else if let id = model.selection, report.imported.contains(id), let document = model.loaded[id] {
            try? model.present(document)
        }
    }

    private func requestWrite() { if writeWanted == nil { writeWanted = Date() } }

    private func tick() async {
        let now = Date()
        guard let model, !model.account.isEmpty, now >= pausedUntil, active else { return }
        let current: [Date?]
        do { current = try access.modificationDates() }
        catch { pause(error); return }
        if current != stamp { stamp = current; storeActivity = now; unread = true }
        guard !busy, !model.busy, !AppleNotesSync.inProgress else { return }
        // Edits made in Notes: read once it has been quiet for two seconds.
        if unread, now.timeIntervalSince(storeActivity) >= 2 {
            unread = false
            await importPass()
            return
        }
        // Samsung changes: written once Notes has been quiet for five seconds, so it never quits mid-word.
        if let wanted = writeWanted, now.timeIntervalSince(storeActivity) >= 5 || now.timeIntervalSince(wanted) >= 60 {
            await writePass()
            return
        }
        // Keep imported edits on this queue so turning off sync also stops their pending uploads.
        if let id = pending.first(where: { now.timeIntervalSince($0.value) >= TimeInterval(NotesModel.autosaveDelay) })?.key {
            pending[id] = nil
            running = true
            defer { running = false }
            if model.selection == id {
                if model.document?.serverID == id, model.editable, model.restoredDraft != nil, !model.editingHere { await model.save() }
            } else { await model.saveStoredDraft(id) }
            return
        }
        // Notes, closed while a note was typed here, comes back once that edit is saved and written.
        if closedForEditing, !model.dirty, writeWanted == nil, now.timeIntervalSince(lastLocalEdit) >= 5 {
            restoreNotesIfNeeded()
        }
    }

    private func load(_ model: NotesModel) -> (AssetRecord, CloudDocument) async -> Data? {
        { [weak model] asset, document in try? await model?.attachmentData(asset, document: document) }
    }

    /// Reads Notes without closing it: edits made there become drafts here.
    private func importPass() async {
        guard let model, active, !busy else { return }
        running = true; defer { running = false }
        // Text typed here is stored first, so an Apple edit of the same note counts as a conflict, never replaces it.
        model.preserveDraft()
        do {
            let report = try await AppleNotesSync.run(model.appleSyncItems, drafts: model.drafts, writes: false, index: model.appleIndex, load: load(model))
            pauseReason = nil
            show(report)
            // Notes that need writing (a new Samsung note, say) are written soon, but not in a loop.
            if report.pendingWrites > 0, Date().timeIntervalSince(lastWrite) >= 60 { requestWrite() }
        } catch { pause(error) }
    }

    /// Check for Changes Now: reads Samsung Cloud at once and writes what changed into Notes right away, instead of
    /// waiting for the next automatic check and for Notes to be idle.
    func checkNow() async {
        guard let model, !checking, !model.account.isEmpty else { return }
        checking = true; defer { checking = false }
        pausedUntil = .distantPast
        model.status = "Checking Samsung Cloud…"
        // A save or pass already running finishes first (up to half a minute).
        for _ in 0..<150 where model.busy { try? await Task.sleep(nanoseconds: 200_000_000) }
        await model.refresh()
        guard active else { return }
        for _ in 0..<150 where running || AppleNotesSync.inProgress { try? await Task.sleep(nanoseconds: 200_000_000) }
        await writePass(announce: true)
    }

    /// Writes Samsung changes into Notes, closing it only when something must actually be written.
    private func writePass(announce: Bool = false) async {
        guard let model, active, !busy else { return }
        running = true; defer { running = false }
        writeWanted = nil; lastWrite = Date()
        model.preserveDraft()
        let items = model.appleSyncItems, index = model.appleIndex
        do {
            let plan = try await AppleNotesSync.run(items, drafts: model.drafts, writes: false, index: index, load: load(model))
            show(plan)
            guard plan.pendingWrites > 0 else {
                pauseReason = nil
                if announce, plan.imported.isEmpty { model.status = "Up to date with Samsung Cloud · Checked \(Date().formatted(date: .omitted, time: .shortened))" }
                return
            }
            let backup = Date().timeIntervalSince(lastBackup) >= 600
            let report = try await AppleNotesSync.run(items, drafts: model.drafts, reopen: closedForEditing ? .never : .ifRunning,
                                                      backup: backup, index: index, load: load(model))
            if backup { lastBackup = Date() }
            show(report)
            model.status = report.summary
            stamp = try access.modificationDates(); unread = false
            pauseReason = nil
        } catch { pause(error) }
    }

    private func pause(_ error: Error) {
        pausedUntil = Date().addingTimeInterval(300)
        let reason = error as? AppleNotesAccess.Failure == .denied
            ? "Apple Notes access denied. See Samsung Cloud Notes → Settings for folder access."
            : "Apple Notes sync paused. " + error.localizedDescription
        pauseReason = reason
        model?.status = reason
    }

    /// Show imported drafts and queue them only while automatic sync is active.
    private func show(_ report: AppleNotesSync.Report) {
        guard syncing, let model, !report.imported.isEmpty else { return }
        let now = Date()
        for id in report.imported {
            if id == model.selection, !model.editingHere, let document = model.loaded[id] { try? model.present(document) }
            pending[id] = now
        }
        let names = report.imported.compactMap { id in model.notes.first { $0.id == id }?.title }.joined(separator: ", ")
        model.status = "Edited in Apple Notes: \(names) · saves to Samsung Cloud after a minute without changes"
    }

    /// Typing a note here closes Notes (it saves its own edits as it quits); they are read right after.
    private func localEdit() {
        if let id = model?.document?.serverID { pending[id] = nil }
        lastLocalEdit = Date()
        guard !busy, Date() >= pausedUntil, active, !AppleNotesSync.notesRunning.isEmpty else { return }
        do { try access.checkDatabase(writing: true) }
        catch { pause(error); return }
        quitting = true; closedForEditing = true
        Task {
            try? await AppleNotesSync.quitNotes()
            quitting = false
            storeActivity = .distantPast; unread = true
        }
    }

    func restoreNotesIfNeeded() {
        guard closedForEditing else { return }
        closedForEditing = false
        if AppleNotesSync.notesRunning.isEmpty { AppleNotesSync.openNotes(activate: false) }
    }
}

extension AppleNotesLive {
    /// Exercise consent, monitoring and pending imports without an account or a Notes store.
    static func selfTest() async throws {
        let domain = "local.samsung-cloud-notes.opt-in-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        let preferences = AppleNotesPreferences(defaults: defaults, domain: domain)
        guard preferences.mode == .off else { throw NotesError.message("Apple Notes enabled on a fresh install.") }
        defaults.set(true, forKey: "appleNotesAutoSync")
        var mirror = true, probes = 0
        let live = AppleNotesLive(preferences: preferences, path: root.appendingPathComponent("missing.sqlite").path) {
            probes += 1
            return mirror
        }
        let model = NotesModel(drafts: NoteDraftStore(root: root))
        model.account = "fixture"
        live.attach(model)
        defer { live.enabled = false }
        live.automatic = true
        await live.checkNow()
        guard !live.enabled, !live.syncing, live.stamp.isEmpty, probes == 0, model.onLocalEdit == nil,
              model.onCloudChanges == nil, model.onSaved == nil, (try? preferences.requireEnabled()) == nil else {
            throw NotesError.message("A legacy preference or cloud check enabled Apple Notes.")
        }
        live.enabled = true
        try preferences.requireEnabled()
        guard preferences.mode == .manual, !live.syncing, probes == 0 else { throw NotesError.message("Opt-in started monitoring.") }
        mirror = false
        live.automatic = true
        guard !live.syncing, probes == 1, live.stamp.isEmpty else { throw NotesError.message("Monitoring started before setup.") }
        mirror = true
        live.updateMonitoring()
        guard preferences.mode == .automatic, live.syncing, model.onLocalEdit != nil, model.onCloudChanges != nil,
              model.onSaved != nil else { throw NotesError.message("Automatic sync did not attach after setup.") }

        let rich = try RichText.parse(RichTextSelfTest.encoded, orderData: RichTextSelfTest.order)
        let doc = try AppleNotesSelfTest.document("fixture", body: rich)
        model.selection = doc.serverID
        try model.present(doc)
        let draft = NoteDraft(title: doc.title, body: "Imported text", commit: doc.commit)
        try model.drafts.write(draft, id: doc.serverID)
        live.show(AppleNotesSync.Report(imported: [doc.serverID, "closed"]))
        model.onCloudChanges?()
        guard !model.canAutosave, live.willAutosave(model), live.pending.count == 2, live.writeWanted != nil else {
            throw NotesError.message("Automatic sync did not queue imported drafts or cloud changes.")
        }
        live.pause(AppleNotesAccess.Failure.denied)
        model.status = "Samsung Cloud updated"
        guard live.pauseReason?.contains("folder access") == true else {
            throw NotesError.message("A Samsung Cloud update hid the Apple Notes permission error.")
        }
        live.enabled = false
        guard preferences.mode == .off, !live.syncing, live.pauseReason == nil, model.onSaved == nil, model.onLocalEdit == nil, model.onCloudChanges == nil,
              live.pending.isEmpty, live.writeWanted == nil, !live.willAutosave(model), try model.drafts.read(doc.serverID) == draft else {
            throw NotesError.message("Disabling sync left automatic work pending or removed a draft.")
        }
        model.body += " edited here"
        guard live.willAutosave(model) else { throw NotesError.message("Disabling sync suppressed local edits.") }
        model.scheduleDraft()
        model.body = draft.body
        model.scheduleDraft()
        guard !model.canAutosave else { throw NotesError.message("Reverting an edit allowed an untouched import to upload.") }
        live.enabled = true
        guard !live.automatic, !live.syncing else { throw NotesError.message("Re-enabling restored automatic sync.") }
        live.automatic = true
        guard live.syncing, live.writeWanted != nil, live.pending.isEmpty else {
            throw NotesError.message("Resuming sync failed to check an existing mirror or revived a cancelled upload.")
        }
        live.automatic = false
        guard live.enabled, !live.syncing, model.onLocalEdit == nil else { throw NotesError.message("Manual mode kept monitoring.") }
        print("Apple Notes opt-in, manual mode, automatic setup and cancellation checks passed.")
    }
}
