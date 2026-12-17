// © 2026 High Gain Design. All rights reserved.

import SwiftUI
import HiDockKit
import HiDockKitUSB

// MARK: - Sidebar & Detail Tab

enum SidebarSelection: Hashable {
    case allRecordings
    case folder(String)
    case device
}

enum DetailTab: String, CaseIterable {
    case info = "Info"
    case transcript = "Transcript"
    case summary = "Summary"
}

enum TranscriptStatus {
    case none
    case inProgress
    case done
    case failed
}

/// Thin coordinator that owns sub-state objects and handles cross-cutting actions.
@Observable
@MainActor
final class AppState {
    // var (not let) because SwiftUI @Bindable needs mutable keypaths through sub-objects
    var library: LibraryState
    var device: DeviceState
    var playback: PlaybackState
    var transcription: TranscriptionState
    let templateEditor = TemplateEditingState()
    var summarization: SummarizationState
    var templateStore: TemplateStore
    var sharedLibrary: SharedLibraryState

    var selectedView: SidebarSelection = .allRecordings
    /// Only explicit sidebar/menu navigation clears the recording selection.
    /// Catalog-driven folder/path changes retain the selected identities.
    func selectSidebar(_ view: SidebarSelection) {
        guard view != selectedView else { return }
        library.selectedRecordings.removeAll(); library.selectedRecording = nil
        if case .folder(let name) = view { library.selectedFolder = name }
        else { library.selectedFolder = nil }
        selectedView = view
    }
    let summaryConnection = SummaryConnection()
    var settingsTab = "general"
    var selectedDetailTab: DetailTab = .info
    var triggerRename: Bool = false
    var triggerCustomPrompt: Bool = false
    var triggerMerge: Bool = false
    var mergeFilenames: [String] = []
    struct MergeRequest {
        fileprivate let id: UUID
        fileprivate let library: LibraryState
        fileprivate let coordinator: SharedLibraryCoordinator?
        fileprivate let filenames: [String]
        fileprivate let references: [String: SharedRecordingReference]
    }
    private var mergeSelection: MergeRequest?
    private var completedMergeRequest: MergeRequest?
    var showMergeDeletePrompt: Bool = false
    var showMigrationPrompt: Bool = false
    var syncProgress: Double? = nil  // 0.0–1.0 during sync, nil when idle
    var errorMessage: String?
    var statusMessage: String = "No device connected"

    // Settings (persisted to UserDefaults)
    var autoDeleteAfterDownload: Bool = false {
        didSet { UserDefaults.standard.set(autoDeleteAfterDownload, forKey: "autoDeleteAfterDownload") }
    }
    var autoSyncClock: Bool = true {
        didSet { UserDefaults.standard.set(autoSyncClock, forKey: "autoSyncClock") }
    }

    private let monitor = USBDeviceMonitor()
    private(set) var attachedDevices: [USBDeviceMonitor.USBDevice] = []
    private(set) var activeDeviceID: USBDeviceMonitor.USBDevice.ID?
    private var connectionTask: Task<Void, Never>?
    private var monitoring = false
    private let makeTransport: (USBDeviceMonitor.USBDevice) -> any DeviceTransport
    var isConnecting: Bool { activeDeviceID != nil && connectionTask != nil }
    private var pollingTask: Task<Void, Never>?
    private(set) var playbackTranscriptTask: Task<Void, Never>?
    private var playbackTranscriptRequestID = UUID()
    private var libraryRefreshRequest = UUID()
    private var librarySetupRequest = UUID()

    init(baseDirectory: URL? = nil,
         makeTransport: @escaping (USBDeviceMonitor.USBDevice) -> any DeviceTransport = { USBConnection(device: $0) },
         sharedIdentity: @escaping @Sendable () async throws -> SharedLibraryWriterIdentity = { try await SharedWriterIdentityFactory().load() },
         sharedWitnessDirectory: URL? = nil,
         sharedTrash: @escaping @Sendable (URL) throws -> Void = { try SharedLibraryMaterializer.moveToTrash($0) }) {
        self.makeTransport = makeTransport
        self.sharedLibrary = SharedLibraryState(identity: sharedIdentity, witnessDirectory: sharedWitnessDirectory, trash: sharedTrash)
        let defaults = UserDefaults.standard

        // One-time migration: determine storage mode for pre-iCloud installs
        let mode: StorageMode
        if let stored = defaults.string(forKey: "storageMode"),
           let parsed = StorageMode(rawValue: stored) {
            mode = parsed
        } else {
            // First launch after iCloud update — migrate
            let migrated = StorageLocationResolver.migratedMode(from: defaults)
            defaults.set(migrated.rawValue, forKey: "storageMode")
            mode = migrated

            // Show migration prompt if switching to iCloud but local recordings exist
            if migrated == .icloud && StorageLocationResolver.hasLocalRecordings {
                showMigrationPrompt = true
            }
        }

        // Resolve custom URL from security-scoped bookmark if available
        let customURL: URL?
        if mode == .custom, let bookmarkData = defaults.data(forKey: "libraryLocationBookmark") {
            var isStale = false
            if let resolved = try? URL(resolvingBookmarkData: bookmarkData, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) {
                _ = resolved.startAccessingSecurityScopedResource()
                customURL = resolved
                // Refresh bookmark if stale
                if isStale, let fresh = try? resolved.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                    defaults.set(fresh, forKey: "libraryLocationBookmark")
                }
            } else {
                customURL = defaults.url(forKey: "libraryLocation")
            }
        } else {
            customURL = defaults.url(forKey: "libraryLocation")
        }
        let baseDir = baseDirectory ?? StorageLocationResolver.resolve(mode: mode, customURL: customURL)

        let store = RecordingStore(baseDirectory: baseDir)
        let transcriptStore = TranscriptStore(baseDirectory: store.baseDirectory)

        self.library = LibraryState(store: store, transcriptStore: transcriptStore)
        self.device = DeviceState()
        self.playback = PlaybackState()
        self.transcription = TranscriptionState(transcriptStore: transcriptStore)
        let summaryStore = SummaryStore(baseDirectory: store.baseDirectory)
        self.summarization = SummarizationState(summaryStore: summaryStore)
        self.templateStore = TemplateStore(baseDirectory: store.baseDirectory)

