// © 2026 High Gain Design. All rights reserved.

import HiDockKit
import HiDockKitUSB
import Foundation

// hidock — unified CLI for HiDock device management
//
// Usage:
//   hidock status                    — device info, battery, storage, file list
//   hidock sync                      — download new files + transcribe + diarize
//   hidock sync --skip-transcribe    — download only, no transcription
//   hidock sync --delete-after       — delete files from device after download
//   hidock transcribe                — transcribe any untranscribed local recordings
//   hidock transcribe FILE           — transcribe a specific recording
//   hidock recordings                — list local recordings and their transcription status
//   hidock export FILE --format txt  — export transcript (txt, jsonl, srt, json)
//   hidock settings                  — show device settings
//   hidock settings set KEY VALUE    — update a device setting
//   hidock clock sync                — sync device clock to system time
//   hidock help                      — show this help

let rawArguments = Array(CommandLine.arguments.dropFirst())

Task {
    do {
        let invocation = try CLIInvocation(arguments: rawArguments)
        let args = invocation.arguments
        let command = args.first ?? "help"
        switch command {
        case "devices":
            let devices = USBDeviceMonitor.findConnectedDevices()
            if devices.isEmpty { print("No HiDock devices connected.") }
            for device in devices { print("\(device.id)  \(device.displayLabel)") }
        case "status":
            try await runStatus(deviceID: invocation.deviceID)
        case "sync":
            try await runSync(args: Array(args.dropFirst()), root: invocation.root, deviceID: invocation.deviceID)
        case "transcribe":
            try await runTranscribe(args: Array(args.dropFirst()), root: invocation.root)
        case "recordings":
            try await runRecordings(root: invocation.root)
        case "export":
            try await runExport(args: Array(args.dropFirst()), root: invocation.root)
        case "shared":
            try await runShared(args: Array(args.dropFirst()), root: invocation.root)
        case "settings":
            try await runSettings(args: Array(args.dropFirst()), deviceID: invocation.deviceID)
        case "clock":
            if args.dropFirst().first == "sync" {
                try await runClockSync(deviceID: invocation.deviceID)
            } else {
                try await runClockGet(deviceID: invocation.deviceID)
            }
        case "help", "--help", "-h":
            printHelp()
        default:
            throw CLIUsageError.message("Unknown command: \(command). Run 'hidock help'.")
        }
    } catch {
        FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
    exit(0)
}

RunLoop.main.run()

// MARK: - Commands

func runStatus(deviceID: UInt64?) async throws {
    let (manager, _) = try await connectDevice(id: deviceID)
    defer { Task { await manager.disconnect() } }

    let info = try await manager.queryDeviceInfo()
    let battery = try await manager.queryBattery()
    let card = try await manager.queryCardInfo()
    let files = try await manager.queryFileList()
    let time = try await manager.queryTime()

    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

    print("Device:    \(info.firmwareVersion)")
    print("Serial:    \(info.serialNumber)")
    print("Battery:   \(battery.level)%\(battery.isCharging ? " (charging)" : "")")
    let totalGB = String(format: "%.1f", Double(card.totalBytes) / 1_073_741_824)
    let freeGB = String(format: "%.1f", Double(card.freeBytes) / 1_073_741_824)
    print("Storage:   \(freeGB) GB free / \(totalGB) GB total")
    print("Clock:     \(formatter.string(from: time))")
    print("Files:     \(files.count)")

    if !files.isEmpty {
        print("")
        for file in files {
            let sizeMB = String(format: "%6.1f MB", Double(file.size) / 1_048_576)
            let duration = DurationCalculator.formatDuration(
                DurationCalculator.estimateDuration(fileSize: UInt64(file.size)))
            print("  \(file.filename)  \(sizeMB)  ~\(duration)")
        }
    }
}

func runSync(args: [String], root: URL, deviceID: UInt64?) async throws {
    let skipTranscribe = args.contains("--skip-transcribe")
    let deleteAfter = args.contains("--delete-after")
    let numSpeakers = parseIntFlag(args, flag: "--speakers")

    let session = try await RecordingLibrarySession.open(root: root)
    try await session.requireWritable()
    let pipeline = session.pipeline
    let (manager, _) = try await connectDevice(id: deviceID)
    defer { Task { await manager.disconnect() } }
    _ = try? await manager.queryDeviceInfo()
    print("Storage: \(pipeline.storageDirectory.path)\n")

    if deleteAfter {
        print("WARNING: --delete-after enabled. Files will be removed from device after download.\n")
    }

    try await pipeline.downloadAndTranscribeAll(
        deviceManager: manager,
        skipTranscription: skipTranscribe,
        deleteAfterDownload: deleteAfter,
        numSpeakers: numSpeakers
    ) { event in
        printEvent(event)
    }

    await manager.disconnect()
}

func runTranscribe(args: [String], root: URL) async throws {
    let numSpeakers = parseIntFlag(args, flag: "--speakers")
    let session = try await RecordingLibrarySession.open(root: root)
    try await session.requireWritable()
    let pipeline = session.pipeline

    let positionalArgs = CLIInvocation.removingFlag("--speakers", from: args).filter { !$0.hasPrefix("-") }
    if let filename = positionalArgs.first {
        // Transcribe specific file
        print("Transcribing \(filename)...")
        let transcript = try await pipeline.transcribeRecording(filename: filename)
        print("Done: \(transcript.segments.count) segments, \(transcript.speakerIDs.count) speakers")
    } else {
        // Transcribe all untranscribed
        try await pipeline.transcribeAllLocal(numSpeakers: numSpeakers) { event in
            printEvent(event)
        }
    }
}

func runRecordings(root: URL) async throws {
    let pipeline = try await RecordingLibrarySession.open(root: root).pipeline

    let recordings = await pipeline.allRecordings()
    if recordings.isEmpty {
        print("No local recordings. Run 'hidock sync' to download from device.")
        return
    }

    print("Local recordings (\(recordings.count)):\n")
    for meta in recordings.sorted(by: { ($0.recordedAt ?? .distantPast) > ($1.recordedAt ?? .distantPast) }) {
        let duration = DurationCalculator.formatDuration(meta.estimatedDuration)
        let hasTranscript = await pipeline.transcript(for: meta.filename) != nil
        let status = hasTranscript ? "transcribed" : "not transcribed"
        let dateStr: String
        if let date = meta.recordedAt {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            dateStr = fmt.string(from: date)
        } else {
            dateStr = "unknown date"
        }
        print("  \(meta.filename)  ~\(duration)  \(dateStr)  [\(status)]")
    }
}

func runExport(args: [String], root: URL) async throws {
    guard let filename = args.first, !filename.hasPrefix("-") else {
        print("Usage: hidock export FILENAME [--format txt|jsonl|srt|json]")
        return
    }

    let format: String
    if let positionalFormat = args.dropFirst().first(where: { !$0.hasPrefix("-") }) {
        format = positionalFormat
    } else if let idx = args.firstIndex(of: "--format"), idx + 1 < args.count {
        format = args[idx + 1]
    } else {
        format = "txt"
    }

    let pipeline = try await RecordingLibrarySession.open(root: root).pipeline

    guard let transcript = await pipeline.transcript(for: filename) else {
        print("No transcript found for \(filename). Run 'hidock transcribe \(filename)' first.")
        return
    }

    let output: String
    switch format {
    case "txt":
        output = TranscriptExporter.exportPlainText(transcript: transcript)
    case "srt":
        output = TranscriptExporter.exportSRT(transcript: transcript)
        guard !output.isEmpty else {
            throw CLIUsageError.message("Subtitle export requires a transcript with timestamps.")
        }
    case "jsonl":
        let data = TranscriptExporter.exportJSONLines(transcript: transcript)
        output = String(data: data, encoding: .utf8) ?? ""
    case "json":
        let data = TranscriptExporter.exportJSON(transcript: transcript)
        output = String(data: data, encoding: .utf8) ?? ""
    default:
        print("Unknown format: \(format). Use txt, jsonl, srt, or json.")
        return
    }

    print(output)
}

func runSettings(args: [String], deviceID: UInt64?) async throws {
    let (manager, _) = try await connectDevice(id: deviceID)
    defer { Task { await manager.disconnect() } }

    if args.first == "set", args.count >= 3 {
        let key = args[1]
        let value = args[2]
        var settings = try await manager.querySettings()

        switch key {
        case "auto-record":
            settings = DeviceSettings(
                autoRecord: value == "on" || value == "true",
                autoPlay: settings.autoPlay,
                notification: settings.notification)
        case "auto-play":
            settings = DeviceSettings(
                autoRecord: settings.autoRecord,
                autoPlay: value == "on" || value == "true",
                notification: settings.notification)
        case "notification":
            settings = DeviceSettings(
                autoRecord: settings.autoRecord,
                autoPlay: settings.autoPlay,
                notification: value == "on" || value == "true")
        default:
            print("Unknown setting: \(key). Options: auto-record, auto-play, notification")
            return
        }
        try await manager.updateSettings(settings)
        print("Updated \(key) = \(value)")
    } else {
        let settings = try await manager.querySettings()
        print("Device Settings:")
        print("  auto-record:  \(settings.autoRecord ? "on" : "off")")
        print("  auto-play:    \(settings.autoPlay ? "on" : "off")")
        print("  notification: \(settings.notification ? "on" : "off")")
    }
}

func runClockGet(deviceID: UInt64?) async throws {
    let (manager, _) = try await connectDevice(id: deviceID)
    defer { Task { await manager.disconnect() } }

    let time = try await manager.queryTime()
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    print("Device time: \(formatter.string(from: time))")
    print("System time: \(formatter.string(from: Date()))")
}

func runClockSync(deviceID: UInt64?) async throws {
    let (manager, _) = try await connectDevice(id: deviceID)
    defer { Task { await manager.disconnect() } }

    try await manager.syncTime()
    print("Device clock synced to system time.")
}

func runShared(args: [String], root: URL) async throws {
    let action = args.first ?? "status"
    guard ["status", "enable", "request-access"].contains(action), args.count <= 1 else {
        throw CLIUsageError.message("Usage: hidock shared [status|enable|request-access] --library PATH")
    }
    let session = try await RecordingLibrarySession.open(root: root, enable: action == "enable")
    if action == "request-access" { try await session.requestAccess() }
    guard let coordinator = session.coordinator else {
        print("Legacy library: \(root.path)"); return
    }
    if action == "enable" { _ = try await coordinator.projectOutputs() }
    let writable = try await coordinator.mayEdit()
    print("Shared library: \(root.path)")
    print(writable ? "Access: ready" : "Access: read-only; request access and sync with an enrolled Mac")
}

// MARK: - Helpers

func parseIntFlag(_ args: [String], flag: String) -> Int? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return Int(args[idx + 1])
}

