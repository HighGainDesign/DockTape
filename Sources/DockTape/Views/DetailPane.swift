// © 2026 High Gain Design. All rights reserved.

import SwiftUI
import HiDockKit

/// Column 3: Progressive detail view with tabs, player bar, and transcription bar.
struct DetailPane: View {
    @Bindable var state: AppState
    @State private var userHasPickedTab: Bool = false
    @State private var programmaticTabSwitchCount: Int = 0
    @State private var transcriptState = RecordingContentState<Transcript>()
    @State private var transcriptRetry = 0

    private var transcript: Transcript? { transcriptState.content }
    private var transcriptLoadedFor: String? { transcriptState.filename }
    @State private var renamingRecording: RecordingSelection?
    @State private var renameText: String = ""
    @State private var confirmRetranscribe: RecordingMetadata?
    @State private var customPromptText: String = ""
    @State private var showCustomPromptSheet: Bool = false
    @State private var customPromptRecording: RecordingMetadata?

    var body: some View {
        VStack(spacing: 0) {
            detailContent
                .frame(maxHeight: .infinity)

            if state.playback.playingFile != nil {
                NowPlayingBar(state: state)
            }

            if state.transcription.transcribingFile != nil {
                TranscriptionBar(state: state)
            }

            if state.summarization.isSummarizing {
                SummarizationBar(state: state)
            }
        }
        .alert("Error", isPresented: Binding(
            get: { state.errorMessage != nil },
            set: { if !$0 { state.errorMessage = nil } }
        )) {
            Button("Dismiss", role: .cancel) { state.errorMessage = nil }
        } message: {
            Text(state.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch state.selectedView {
        case .allRecordings, .folder:
            recordingDetail
        case .device:
            deviceDetail
        }
    }

    // MARK: - Recording Detail

    @ViewBuilder
    private var recordingDetail: some View {
        let selectedCount = state.library.selectedRecordings.count
        if selectedCount == 0 {
            ContentUnavailableView {
                Label("No Selection", systemImage: "doc.text")
            } description: {
                Text("Select a recording to see details.")
            }
        } else if selectedCount > 1 {
            let recs = state.library.recordings.filter { state.library.selectedRecordings.contains($0.filename) }
            MultiSelectSummary(
                recordings: recs,
                transcriptionStatuses: state.transcription.statuses,
                summaryStatuses: state.summarization.hasSummary
            )
        } else if let filename = state.library.selectedRecording,
                  let rec = state.library.recordings.first(where: { $0.filename == filename }) {
            singleRecordingDetail(rec)
        } else {
            ContentUnavailableView {
                Label("No Selection", systemImage: "doc.text")
            } description: {
                Text("Select a recording to see details.")
            }
        }
    }

    private func singleRecordingDetail(_ rec: RecordingMetadata) -> some View {
        VStack(spacing: 0) {
            // Header with title
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(rec.displayTitle)
                        .font(.title2.weight(.semibold))
                    if state.library.pendingSelectedRecordings.contains(rec.filename) {
                        Text("Waiting for recording files…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let date = rec.recordedAt {
                        HStack(spacing: 4) {
                            Text(date, style: .date)
                            Text(date, style: .time)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding()

            // Tab bar
            Picker("Detail", selection: $state.selectedDetailTab) {
                ForEach(availableTabs(for: rec), id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal)

            Divider()
                .padding(.top, 8)

            // Tab content
            tabContent(for: rec)
        }
        .task(id: "\(contentID(for: rec.filename))|\(transcriptRetry)") {
            guard await reloadTranscript(for: rec) else { return }
            guard !Task.isCancelled, state.library.selectedRecording == rec.filename else { return }

            if !userHasPickedTab {
                // First load: auto-select best tab
                programmaticTabSwitchCount += 1
                state.selectedDetailTab = transcript != nil ? .transcript : .info
            } else {
                ensureTabAvailable(for: rec)
            }
        }
        .onChange(of: state.selectedDetailTab) { old, new in
            // Only mark as user-picked if this wasn't a programmatic switch
            if programmaticTabSwitchCount > 0 {
                programmaticTabSwitchCount -= 1
            } else {
                userHasPickedTab = true
            }
        }
        .onChange(of: state.transcription.statuses[rec.filename]) { _, newStatus in
            // Reload transcript and auto-switch when transcription completes
            if newStatus == .done {
                Task {
                    guard await reloadTranscript(for: rec) else { return }
                    programmaticTabSwitchCount += 1
                    state.selectedDetailTab = .transcript
                }
            }
        }
        .onChange(of: state.summarization.hasSummary.contains(rec.filename)) { _, hasSummary in
            if hasSummary {
                programmaticTabSwitchCount += 1
                state.selectedDetailTab = .summary
            }
        }
        .onChange(of: state.triggerRename) { _, trigger in
            if trigger, renamingRecording == nil {
                let filename = (rec.filename as NSString).lastPathComponent
                renameText = (filename as NSString).deletingPathExtension
                renamingRecording = state.library.recordingSelection(rec)
                state.triggerRename = false
            }
        }
        .onChange(of: state.triggerCustomPrompt) { _, trigger in
            if trigger, let rec = state.library.recordings.first(where: { $0.filename == state.library.selectedRecording }) {
                customPromptRecording = rec
                customPromptText = ""
                showCustomPromptSheet = true
                state.triggerCustomPrompt = false
            }
        }
        .alert("Rename Recording", isPresented: Binding(
            get: { renamingRecording != nil },
            set: { if !$0 { renamingRecording = nil } }
        )) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renamingRecording = nil }
            Button("Save") {
                if let selection = renamingRecording {
                    let name = renameText
                    Task { await state.renameRecording(selection: selection, to: name) }
                }
                renamingRecording = nil
            }
        } message: {
            Text("Enter a display name for this recording.")
        }
        .alert("Re-transcribe?", isPresented: Binding(
            get: { confirmRetranscribe != nil },
            set: { if !$0 { confirmRetranscribe = nil } }
        )) {
            Button("Cancel", role: .cancel) { confirmRetranscribe = nil }
            Button("Re-transcribe") {
                if let rec = confirmRetranscribe {
                    Task { await state.transcribeRecordings([rec]) }
                }
                confirmRetranscribe = nil
            }
        } message: {
            Text("This recording already has a transcript. Re-transcribing will replace it.")
        }
        .sheet(isPresented: $showCustomPromptSheet) {
            VStack(spacing: 16) {
                Text("Custom Prompt")
                    .font(.headline)
                Text("Enter instructions for how to summarize this recording.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $customPromptText)
                    .font(.body.monospaced())
                    .frame(minWidth: 400, minHeight: 120)
                    .border(.separator)
                HStack {
                    Button("Cancel") {
                        showCustomPromptSheet = false
                    }
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Summarize") {
                        if let rec = customPromptRecording {
                            let customTemplate = Template(
                                id: "custom",
                                name: "Custom",
                                description: "One-shot custom prompt",
                                promptText: "",
                                isBuiltIn: false
                            )
                            state.summarizeWithTemplate(rec, template: customTemplate, customPrompt: customPromptText)
                        }
                        showCustomPromptSheet = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(customPromptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding()
            .frame(minWidth: 450)
        }
    }

    /// Track the requested file separately from legacy sidecar identity fields.
    /// A late read or editor callback must not display another recording's text.
    private func contentID(for filename: String) -> String {
        state.library.contentID(for: filename, fallbackRevision: state.sharedLibrary.revision)
    }

    private func reloadTranscript(for recording: RecordingMetadata) async -> Bool {
        let filename = recording.filename
        let identity = contentID(for: filename)
        guard !Task.isCancelled, state.library.selectedRecording == filename else { return false }
        let store = state.library.transcriptStore
        await transcriptState.load(for: identity) { waiting in
            try await store.loadTranscript(for: filename, reference: recording.reference, onWaiting: waiting)
        }
        return !Task.isCancelled && state.library.selectedRecording == filename
            && contentID(for: filename) == identity && transcriptState.filename == identity
            && !transcriptState.isLoading
    }

    private func availableTabs(for rec: RecordingMetadata) -> [DetailTab] {
        let status = state.transcription.statuses[rec.filename] ?? .none
        let hasTranscript = status == .done || (transcriptLoadedFor == contentID(for: rec.filename) && transcript != nil)
        var tabs: [DetailTab] = [.info]
        if hasTranscript { tabs.append(.transcript) }
        if hasTranscript || state.summarization.hasSummary.contains(rec.filename) { tabs.append(.summary) }
        return tabs
    }

    @ViewBuilder
    private func tabContent(for rec: RecordingMetadata) -> some View {
        switch state.selectedDetailTab {
        case .info:
            InfoTabView(
                recording: rec,
                transcriptStatus: state.transcription.statuses[rec.filename] ?? .none
            )

        case .transcript:
            if transcriptLoadedFor == contentID(for: rec.filename), !transcriptState.isLoading, let transcript {
                let editRequest = state.recordingEditRequest(for: rec)
                TranscriptViewer(
                    transcript: transcript,
                    draft: state.library.speakerDraft(for: rec),
                    playbackState: state.playback.playingFile == rec.filename ? state.playback : nil,
                    onSeek: { time in
                        if state.playback.playingFile == rec.filename {
                            state.playback.seek(to: time)
                        } else {
                            state.playRecording(rec)
                            state.playback.seek(to: time)
                        }
                    },
                    onSaveSpeakerNames: { names in
                        Task {
                            if await state.editRecording(editRequest, action: .names(names)) { _ = await reloadTranscript(for: rec) }
                        }
                    },
                    onSplitSpeaker: { segID, allFollowing in
                        Task {
                            if await state.editRecording(editRequest, action: .split(segID, allFollowing)) { _ = await reloadTranscript(for: rec) }
                        }
                    },
                    onMergeSpeaker: { sourceSID, targetSID in
                        Task {
                            if await state.editRecording(editRequest, action: .merge(sourceSID, targetSID)) { _ = await reloadTranscript(for: rec) }
                        }
                    }
                )
                .id(contentID(for: rec.filename))
            } else if transcriptLoadedFor != contentID(for: rec.filename) || transcriptState.isLoading {
                VStack(spacing: 12) {
                    ProgressView(transcriptState.isDownloading
                        ? "Downloading transcript from iCloud Drive…" : "Loading transcript…")
                    if transcriptState.isDownloading {
                        Text("This file is not available on this Mac yet. You can select another recording while it downloads.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = transcriptState.errorMessage {
                ContentUnavailableView {
                    Label("Unable to Load Transcript", systemImage: "exclamationmark.icloud")
                } description: { Text(error) } actions: {
                    Button("Retry") { transcriptRetry += 1 }
                }
            } else {
                ContentUnavailableView {
                    Label("No Transcript", systemImage: "doc.text")
                } description: {
                    Text("Transcribe this recording to see the transcript.")
                }
            }

        case .summary:
            SummaryTabView(state: state, recording: rec).id(contentID(for: rec.filename))

        }
    }

    /// If the user's current tab isn't available for this recording, fall back.
    private func ensureTabAvailable(for rec: RecordingMetadata) {
        let available = availableTabs(for: rec)
        if !available.contains(state.selectedDetailTab) {
            state.selectedDetailTab = available.last ?? .info
        }
    }

    // MARK: - Device Detail

    @ViewBuilder
    private var deviceDetail: some View {
        let selectedCount = state.device.selectedDeviceFiles.count
        if selectedCount == 0 {
            if state.device.isConnected {
                ContentUnavailableView {
                    Label("No Selection", systemImage: "doc")
                } description: {
                    Text("Select a file to see details.")
                }
            } else if !state.attachedDevices.isEmpty {
                ContentUnavailableView("No Selection", systemImage: "doc",
                                       description: Text("File details will appear after you connect and select a file."))
            } else {
                ContentUnavailableView {
                    Label("Connect Your HiDock", systemImage: "cable.connector.horizontal")
                } description: {
                    Text("Plug in your HiDock P1, P1 Mini, H1, or H1E via USB to get started.")
                }
            }
        } else if selectedCount > 1 {
            deviceMultiSelect
        } else if let filename = state.device.selectedDeviceFile,
                  let file = state.device.files.first(where: { $0.filename == filename }) {
            deviceFileDetail(file, on: state.device)
        } else {
            ContentUnavailableView {
                Label("No Selection", systemImage: "doc")
            } description: {
                Text("Select a file to see details.")
            }
        }
    }

    private var deviceMultiSelect: some View {
        let files = state.device.files.filter { state.device.selectedDeviceFiles.contains($0.filename) }
        let totalSize = files.reduce(0) { $0 + $1.size }
        return VStack(spacing: 20) {
            Spacer()
            Image(systemName: "doc.on.doc.fill")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("\(files.count) files selected")
                .font(.title2.weight(.medium))
            Text("Total size: \(ByteCountFormatter.string(fromByteCount: Int64(totalSize), countStyle: .file))")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func deviceFileDetail(_ file: FileEntry, on session: DeviceState) -> some View {
        let parsed = FilenameParsing.parse(file.filename)
        return Form {
            Section("File") {
                LabeledContent("Filename", value: file.filename)
                if let date = parsed.date {
                    LabeledContent("Date") {
                        Text(date, style: .date)
                        Text(date, style: .time)
                    }
                }
                LabeledContent("Mode", value: parsed.mode.displayName)
                LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                LabeledContent("Est. Duration", value: DurationCalculator.formatDuration(DurationCalculator.estimateDuration(fileSize: UInt64(file.size))))
            }

            Section("Status") {
                LabeledContent("Imported") {
                    if state.isDownloaded(file, on: session) {
                        Label("Yes", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Text("No").foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Button {
                    Task { await state.downloadFile(file, on: session) }
                } label: {
                    Label("Import", systemImage: "arrow.down.circle")
                }
                .disabled(session.isDeviceBusy)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Now Playing Bar

struct NowPlayingBar: View {
    @Bindable var state: AppState
    @State private var isDragging: Bool = false
    @State private var dragValue: Double = 0

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            VStack(spacing: 6) {
                if state.playback.isPreparing || state.playback.loadError != nil {
                    HStack(spacing: 12) {
                        if state.playback.isPreparing { ProgressView().controlSize(.small) }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(state.playback.loadError == nil ? state.playback.preparationMessage : "Unable to Play Recording")
                                .font(.caption.weight(.medium))
                            if let file = state.playback.playingFile {
                                Text(state.library.recordings.first { $0.filename == file }?.displayTitle ?? file)
                                    .font(.caption).lineLimit(1)
                            }
                            if let error = state.playback.loadError {
                                Text(error).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if state.playback.loadError != nil {
                            Button("Retry") { state.playback.retry() }
                        }
                        Button(state.playback.isPreparing ? "Cancel" : "Dismiss") { state.playback.stop() }
                    }
                } else {
                    HStack(spacing: 12) {
                        Button {
                            state.playback.togglePlayPause()
                        } label: {
                            Image(systemName: state.playback.isPlaying ? "pause.fill" : "play.fill")
                                .frame(width: 20)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(state.playback.isPlaying ? "Pause" : "Play")

                        if let file = state.playback.playingFile {
                            let rec = state.library.recordings.first { $0.filename == file }
                            Text(rec?.displayTitle ?? file)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }

                        Spacer()

                        // Time display driven by TimelineView for smooth updates
                        TimelineView(.animation(minimumInterval: 1.0 / 10, paused: !state.playback.isPlaying)) { _ in
                            let currentTime = isDragging ? dragValue : state.playback.currentTime
                            let duration = state.playback.duration

                            Text("\(formatTime(currentTime)) / \(formatTime(duration))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Menu {
                            ForEach(PlaybackState.speeds, id: \.self) { speed in
                                Button {
                                    state.playback.setRate(speed)
                                } label: {
                                    HStack {
                                        Text(speedLabel(speed))
                                        if state.playback.rate == speed { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        } label: {
                            Text(speedLabel(state.playback.rate))
                                .font(.caption.monospacedDigit().weight(.medium))
                                .frame(minWidth: 30)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Playback speed")

                        Button {
                            state.playback.stop()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Stop playback")
                    }

                }

                // Scrubber driven by TimelineView for smooth updates
                if state.playback.duration > 0 {
                    TimelineView(.animation(minimumInterval: 1.0 / 10, paused: !state.playback.isPlaying)) { _ in
                        let currentTime = isDragging ? dragValue : state.playback.currentTime
                        let duration = state.playback.duration

                        Slider(
                            value: Binding(
                                get: { currentTime },
                                set: { newValue in
                                    isDragging = true
                                    dragValue = newValue
                                    state.playback.seek(to: newValue)
                                }
                            ),
                            in: 0...max(duration, 0.01)
                        )
                        .controlSize(.mini)
                        .accessibilityLabel("Playback position")
                        .accessibilityValue(formatTime(currentTime))
                    }
                    .onChange(of: state.playback.isPlaying) { _, isPlaying in
                        // When playback resumes, stop overriding with drag value
                        if isPlaying { isDragging = false }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
        }
        .onChange(of: state.playback.isPreparing) { _, preparing in
            if preparing { isDragging = false; dragValue = 0 }
        }
    }

    private func speedLabel(_ rate: Float) -> String {
        if rate == 1.0 { return "1\u{00D7}" }
        if rate == floor(rate) { return "\(Int(rate))\u{00D7}" }
        return String(format: "%.2g\u{00D7}", rate)
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Transcription Progress Bar

struct TranscriptionBar: View {
    @Bindable var state: AppState

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let elapsed = state.transcription.startTime.map {
                context.date.timeIntervalSince($0)
            } ?? 0

            let queueTotal = state.transcription.queue.count
            let queueIndex = state.transcription.queueIndex

            VStack(spacing: 0) {
                Divider()

                // Progress bar
                if queueTotal > 1 {
                    ProgressView(value: Double(queueIndex), total: Double(queueTotal))
                        .tint(.orange)
                        .controlSize(.small)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(.orange)
                        .controlSize(.small)
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                }

                HStack(spacing: 12) {
                    if let file = state.transcription.transcribingFile {
                        let rec = state.library.recordings.first { $0.filename == file }
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(state.transcription.phase)
                                    .font(.caption.weight(.medium))
                                if queueTotal > 1 {
                                    Text("\(queueIndex + 1) of \(queueTotal)")
                                        .font(.caption.monospacedDigit())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(.orange.opacity(0.15))
                                        .clipShape(Capsule())
                                }
                            }
                            if let rec {
                                Text(rec.displayTitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Spacer()

                    Text(formatElapsed(elapsed))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Button {
                        state.transcription.cancel()
                    } label: {
                        Label("Cancel", systemImage: "xmark.circle.fill")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(.orange.opacity(0.08))
            }
        }
    }

    private func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Summarization Progress Bar

struct SummarizationBar: View {
    @Bindable var state: AppState

    var body: some View {
        let queueTotal = state.summarization.queueCount
        let queueIndex = state.summarization.queueIndex

        VStack(spacing: 0) {
            Divider()

            // Progress bar
            if queueTotal > 1 {
                ProgressView(value: Double(queueIndex), total: Double(queueTotal))
                    .tint(.purple)
                    .controlSize(.small)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(.purple)
                    .controlSize(.small)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
            }

            HStack(spacing: 12) {
                if let file = state.summarization.summarizingFile {
                    let rec = state.library.recordings.first { $0.filename == file }
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(state.summarization.phase)
                                .font(.caption.weight(.medium))
                            if queueTotal > 1 {
                                Text("\(queueIndex + 1) of \(queueTotal)")
                                    .font(.caption.monospacedDigit())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(.purple.opacity(0.15))
                                    .clipShape(Capsule())
                            }
                        }
                        if let rec {
                            Text(rec.displayTitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                Button {
                    state.summarization.cancel()
                } label: {
                    Label("Cancel", systemImage: "xmark.circle.fill")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(.bar)
        }
    }
}