        self.autoDeleteAfterDownload = defaults.bool(forKey: "autoDeleteAfterDownload")
        self.autoSyncClock = defaults.object(forKey: "autoSyncClock") as? Bool ?? true
    }

    private func requireWritableLibrary() -> Bool {
        if sharedLibrary.phase == .ready { return true }
        if sharedLibrary.phase == .legacy,
           !FileManager.default.fileExists(atPath: library.store.baseDirectory.appendingPathComponent(".docktape").path) { return true }
        if sharedLibrary.hasInterruptedSetup {
            errorMessage = "Shared library setup was interrupted. Finish enabling it in Settings on this Mac."
        } else {
            errorMessage = sharedLibrary.phase == .readOnly
                ? "This library is read-only. Join it in Settings and wait for the other Macs to connect."
                : "Wait for shared library setup to finish, or retry it in Settings."
        }
        return false
    }

    func enableSharedLibrary(for requestedLibrary: LibraryState? = nil) async -> Bool {
        let requestedLibrary = requestedLibrary ?? library
        guard library === requestedLibrary else { return false }
        guard !device.isDeviceBusy, !transcription.isTranscribing, !summarization.isSummarizing, !sharedLibrary.isBusy else {
            errorMessage = "Wait for the current operation to finish before enabling a shared library."
            return false
        }
        let root = requestedLibrary.store.baseDirectory.standardizedFileURL.resolvingSymlinksInPath()
        var currentLibrary = requestedLibrary
        var enabledCoordinator: SharedLibraryCoordinator?
        func stillBound() -> Bool {
            !Task.isCancelled && library === currentLibrary && sharedLibrary.root == root &&
                (enabledCoordinator == nil || sharedLibrary.coordinator === enabledCoordinator)
        }
        do {
            let coordinator = try await sharedLibrary.connect(root: root, enable: true)
            guard stillBound() else { return false }
            enabledCoordinator = coordinator
            if let coordinator {
                attachSharedStores(coordinator)
                currentLibrary = library
            }
            try await setup()
            guard stillBound() else { return false }
            if let coordinator { _ = try await coordinator.projectOutputs() }
            guard stillBound() else { return false }
            return true
        } catch {
            guard stillBound(), !(error is CancellationError) else { return false }
            errorMessage = "Shared library setup failed: \(error.localizedDescription)"
            return false
        }
    }

    private func attachSharedStores(_ coordinator: SharedLibraryCoordinator) {
        playback.stop()
        playback.acquireLease = { filename, url, reference in
            let expected = coordinator.root.appendingPathComponent(filename).standardizedFileURL.resolvingSymlinksInPath()
            guard url.standardizedFileURL.resolvingSymlinksInPath() == expected else { throw SharedLibraryCoordinatorError.differentBinding }
            let view = try await coordinator.recording(at: filename, reference: reference)
            let token = try await coordinator.pinJob(.init(id: view.state.id, kind: .recording))
            return .init(validate: { try await coordinator.validateJob(token) }, release: { await coordinator.finishJob(token) })
        }
        let previous = library
        previous.cancelMetadataLoad()
        let store = RecordingStore(baseDirectory: coordinator.root, shared: SharedRecordingMetadataAdapter(coordinator: coordinator))
        let transcripts = TranscriptStore(baseDirectory: coordinator.root, shared: SharedSidecarAdapter(coordinator: coordinator))
        library = LibraryState(store: store, transcriptStore: transcripts, sharedCoordinator: coordinator)
        // Carry the captured selection identities across a same-root store
        // attachment; a later catalog must not reinterpret them by filename.
        library.recordings = previous.recordings
        library.selectedFolder = previous.selectedFolder
        library.selectedRecording = previous.selectedRecording
        library.selectedRecordings = previous.selectedRecordings
        transcription = TranscriptionState(transcriptStore: transcripts, recordingStore: store, shared: coordinator)
        summarization = SummarizationState(summaryStore: SummaryStore(baseDirectory: coordinator.root, shared: SharedSidecarAdapter(coordinator: coordinator)), shared: coordinator)
        let currentLibrary = library, currentTranscription = transcription, currentSummary = summarization
        library.onCatalogChange = { [weak self, weak currentLibrary] moves, complete in
            guard let self, let currentLibrary, self.library === currentLibrary,
                  self.sharedLibrary.coordinator === coordinator,
                  case .folder(let previous) = self.selectedView else { return }
            let folder = moves[previous] ?? previous
            let movedOutside = currentLibrary.selectedRecordings.contains { !$0.hasPrefix(folder + "/") }
            if movedOutside || (complete && !currentLibrary.folders.contains(folder)) {
                currentLibrary.selectedFolder = nil
                self.selectedView = .allRecordings
            } else if folder != previous {
                currentLibrary.selectedFolder = folder
                self.selectedView = .folder(folder)
            }
        }
        library.onSharedContent = { [weak self, weak currentLibrary] in
            guard let self, let currentLibrary, self.library === currentLibrary,
                  self.sharedLibrary.coordinator === coordinator else { return }
            try? await currentSummary.summaryStore.loadAll(from: currentLibrary.store)
            let transcribed = await currentTranscription.transcriptStore.allTranscribedFilenames()
            let summarized = await currentSummary.summaryStore.allSummarizedFilenames()
            guard self.library === currentLibrary, self.sharedLibrary.coordinator === coordinator else { return }
            var statuses = Dictionary(uniqueKeysWithValues: transcribed.map { ($0, TranscriptStatus.done) })
            for (file, status) in currentTranscription.statuses where status == .inProgress { statuses[file] = .inProgress }
            currentTranscription.statuses = statuses
            currentSummary.hasSummary = Set(summarized)
        }
        templateStore = TemplateStore(baseDirectory: coordinator.root, shared: SharedTemplateAdapter(coordinator: coordinator))
        if let manager = device.deviceManager { device.syncEngine = SyncEngine(deviceManager: manager, store: store) }
    }

    func setup() async throws {
        let request = UUID(); librarySetupRequest = request
        let requestedLibrary = library
        let coordinator: SharedLibraryCoordinator?
        do { coordinator = try await sharedLibrary.connect(root: requestedLibrary.store.baseDirectory) }
        catch {
            guard librarySetupRequest == request, library === requestedLibrary else { return }
            throw error
        }
        guard librarySetupRequest == request, library === requestedLibrary else { return }
        if let coordinator, requestedLibrary.sharedCoordinator !== coordinator { attachSharedStores(coordinator) }
        let currentLibrary = library, currentTranscription = transcription, currentSummary = summarization
        let currentTemplates = templateStore, bound = sharedLibrary.coordinator
        func stillBound() -> Bool { !Task.isCancelled && librarySetupRequest == request && library === currentLibrary && sharedLibrary.coordinator === bound }

        do {
            // Legacy physical hints stay cheap; shared content presence arrives
            // with the progressively validated recording catalog below.
            if bound == nil {
                try await currentLibrary.transcriptStore.loadAll()
                try await currentSummary.summaryStore.loadAll()
                guard stillBound() else { return }
                let transcribedFiles = await currentTranscription.transcriptStore.allTranscribedFilenames()
                let summarizedFiles = await currentSummary.summaryStore.allSummarizedFilenames()
                guard stillBound() else { return }
                for filename in transcribedFiles where currentTranscription.statuses[filename] == nil {
                    currentTranscription.statuses[filename] = .done
                }
                currentSummary.hasSummary = Set(summarizedFiles)
            }
            try await currentLibrary.setup()
            guard stillBound() else { return }
            if bound != nil {
                try await currentLibrary.transcriptStore.loadAll(from: currentLibrary.store)
                try await currentSummary.summaryStore.loadAll(from: currentLibrary.store)
            }
            guard stillBound() else { return }
            try await currentTemplates.load()
            guard stillBound() else { return }
            if bound != nil { sharedLibrary.revision &+= 1 }
            if bound == nil { try await currentTemplates.migrateFromUserDefaults(.standard) }
            guard stillBound() else { return }
            try await sharedLibrary.listen { [weak self] in await self?.refreshAll(refreshShared: false, monitored: true) }
        } catch {
            guard stillBound() else { return }
            currentLibrary.refreshError = error.localizedDescription
            throw error
        }
    }

    @discardableResult
    func retryLibraryLoad() async -> Bool {
        let root = library.store.baseDirectory.standardizedFileURL.resolvingSymlinksInPath()
        func stillRoot() -> Bool { library.store.baseDirectory.standardizedFileURL.resolvingSymlinksInPath() == root }
        do {
            try await setup()
            guard stillRoot(), library.metadataLoadState == .idle, library.refreshError == nil, !sharedLibrary.isBusy else { return false }
            statusMessage = "Library loaded."
            return true
        } catch {
            guard stillRoot(), !Task.isCancelled else { return false }
            library.refreshError = error.localizedDescription
            return false
        }
    }

    /// Refresh library, transcript statuses, and summary statuses from disk.
    /// Called on app activate to pick up external filesystem changes.
    func refreshAll(refreshShared: Bool = true, monitored: Bool = false, beforePublication: @escaping @MainActor () async throws -> Void = {}) async {
        guard !Task.isCancelled else { return }
        // File-watcher work must not cancel the complete catalog refresh an
        // interactive action is awaiting. Debounced watchers remain cancellable
        // and use the current binding only after the active load has finished.
        let waitingLibrary = library
        if monitored {
            while waitingLibrary.isLoadingMetadata {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                guard library === waitingLibrary else { return }
            }
            guard waitingLibrary.metadataLoadState != .stopped else { return }
        }
        guard !Task.isCancelled, library === waitingLibrary else { return }
        let request = UUID(); libraryRefreshRequest = request
        let currentLibrary = library, currentTranscription = transcription, currentSummary = summarization
        let currentTemplates = templateStore, bound = sharedLibrary.coordinator
        func stillBound() -> Bool { !Task.isCancelled && libraryRefreshRequest == request && library === currentLibrary && sharedLibrary.coordinator === bound }
        func report(_ error: Error) {
            guard stillBound() else { return }
            switch error {
            case SharedProjectionWriteError.untracked:
                sharedLibrary.message = "A file changed outside DockTape. Open Shared Library Review → External Files to compare and recover it."
            case SharedProjectionWriteError.stale:
                sharedLibrary.message = "The library changed while refreshing. Refresh again after sync settles."
            default: sharedLibrary.message = error.localizedDescription
            }
        }
        let completed = await currentLibrary.refresh(afterMetadata: { [self] in
            guard stillBound(), let bound else { return }
            do {
                if refreshShared { try await bound.refresh() }
                guard stillBound() else { return }
                try await sharedLibrary.refreshStatus()
                guard stillBound() else { return }
                try await currentTemplates.load()
                guard stillBound() else { return }
                if sharedLibrary.phase == .ready {
                    try await beforePublication()
                    guard stillBound() else { return }
                    _ = try await bound.projectOutputs()
                }
                guard stillBound() else { return }
                sharedLibrary.message = nil
            } catch { report(error) }
        }, onFailure: { report($0) })
        guard completed else { return }
        guard stillBound() else { return }
        if bound != nil { sharedLibrary.revision &+= 1 }
        try? await currentTranscription.transcriptStore.loadAll(from: currentLibrary.store)
        try? await currentSummary.summaryStore.loadAll(from: currentLibrary.store)
        guard stillBound() else { return }
        let transcribedFiles = await currentTranscription.transcriptStore.allTranscribedFilenames()
        guard stillBound() else { return }
        var newStatuses: [String: TranscriptStatus] = [:]
        for filename in transcribedFiles { newStatuses[filename] = .done }
        for (file, status) in currentTranscription.statuses where status == .inProgress { newStatuses[file] = .inProgress }
        currentTranscription.statuses = newStatuses
        let summarizedFiles = await currentSummary.summaryStore.allSummarizedFilenames()
        guard stillBound() else { return }
        currentSummary.hasSummary = Set(summarizedFiles)
    }

    /// Switch storage location and re-initialize all stores.
    /// Does NOT move files — the user manages that via Finder.
    @discardableResult
    func switchStorageLocation(to mode: StorageMode, customURL: URL? = nil) async -> Bool {
        guard !device.isDeviceBusy, !transcription.isTranscribing, !summarization.isSummarizing, !sharedLibrary.isBusy else {
            errorMessage = "Wait for the current operation to finish before changing storage."
            return false
        }
        // Cancel old sheets/prompts before the first suspension in switching.
        // Already dispatched work retains its own stores, but cannot issue the
        // next original deletion or update a newly selected library.
        invalidateMergePresentation()
        librarySetupRequest = UUID()
        library.cancelMetadataLoad()
        // A pending cloud playback request belongs to the old library.
        playbackTranscriptRequestID = UUID()
        playbackTranscriptTask?.cancel()
        playbackTranscriptTask = nil
        playback.stop()
        playback.acquireLease = nil
        let defaults = UserDefaults.standard
        defaults.set(mode.rawValue, forKey: "storageMode")

        if mode == .custom, let url = customURL {
            defaults.set(url, forKey: "libraryLocation")
            if let bookmark = try? url.bookmarkData(options: .withSecurityScope,
                                                   includingResourceValuesForKeys: nil, relativeTo: nil) {
                defaults.set(bookmark, forKey: "libraryLocationBookmark")
            } else {
                defaults.removeObject(forKey: "libraryLocationBookmark")
            }
        }

        let baseDir = StorageLocationResolver.resolve(mode: mode, customURL: customURL)

        await sharedLibrary.close()
        let store = RecordingStore(baseDirectory: baseDir)
        let transcriptStore = TranscriptStore(baseDirectory: store.baseDirectory)

        self.library = LibraryState(store: store, transcriptStore: transcriptStore)
        self.transcription = TranscriptionState(transcriptStore: transcriptStore)
        let summaryStore = SummaryStore(baseDirectory: store.baseDirectory)
        self.summarization = SummarizationState(summaryStore: summaryStore)
        self.templateStore = TemplateStore(baseDirectory: store.baseDirectory)
        if let manager = device.deviceManager {
            device.syncEngine = SyncEngine(deviceManager: manager, store: store)
        }

        do {
            try await setup()
            return true
        } catch {
            errorMessage = "Failed to load library: \(error.localizedDescription)"
            return false
        }
    }

    /// Whether iCloud was requested but is currently unavailable.
    var isICloudUnavailable: Bool {
        let mode = UserDefaults.standard.string(forKey: "storageMode")
        return mode == "icloud" && !StorageLocationResolver.isICloudAvailable
    }

    // MARK: - Cross-cutting actions

    func isDownloaded(_ file: FileEntry, on session: DeviceState) -> Bool {
        guard let source = session.importSourceID else { return false }
        return library.importedFilenamesBySource[source]?.contains(file.filename) == true
    }

    func downloadFile(_ file: FileEntry, on expected: DeviceState? = nil) async {
        let session = expected ?? device
        guard device === session else { return }
        guard requireWritableLibrary() else { return }
        do {
            let wasImported = isDownloaded(file, on: session)
            let importDirectory = library.store.baseDirectory
            statusMessage = "Checking \(file.filename)…"
            let changed = try await session.downloadFile(file)
            guard device === session else { return }
            if let changed, library.store.baseDirectory == importDirectory,
               playback.playingFile == changed.filename {
                playback.stop()
            }
            await library.refresh()
            guard device === session else { return }
            if changed == nil {
                statusMessage = "Already imported — audio matches \(file.filename)"
            } else if wasImported {
                statusMessage = "Re-imported \(file.filename). Review its transcript and summary."
            } else {
                statusMessage = "Imported \(file.filename)"
            }
        } catch {
            guard device === session else { return }
            errorMessage = "Import failed: \(error.localizedDescription)"
        }
    }

    func syncAll(on expected: DeviceState? = nil) async {
        let session = expected ?? device
        guard device === session else { return }
        guard requireWritableLibrary() else { return }
        let importDirectory = library.store.baseDirectory
        syncProgress = 0
        do {
            let result = try await session.syncAll(
                deleteAfterDownload: autoDeleteAfterDownload
            ) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard self?.device === session, session.isSyncing else { return }
                    self?.statusMessage = "Importing \(progress.currentFile) (\(progress.fileIndex + 1)/\(progress.totalFiles))..."
                    self?.syncProgress = progress.overallFraction
                }
            }
            guard device === session else { return }
            syncProgress = nil
            if library.store.baseDirectory == importDirectory, let filename = playback.playingFile,
               result.downloaded.contains(where: { $0.filename == filename }) {
                playback.stop()
            }
            await library.refresh()

            guard device === session else { return }
            if result.downloaded.isEmpty && result.failed.isEmpty {
                statusMessage = "Already up to date"
            } else {
                var msg = "Imported \(result.downloaded.count) recording(s)"
                if !result.reimported.isEmpty { msg += ", \(result.reimported.count) repaired; review their transcripts and summaries" }
                if !result.failed.isEmpty { msg += ", \(result.failed.count) failed" }
                statusMessage = msg
                if !result.failed.isEmpty {
                    let details = result.failed.prefix(5).map { "\($0.0): \($0.1)" }.joined(separator: "\n")
                    let remaining = result.failed.count > 5 ? "\nAnd \(result.failed.count - 5) more file(s)." : ""
                    errorMessage = "Import All finished with \(result.failed.count) error(s).\n\n" + details + remaining
                }
            }
        } catch {
            guard device === session else { return }
            syncProgress = nil
            errorMessage = "Sync failed: \(error.localizedDescription)"
            statusMessage = "Sync failed"
        }
    }

    func deleteLocalRecording(_ rec: RecordingMetadata) async {
        await deleteLocalRecording(selection: library.recordingSelection(rec))
    }

    func deleteLocalRecordings(selections: [RecordingSelection]) async {
        let captured = library, coordinator = sharedLibrary.coordinator
        guard selections.allSatisfy({ $0.libraryBinding == captured.binding }) else {
            errorMessage = "The library changed. Select the recordings again."; return
        }
        for selection in selections {
            guard library === captured, sharedLibrary.coordinator === coordinator else { return }
            await deleteLocalRecording(selection: selection)
        }
        guard library === captured, sharedLibrary.coordinator === coordinator else { return }
        captured.selectedRecordings.removeAll()
    }

    func deleteLocalRecording(selection: RecordingSelection) async {
        guard selection.libraryBinding == library.binding else {
            errorMessage = "The library changed. Select the recording again."; return
        }
        guard requireWritableLibrary() else { return }
        let currentLibrary = library, currentSummary = summarization
        let coordinator = currentLibrary.sharedCoordinator
        func stillBound() -> Bool { library === currentLibrary && sharedLibrary.coordinator === coordinator }
        do {
            let filename: String
            if let coordinator {
                guard let reference = selection.reference else { throw SharedLibraryCoordinatorError.staleJob }
                filename = try await coordinator.resolve(reference)
            } else {
                guard selection.reference == nil else { throw SharedLibraryCoordinatorError.differentBinding }
                filename = selection.filename
            }
            guard stillBound() else { return }
            if playback.playingFile == filename { playback.stop() }
            let outcome = try await currentLibrary.deleteRecording(selection: selection)
            guard stillBound() else { return }
            if let outcome {
                currentSummary.hasSummary.remove(outcome.filename)
                if outcome.result == .complete {
                    statusMessage = "Deleted \(outcome.filename)"
                    if let message = outcome.projectionError { statusMessage += ". Library files need attention: " + message }
                } else {
                    statusMessage = "Deletion is pending. Open Shared Library Review → Pending Files to finish cleanup."
                    sharedLibrary.reviewTab = .pendingFiles
                    sharedLibrary.showsReview = true
                }
            } else {
                try? await currentSummary.summaryStore.delete(for: filename)
                guard stillBound() else { return }
                currentSummary.hasSummary.remove(filename)
                statusMessage = "Deleted \(filename)"
            }
        } catch {
            if stillBound() { errorMessage = "Delete failed: \(error.localizedDescription)" }
        }
    }

    func deleteFromDevice(_ file: FileEntry, on expected: DeviceState? = nil) async {
        let session = expected ?? device
        guard device === session else { return }
        do {
            try await session.deleteFromDevice(file)
            guard device === session else { return }
            statusMessage = "Deleted \(file.filename) from device"
        } catch {
            guard device === session else { return }
            errorMessage = "Delete failed: \(error.localizedDescription)"
        }
    }

    func playRecording(_ rec: RecordingMetadata) {
        let url = library.store.baseDirectory.appendingPathComponent(rec.filename)
        playback.play(file: rec.filename, url: url, reference: rec.reference)
        playbackTranscriptRequestID = UUID()
        let request = playbackTranscriptRequestID
        playbackTranscriptTask?.cancel()
        playbackTranscriptTask = Task { [weak self] in
            await self?.refreshPlaybackTranscript(for: rec.filename, requestID: request)
        }
    }

    private func refreshPlaybackTranscript(for filename: String, requestID: UUID? = nil) async {
        let request = requestID ?? playbackTranscriptRequestID
        let readingLibrary = library
        let reference = playback.playingFile == filename ? playback.requestedReference : nil
        let transcript = await readingLibrary.transcript(for: filename, reference: reference)
        guard library === readingLibrary, playbackTranscriptRequestID == request else { return }
        playback.setSegmentTimestamps(
            transcript?.segments.map { (start: $0.startTime, end: $0.endTime) } ?? [],
            for: filename
        )
    }

    func transcribeRecordings(_ recs: [RecordingMetadata]) async {
        guard requireWritableLibrary() else { return }
        let recsToSummarize = recs
        await transcription.transcribe(
            recordings: recs,
            baseDirectory: library.store.baseDirectory,
            onStatusMessage: { [weak self] msg in self?.statusMessage = msg },
            onError: { [weak self] msg in self?.errorMessage = msg },
            onComplete: { [weak self] in
                await self?.library.refresh()
                if let self, let filename = self.playback.playingFile {
                    await self.refreshPlaybackTranscript(for: filename)
                }
                if let self,
                   UserDefaults.standard.bool(forKey: "autoSummarize") {
                    self.autoSummarizeRecordings(recsToSummarize)
                }
            }
        )
    }

    func summarizeRecordings(
        _ recs: [RecordingMetadata],
        template: Template,
        customPrompt: String? = nil,
        provider: any LLMProvider,
        model: String
    ) {
        guard requireWritableLibrary() else { return }
        summarization.summarize(
            recordings: recs,
            template: template,
            customPrompt: customPrompt,
            provider: provider,
            model: model,
            transcriptStore: transcription.transcriptStore,
            onError: { [weak self] msg in self?.errorMessage = msg },
            onComplete: {}
        )
    }

    /// Create an LLM provider from current Settings.
    private func makeSettingsProvider() -> (provider: any LLMProvider, model: String)? {
        let config = AIProviderConfig.fromUserDefaults()
        guard let provider = config.makeProvider() else { return nil }
        return (provider, config.model)
    }

    /// Summarize with the default template for the recording's mode.
    /// Auto-transcribes first if needed.
    func contextMenuSummarize(_ rec: RecordingMetadata) {
        guard makeSettingsProvider() != nil else {
            errorMessage = "No API key configured. Go to Settings > AI to add one."
            return
        }

        Task {
            let template = await templateStore.defaultTemplate(forMode: rec.mode)
            summarizeWithTemplate(rec, template: template)
        }
    }

    /// Summarize with a specific template and optional custom prompt.
    /// Auto-transcribes first if the recording has no transcript.
    func summarizeWithTemplate(_ rec: RecordingMetadata, template: Template, customPrompt: String? = nil) {
        guard requireWritableLibrary() else { return }
        guard let settings = makeSettingsProvider() else {
            errorMessage = "No API key configured. Go to Settings > AI to add one."
            return
        }

        let needsTranscript = (transcription.statuses[rec.filename] ?? .none) != .done

        if needsTranscript {
            // Transcribe first, then summarize on completion
            Task {
                await transcription.transcribe(
                    recordings: [rec],
                    baseDirectory: library.store.baseDirectory,
                    onStatusMessage: { [weak self] msg in self?.statusMessage = msg },
                    onError: { [weak self] msg in self?.errorMessage = msg },
                    onComplete: { [weak self] in
                        await self?.library.refresh()
                        self?.summarizeRecordings([rec], template: template, customPrompt: customPrompt, provider: settings.provider, model: settings.model)
                    }
                )
            }
        } else {
            summarizeRecordings([rec], template: template, customPrompt: customPrompt, provider: settings.provider, model: settings.model)
        }
    }

    /// Auto-summarize recordings using Settings provider/model/template.
    private func autoSummarizeRecordings(_ recs: [RecordingMetadata]) {
        guard let settings = makeSettingsProvider() else { return }

        Task {
            let templateID = UserDefaults.standard.string(forKey: "autoSummarizeTemplate") ?? "meeting"
            for rec in recs {
                let template: Template
                if let stored = await templateStore.template(forID: templateID) {
                    template = stored
                } else {
                    template = await templateStore.defaultTemplate(forMode: rec.mode)
                }
                summarizeRecordings([rec], template: template, provider: settings.provider, model: settings.model)
            }
        }
    }

    func renameRecording(_ rec: RecordingMetadata, to name: String) async {
        await renameRecording(selection: library.recordingSelection(rec), to: name)
    }
    func renameRecording(selection: RecordingSelection, to name: String) async {
        guard selection.libraryBinding == library.binding else { errorMessage = "The library changed. Select the recording again."; return }
        guard requireWritableLibrary() else { return }
        let captured = library, coordinator = sharedLibrary.coordinator
        let originalSelection = captured.selectedRecordings
        do {
            let newFilename = try await captured.renameRecording(selection: selection, to: name)
            guard library === captured, sharedLibrary.coordinator === coordinator else { return }
            try await didRelocateRecording(from: selection.filename, to: newFilename, originalSelection: originalSelection, library: captured)
        } catch {
            guard library === captured, sharedLibrary.coordinator === coordinator else { return }
            errorMessage = "Rename failed: \(error.localizedDescription)"
        }
    }

    func moveRecording(_ rec: RecordingMetadata, toFolder folder: String?) async {
        await moveRecording(selection: library.recordingSelection(rec), toFolder: folder.map { library.folderSelection(named: $0) })
    }
    func moveRecording(selection: RecordingSelection, toFolder folder: FolderSelection?) async {
        guard selection.libraryBinding == library.binding, folder == nil || folder?.libraryBinding == library.binding else {
            errorMessage = "The library changed. Select the recording and folder again."; return
        }
        guard requireWritableLibrary() else { return }
        let captured = library, coordinator = sharedLibrary.coordinator
        let originalSelection = captured.selectedRecordings
        do {
            let newFilename = try await captured.moveRecording(selection: selection, toFolder: folder)
            guard library === captured, sharedLibrary.coordinator === coordinator else { return }
            try await didRelocateRecording(from: selection.filename, to: newFilename, originalSelection: originalSelection, library: captured)
        } catch {
            guard library === captured, sharedLibrary.coordinator === coordinator else { return }
            errorMessage = "Move failed: \(error.localizedDescription)"
        }
    }

    private func showPendingFolder(id: UUID?, purpose: SharedFolderOperationReview.Purpose, requestedName: String? = nil,
                                   library captured: LibraryState, coordinator: SharedLibraryCoordinator?) async -> Bool {
        guard let id, let coordinator, library === captured, sharedLibrary.coordinator === coordinator,
              let review = try? await coordinator.reviewFolderOperation(id: id), review.purpose == purpose,
              requestedName == nil || review.name == requestedName,
              purpose != .delete || review.isDeletionRequest else { return false }
        await refreshAll()
        guard library === captured, sharedLibrary.coordinator === coordinator else { return true }
        errorMessage = nil
        statusMessage = purpose == .delete ? "Folder deletion is saved and pending. Open Shared Library Review → Pending Folders to continue."
            : "Folder change is saved and pending. Open Shared Library Review → Pending Folders to continue."
        sharedLibrary.reviewTab = .pendingFolders; sharedLibrary.showsReview = true
        return true
    }
    func deleteFolder(named name: String) async {
        await deleteFolder(selection: library.folderSelection(named: name))
    }
    func deleteFolder(selection: FolderSelection) async {
        guard selection.libraryBinding == library.binding else { errorMessage = "The library changed. Reload before changing this folder."; return }
        guard requireWritableLibrary() else { return }
        let name = selection.name
        let captured = library, coordinator = sharedLibrary.coordinator
        if let playing = playback.playingFile, playing.hasPrefix(name + "/") { playback.stop() }
        let affected = captured.recordings.filter { $0.filename.hasPrefix(name + "/") }
        let id = selection.reference?.entityID
        do {
            try await captured.deleteFolder(selection: selection)
            guard library === captured, sharedLibrary.coordinator === coordinator else { return }
            if selectedView == .folder(name) { selectedView = .allRecordings }
            for recording in affected { summarization.hasSummary.remove(recording.filename) }
        } catch {
            if await showPendingFolder(id: id, purpose: .delete, library: captured, coordinator: coordinator) { return }
            guard library === captured, sharedLibrary.coordinator === coordinator else { return }
            errorMessage = "Folder delete failed: \(error.localizedDescription)"
        }
    }
    func renameFolder(from oldName: String, to newName: String) async {
        await renameFolder(selection: library.folderSelection(named: oldName), to: newName)
    }
    func renameFolder(selection: FolderSelection, to newName: String) async {
        guard selection.libraryBinding == library.binding else { errorMessage = "The library changed. Reload before changing this folder."; return }
        guard requireWritableLibrary() else { return }
        let oldName = selection.name
        let captured = library, coordinator = sharedLibrary.coordinator
        let affected = captured.recordings.filter { $0.filename.hasPrefix(oldName + "/") }
        let id = selection.reference?.entityID
        do {
            let actualName = try await captured.renameFolder(selection: selection, to: newName)
            guard library === captured, sharedLibrary.coordinator === coordinator else { return }
            if selectedView == .folder(oldName) { selectedView = .folder(actualName) }
            for rec in affected {
                let newFilename = actualName + rec.filename.dropFirst(oldName.count)
                try await didRelocateRecording(from: rec.filename, to: newFilename,
                                                originalSelection: captured.selectedRecordings, library: captured)
            }
        } catch {
            if await showPendingFolder(id: id, purpose: .rename, requestedName: RecordingStore.sanitizeFilename(newName), library: captured, coordinator: coordinator) { return }
            guard library === captured, sharedLibrary.coordinator === coordinator else { return }
            errorMessage = "Folder rename failed: \(error.localizedDescription)"
        }
    }

    private func didRelocateRecording(from oldFilename: String, to newFilename: String,
                                      originalSelection: Set<String>, library captured: LibraryState) async throws {
        guard library === captured else { return }
        let coordinator = sharedLibrary.coordinator, summaries = summarization
        if coordinator == nil { try await summaries.summaryStore.rename(from: oldFilename, to: newFilename) }
        else { try await summaries.summaryStore.loadAll() }
        guard library === captured, sharedLibrary.coordinator === coordinator, summarization === summaries else { return }
        if playback.playingFile == oldFilename { playback.playingFile = newFilename }
        if transcription.transcribingFile == oldFilename { transcription.transcribingFile = newFilename }
        if let status = transcription.statuses.removeValue(forKey: oldFilename) {
            transcription.statuses[newFilename] = status
        }
        if summarization.hasSummary.remove(oldFilename) != nil {
            summarization.hasSummary.insert(newFilename)
        }
        if originalSelection.contains(oldFilename),
           library.selectedRecordings == originalSelection || library.selectedRecordings.isEmpty {
            library.selectedRecordings = Set(originalSelection.map {
                $0 == oldFilename ? newFilename : $0
            })
            if library.selectedRecordings.count == 1 { library.selectedRecording = newFilename }
        }
        if library.selectedRecording == oldFilename { library.selectedRecording = newFilename }
        if playback.playingFile == newFilename { await refreshPlaybackTranscript(for: newFilename) }
    }

    // MARK: - Merge Recordings

    /// Initiate merge flow for the currently selected recordings.
    func startMerge() {
        let selected = library.selectedRecordings
        guard selected.count >= 2 else {
            errorMessage = "Select at least 2 recordings to merge."
            return
        }
        let sorted = library.recordings
            .filter { selected.contains($0.filename) }
            .sorted { ($0.recordedAt ?? .distantFuture) < ($1.recordedAt ?? .distantFuture) }
        mergeFilenames = sorted.map(\.filename)
        mergeSelection = MergeRequest(id: UUID(), library: library, coordinator: sharedLibrary.coordinator,
            filenames: mergeFilenames, references: Dictionary(uniqueKeysWithValues: sorted.compactMap { recording in
                recording.reference.map { (recording.filename, $0) }
            }))
        completedMergeRequest = nil
        showMergeDeletePrompt = false
        triggerMerge = true
    }

    /// Capture the displayed ordering before a UI action schedules its Task.
    func captureMergeRequest() -> MergeRequest? {
        guard let source = mergeSelection, isCurrentMergeRequest(source), mergeFilenames.count >= 2,
              mergeFilenames.count == source.filenames.count,
              Set(mergeFilenames) == Set(source.filenames) else { return nil }
        return MergeRequest(id: source.id, library: source.library, coordinator: source.coordinator,
            filenames: mergeFilenames, references: source.references)
    }

    func captureMergeOriginalsRequest() -> MergeRequest? {
        guard let request = completedMergeRequest, isCurrentMergeRequest(request) else { return nil }
        return request
    }

    private func isCurrentMergeRequest(_ request: MergeRequest) -> Bool {
        mergeSelection?.id == request.id && library === request.library && sharedLibrary.coordinator === request.coordinator
    }

    private func invalidateMergePresentation() {
        mergeSelection = nil
        completedMergeRequest = nil
        triggerMerge = false
        showMergeDeletePrompt = false
    }

    /// Execute the captured dialog request against its original library.
    func executeMerge(as name: String, request captured: MergeRequest? = nil) async {
        guard let request = captured ?? captureMergeRequest() else {
            if mergeFilenames.count >= 2 { errorMessage = "The library changed. Select the recordings to merge again." }
            return
        }
        guard isCurrentMergeRequest(request), requireWritableLibrary() else { return }
        statusMessage = "Merging \(request.filenames.count) recordings..."
        do {
            let merged = try await request.library.store.mergeRecordings(filenames: request.filenames, as: name, references: request.references)
            guard isCurrentMergeRequest(request) else { return }
            await request.library.refresh()
            guard isCurrentMergeRequest(request) else { return }
            statusMessage = "Merged \(request.filenames.count) recordings into \(merged.filename)"
            request.library.selectedRecordings = [merged.filename]
            completedMergeRequest = request
            showMergeDeletePrompt = true
        } catch {
            guard isCurrentMergeRequest(request) else { return }
            errorMessage = "Merge failed: \(error.localizedDescription)"
        }
    }

    func clearMergeSelection() {
        invalidateMergePresentation()
        mergeFilenames = []
    }

    /// Delete the approved original identities, even after a same-library rename.
    func deleteMergeOriginals(request captured: MergeRequest? = nil) async {
        guard let request = captured ?? captureMergeOriginalsRequest() else {
            if mergeFilenames.count >= 2 { errorMessage = "The library changed. The original recordings were left in place." }
            return
        }
        func stillCurrent() -> Bool { isCurrentMergeRequest(request) && completedMergeRequest?.id == request.id }
        guard stillCurrent(), requireWritableLibrary() else { return }
        let transcriptStore = transcription.transcriptStore, summaryState = summarization
        for original in request.filenames {
            guard stillCurrent() else { return }
            do {
                let filename: String
                if let shared = request.coordinator {
                    guard let reference = request.references[original] else { throw SharedLibraryCoordinatorError.staleJob }
                    filename = try await shared.resolve(reference)
                } else { filename = original }
                guard stillCurrent() else { return }
                if playback.playingFile == filename { playback.stop() }
                try await request.library.store.deleteRecordingAndSidecars(filename: filename, reference: request.references[original])
                guard stillCurrent() else { return }
                if request.coordinator == nil {
                    try await transcriptStore.delete(for: filename)
                    guard stillCurrent() else { return }
                    try await summaryState.summaryStore.delete(for: filename)
                    guard stillCurrent() else { return }
                }
                summaryState.hasSummary.remove(filename)
            } catch {
                guard stillCurrent() else { return }
                errorMessage = "Failed to delete \(original): \(error.localizedDescription)"
            }
        }
        await request.library.refresh()
        guard stillCurrent() else { return }
        clearMergeSelection()
    }

    struct RecordingEditRequest {
        let library: LibraryState
        let coordinator: SharedLibraryCoordinator?
        let selection: RecordingSelection
        let summaryStore: SummaryStore
    }
    func recordingEditRequest(for recording: RecordingMetadata) -> RecordingEditRequest {
        .init(library: library, coordinator: sharedLibrary.coordinator,
              selection: library.recordingSelection(recording), summaryStore: summarization.summaryStore)
    }
    enum RecordingEdit {
        case names([String: String]), split(UUID, Bool), merge(String, String), toggle(UUID)
    }
    @discardableResult
    func editRecording(_ request: RecordingEditRequest, action: RecordingEdit) async -> Bool {
        guard library === request.library, sharedLibrary.coordinator === request.coordinator else { return false }
        guard requireWritableLibrary() else { return false }
        let selected = request.selection
        do {
            try request.library.validate(selected)
            switch action {
            case .names(let names): try await request.library.updateSpeakerNames(selection: selected, names: names)
            case .split(let id, let following):
                try await request.library.transcriptStore.splitSpeaker(for: selected.filename, segmentID: id, allFollowing: following, reference: selected.reference)
            case .merge(let source, let target):
                try await request.library.transcriptStore.mergeSpeakers(for: selected.filename, source: source, into: target, reference: selected.reference)
            case .toggle(let id):
                try await request.summaryStore.toggleItem(id, inSummaryFor: selected.filename, reference: selected.reference)
            }
            return library === request.library && sharedLibrary.coordinator === request.coordinator
        } catch {
            guard library === request.library, sharedLibrary.coordinator === request.coordinator else { return false }
            errorMessage = "Failed to save recording edits: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Device Monitoring

    func startMonitoring() {
        guard !monitoring else { return }
        monitoring = true
        let changed: USBDeviceMonitor.DeviceCallback = { [weak self] _ in
            Task { @MainActor in self?.rescanDevices() }
        }
        monitor.start(onConnect: changed, onDisconnect: changed)
        rescanDevices()
    }

    func stopMonitoring() {
        monitoring = false
        monitor.stop()
        reconcileDevices([])
    }

    private func rescanDevices() {
        guard monitoring else { return }
        reconcileDevices(USBDeviceMonitor.findConnectedDevices())
    }

    func reconcileDevices(_ inventory: [USBDeviceMonitor.USBDevice]) {
        attachedDevices = inventory.sorted { $0.id < $1.id }
        if let activeDeviceID, attachedDevices.contains(where: { $0.id == activeDeviceID }) { return }
        guard activeDeviceID != nil || !attachedDevices.isEmpty else { return }
        switchDevice(to: attachedDevices.first)
        if attachedDevices.isEmpty, selectedView == .device { selectSidebar(.allRecordings) }
    }

    func selectDevice(_ attachment: USBDeviceMonitor.USBDevice) {
        guard attachedDevices.contains(where: { $0.id == attachment.id }) else { return }
        if activeDeviceID != attachment.id || (!isConnecting && !device.isConnected) {
            guard !device.isDeviceBusy else { return }
            switchDevice(to: attachment)
        }
        selectSidebar(.device)
    }

    private func switchDevice(to attachment: USBDeviceMonitor.USBDevice?) {
        let previous = connectionTask
        previous?.cancel()
        stopPolling()
        let retired = device
        retired.cancelTransfer()
        let session = DeviceState()
        device = session
        activeDeviceID = attachment?.id
        syncProgress = nil
        statusMessage = attachment.map { "Connecting to \($0.model.rawValue)…" } ?? "Device disconnected"
        // Drain even a cancelled open/handshake before opening the next physical device.
        connectionTask = Task { @MainActor in
            await previous?.value
            await retired.cleanup()
            guard self.device === session, !Task.isCancelled else { return }
            if let attachment { await connect(attachment, session: session) }
            if self.device === session { connectionTask = nil }
        }
    }

    private func connect(_ attachment: USBDeviceMonitor.USBDevice, session: DeviceState) async {
        var lastError: Error?
        for delay: Duration in [.zero, .seconds(2), .seconds(3)] {
            do {
                try await Task.sleep(for: delay)
                try Task.checkCancellation()
                let connection = makeTransport(attachment)
                let model = DeviceModel(id: String(attachment.id), model: attachment.model)
                let manager = DeviceManager(device: model)
                try await connection.open()
                await manager.connect(via: connection)
                session.deviceManager = manager
                try Task.checkCancellation()
                _ = try await manager.queryDeviceInfo()
                try Task.checkCancellation()
                _ = try await manager.queryBattery()
                try Task.checkCancellation()
                _ = try await manager.queryCardInfo()
                try Task.checkCancellation()
                _ = try await manager.queryFileList()
                try Task.checkCancellation()
                _ = try await manager.querySettings()
                session.importSourceID = await manager.importSourceID
                try Task.checkCancellation()
                session.model = model
                session.syncEngine = SyncEngine(deviceManager: manager, store: library.store)
                session.isConnected = true
                statusMessage = "\(model.model.rawValue) connected"
                if autoSyncClock { try? await manager.syncTime() }
                guard device === session, !Task.isCancelled else { return }
                startPolling(session)
                return
            } catch {
                await session.cleanup()
                guard device === session, !Task.isCancelled else { return }
                lastError = error
            }
        }
        if let lastError {
            errorMessage = "Connection failed: \(lastError.localizedDescription)"
            statusMessage = "Connection failed"
        }
    }

    private func startPolling(_ session: DeviceState) {
        stopPolling()
        pollingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, device === session else { break }
                guard !session.isDeviceBusy else { continue }
                await session.refreshDevice()
                guard !Task.isCancelled, device === session else { break }
                await library.refresh()
            }
        }
    }

    private func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    // MARK: - Settings Actions

    func syncClock(on expected: DeviceState? = nil) async {
        let session = expected ?? device
        guard device === session else { return }
        do {
            try await session.syncClock()
            guard device === session else { return }
            statusMessage = "Clock synced"
        } catch {
            guard device === session else { return }
            errorMessage = "Clock sync failed: \(error.localizedDescription)"
        }
    }

    func formatCard(on expected: DeviceState? = nil) async {
        let session = expected ?? device
        guard device === session else { return }
        do {
            try await session.formatCard()
            guard device === session else { return }
            statusMessage = "Card formatted"
        } catch {
            guard device === session else { return }
            errorMessage = "Format failed: \(error.localizedDescription)"
        }
    }

    func updateDeviceSettings(_ settings: DeviceSettings, on expected: DeviceState? = nil) async {
        let session = expected ?? device
        guard device === session else { return }
        do {
            try await session.updateSettings(settings)
        } catch {
            guard device === session else { return }
            errorMessage = "Settings update failed: \(error.localizedDescription)"
        }
    }

    func refreshDeviceTime(on expected: DeviceState? = nil) async {
        let session = expected ?? device
        guard device === session else { return }
        await session.refreshDeviceTime()
    }
}