func connectDevice(id: UInt64?) async throws -> (DeviceManager, USBDeviceMonitor.USBDevice) {
    let devices = USBDeviceMonitor.findConnectedDevices()
    let target: USBDeviceMonitor.USBDevice
    if let id {
        guard let selected = devices.first(where: { $0.id == id }) else {
            throw CLIUsageError.message("Recorder \(id) is no longer connected. Run 'hidock devices' for current IDs.")
        }
        target = selected
    } else {
        guard let first = devices.first else { throw HiDockError.noDevice }
        guard devices.count == 1 else {
            throw CLIUsageError.message("Several recorders are connected. Run 'hidock devices', then pass --device ID.")
        }
        target = first
    }

    let connection = USBConnection(device: target)
    try await connection.open()

    let device = await DeviceModel(id: String(target.id), model: target.model)
    let manager = DeviceManager(device: device)
    await manager.connect(via: connection)

    return (manager, target)
}

func printEvent(_ event: RecordingPipeline.Event) {
    switch event {
    case .downloading(let filename, let sizeMB):
        print("  Downloading \(filename) (\(sizeMB) MB)...", terminator: "")
        fflush(stdout)
    case .downloaded(let filename):
        print(" done -> \(filename)")
    case .skippedDownload(let filename):
        print("  Already have \(filename)")
    case .downloadFailed(let filename, let error):
        print("  FAILED \(filename): \(error)")
    case .loadingModels:
        print("\nLoading AI models (first run downloads ~100 MB from HuggingFace)...")
    case .modelsReady:
        print("Models loaded.\n")
    case .transcribing(let filename, let duration):
        print("  Transcribing \(filename) (~\(duration))...")
    case .transcribed(_, let segments, let speakers, let elapsed):
        print("    \(segments) segments, \(speakers) speakers in \(elapsed)s")
    case .skippedTranscription(let filename):
        print("  Already transcribed \(filename)")
    case .transcriptionFailed(let filename, let error):
        print("  Transcription FAILED for \(filename): \(error)")
    case .complete(let count):
        print("\nDone. \(count) files processed.")
    }
}

func printHelp() {
    print("""
    hidock — HiDock device manager

    Commands:
      devices                        List attached recorders and their selection IDs
      status                         Device info, battery, storage, files
      sync [--skip-transcribe]       Download new files + transcribe
           [--delete-after]          Delete from device after download
           [--speakers N]            Hint: expected number of speakers
      transcribe [FILE]              Transcribe recordings (all or specific)
               [--speakers N]        Hint: expected number of speakers
      recordings                     List local recordings
      shared [status|enable|request-access]
                                     Inspect or explicitly enable shared access
      export FILE [--format FMT]     Export transcript (txt, jsonl, srt, json)
      settings                       Show device settings
      settings set KEY VALUE         Update setting (auto-record, auto-play, notification)
      clock                          Show device vs system time
      clock sync                     Sync device clock to system time
      help                           Show this help

    USB: Pass --device ID with status/sync/settings/clock when several recorders are attached.
    Library: --library PATH can be used with sync/transcribe/recordings/export/shared.
    Default: ~/Documents/HiDock Recordings/
    Shared libraries require the signed CLI supplied inside DockTape.app:
      DockTape.app/Contents/Helpers/DockTapeCLI.bundle/Contents/MacOS/hidock
    """)
}
