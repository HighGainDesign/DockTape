// © 2026 High Gain Design. All rights reserved.

import SwiftUI
import HiDockKit

/// Isolated transcription state.
@Observable
@MainActor
final class TranscriptionState {
    var transcribingFile: String?
    var phase: String = ""
    var queue: [RecordingMetadata] = []
    var queueIndex: Int = 0
    var startTime: Date?
    var statuses: [String: TranscriptStatus] = [:]

    private var transcriptionTask: Task<Void, Never>?
    private var localPipeline: RecordingPipeline?
    private var localPipelineSettings: SpeechSettings?
    private var activeSettings: SpeechSettings?
    private var previousStatuses: [String: TranscriptStatus] = [:]

    let transcriptStore: TranscriptStore
    private let recordingStore: RecordingStore?
    private let shared: SharedLibraryCoordinator?
    private let preparedEngine: (any TranscriptionEngine)?
    private let defaults: UserDefaults

    init(transcriptStore: TranscriptStore, recordingStore: RecordingStore? = nil,
         shared: SharedLibraryCoordinator? = nil, preparedEngine: (any TranscriptionEngine)? = nil,
         defaults: UserDefaults = .standard) {
        self.transcriptStore = transcriptStore
        self.recordingStore = recordingStore
        self.shared = shared
        self.preparedEngine = preparedEngine
        self.defaults = defaults
    }

    var isTranscribing: Bool { transcriptionTask != nil }

    func transcribe(
        recordings: [RecordingMetadata],
        baseDirectory: URL,
        onStatusMessage: @escaping (String) -> Void,
        onError: @escaping (String) -> Void,
        onComplete: @escaping () async -> Void
    ) async {
        guard transcriptionTask?.isCancelled != true else { return }
        let settings: SpeechSettings
        do {
            settings = try speechSettings()
            if let activeSettings, activeSettings != settings { throw SpeechSettings.ConfigurationError.destinationChanged }
        } catch {
            onError(error.localizedDescription)
            return
        }
        let existingFilenames = Set(queue.map(\.filename))
        let newRecs = recordings.filter { !existingFilenames.contains($0.filename) }
        queue.append(contentsOf: newRecs)

        for rec in newRecs {
            previousStatuses[rec.filename] = statuses[rec.filename] ?? TranscriptStatus.none
            statuses[rec.filename] = .inProgress
        }

        guard transcriptionTask == nil else { return }
        startTime = Date()
        activeSettings = settings

        let task = Task {
            do {
                let pipeline = try await self.pipeline(for: settings, baseDirectory: baseDirectory)

                while queueIndex < queue.count {
                    try Task.checkCancellation()

                    let index = queueIndex
                    var rec = queue[index]
                    transcribingFile = rec.filename
                    if let shared {
                        guard let reference = rec.reference else { throw SharedLibraryCoordinatorError.staleJob }
                        let path = try await shared.resolve(reference)
                        if path != rec.filename {
                            previousStatuses[path] = previousStatuses.removeValue(forKey: rec.filename)
                            statuses[path] = statuses.removeValue(forKey: rec.filename)
                            rec = rec.retargeted(to: path)
                            queue[index] = rec
                        }
                    }
                    let total = queue.count

                    transcribingFile = rec.filename
                    statuses[rec.filename] = .inProgress
                    startTime = Date()
                    let progress = total > 1 ? " (\(index + 1)/\(total))" : ""
                    let destination = settings.endpoint?.host.map { " via " + $0 } ?? ""
                    phase = "Transcribing\(progress)\(destination)..."
                    onStatusMessage("Transcribing \(rec.filename)\(progress)\(destination)...")

                    guard try speechSettings() == settings else { throw SpeechSettings.ConfigurationError.destinationChanged }
                    _ = try await pipeline.transcribeRecording(filename: rec.filename, reference: rec.reference)
                    try Task.checkCancellation()

                    if let message = await pipeline.projectionError { onError("Transcript saved, but library files need attention: \(message)") }
                    statuses[rec.filename] = .done
                    queueIndex += 1
                }

                let count = queue.count
                onStatusMessage(count == 1 ? "Transcription complete" : "Transcribed \(count) recordings")
                resetState()
                await onComplete()
            } catch is CancellationError {
                restorePendingStatuses()
                onStatusMessage("Transcription cancelled")
                resetState()
            } catch {
                restorePendingStatuses()
                if let file = transcribingFile, previousStatuses[file] != .done {
                    statuses[file] = .failed
                }
                onError("Transcription failed: \(error.localizedDescription)")
                onStatusMessage("Transcription failed")
                resetState()
            }
        }
        transcriptionTask = task
    }

    private func speechSettings() throws -> SpeechSettings {
        // Injected engines are already prepared and independent of a user's preferences.
        try preparedEngine == nil ? SpeechSettings.load(from: defaults) : SpeechSettings()
    }

    private func pipeline(for settings: SpeechSettings, baseDirectory: URL) async throws -> RecordingPipeline {
        if settings.provider == nil, settings == localPipelineSettings,
           let localPipeline, localPipeline.storageDirectory == baseDirectory {
            return localPipeline
        }
        // Hosted credentials are fetched for each queue and never retained in a cached pipeline.
        localPipeline = nil
        localPipelineSettings = nil
        let hosted = try settings.hostedEngine(apiKey: settings.readKey())
        let wantsSortformer = preparedEngine == nil && settings.diarization == .local && !settings.requestsTextOnly
        let pipeline = RecordingPipeline(
            recordingStore: recordingStore ?? RecordingStore(baseDirectory: baseDirectory),
            transcriptStore: transcriptStore, shared: shared, transcriber: preparedEngine ?? hosted,
            diarizer: hosted != nil && wantsSortformer ? SortformerFluidDiarizer() : nil,
            useDefaultDiarizer: hosted == nil && wantsSortformer
        )
        try await pipeline.setup()
        if settings.provider == nil {
            localPipeline = pipeline
            localPipelineSettings = settings
        }
        return pipeline
    }

    func cancel() {
        transcriptionTask?.cancel()
        phase = "Cancelling transcription..."
        // The running task owns cleanup. Starting another task before it exits
        // would let the cancelled task clear the new queue and progress.
    }

    private func restorePendingStatuses() {
        for rec in queue where statuses[rec.filename] == .inProgress {
            statuses[rec.filename] = previousStatuses[rec.filename] ?? TranscriptStatus.none
        }
    }

    private func resetState() {
        transcribingFile = nil
        phase = ""
        queue = []
        previousStatuses = [:]
        queueIndex = 0
        startTime = nil
        transcriptionTask = nil
        activeSettings = nil
    }
}
