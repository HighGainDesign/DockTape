// © 2026 High Gain Design. All rights reserved.

import XCTest
@testable import HiDockKit

/// Mock DeviceManager for SyncEngine testing.
actor MockDeviceManager {
    var files: [FileEntry] = []
    var downloadedFiles: [String: Data] = [:]
    var deletedFiles: [String] = []

    func setFiles(_ entries: [FileEntry]) {
        files = entries
    }

    func setDownloadData(_ filename: String, data: Data) {
        downloadedFiles[filename] = data
    }
}

final class SyncEngineTests: XCTestCase {

    func testIndividualImportSkipsExistingAudioEvenAfterRenameAndMove() async throws {
        for relocate in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = RecordingStore(baseDirectory: directory)
            try await store.setup()
            let model = await DeviceModel(id: "test")
            let manager = DeviceManager(device: model)
            let transport = MockDeviceTransport()
            await manager.connect(via: transport)
            let original = Data([0xFF, 0xFB, 0xAA, 0xAA])
            let entry = FileEntry(filename: "recording.hda", size: UInt32(original.count), md5: "bb8e5c306ef0dfbe6fa05803f2ed69ab")
            let metadata = try await store.storeRecording(hdaData: original, entry: manager.scopedEntry(entry))
            var filename = metadata.filename
            if relocate {
                filename = try await store.renameRecording(filename: filename, to: "meeting")
                try await store.renameMeta(from: metadata.filename, to: filename)
                try await store.createFolder(named: "Archive")
                filename = try await store.moveRecording(filename: filename, toFolder: "Archive")
            }
            let engine = SyncEngine(deviceManager: manager, store: store)
            let result = try await engine.downloadFile(entry, deleteAfterDownload: true)
            XCTAssertNil(result, "Existing imports must report a skip")
            XCTAssertTrue(transport.sentData.isEmpty, "Skipping must not transfer or delete device data")
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(filename)), original)
            let all = await store.allRecordings()
            XCTAssertEqual(all.count, 1)
        }
    }

    func testIndividualImportRepairsCorruptAudioAndPreservesRenamedLocation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RecordingStore(baseDirectory: directory)
        try await store.setup()
        let model = await DeviceModel(id: "test")
        let manager = DeviceManager(device: model)
        let transport = MockDeviceTransport()
        await manager.connect(via: transport)
        let bytes = Data([0xFF, 0xFB, 0xAA, 0xAA])
        let entry = FileEntry(filename: "recording.hda", size: 4, md5: "bb8e5c306ef0dfbe6fa05803f2ed69ab")
        try await store.storeRecording(hdaData: bytes, entry: manager.scopedEntry(entry))
        let renamed = try await store.renameRecording(filename: "recording.mp3", to: "meeting")
        try Data([0xFF, 0xFB, 0xBB]).write(to: directory.appendingPathComponent(renamed))
        transport.queueFrameResponse(command: .transferFile, sequence: 1, body: bytes)
        let engine = SyncEngine(deviceManager: manager, store: store)
        let result = try await engine.downloadFile(entry)
        XCTAssertNotNil(result)
        XCTAssertEqual(transport.sentData.count, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(renamed)), bytes)
        let all = await store.allRecordings()
        XCTAssertEqual(all.map(\.filename), ["meeting.mp3"])
    }

    func testUnverifiedDeviceChecksumUsesTransferAndSkipsIdenticalAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RecordingStore(baseDirectory: directory)
        try await store.setup()
        let model = await DeviceModel(id: "test")
        let manager = DeviceManager(device: model)
        let transport = MockDeviceTransport()
        await manager.connect(via: transport)
        let bytes = Data([0xFF, 0xFB, 0xAA, 0xAA])
        let entry = FileEntry(filename: "recording.hda", size: 4, md5: "not-a-verified-checksum")
        try await store.storeRecording(hdaData: bytes, entry: manager.scopedEntry(entry))
        let audioURL = directory.appendingPathComponent("recording.mp3")
        let oldFileID = try FileManager.default.attributesOfItem(atPath: audioURL.path)[.systemFileNumber] as? NSNumber
        transport.queueFrameResponse(command: .transferFile, sequence: 1, body: bytes)
        let engine = SyncEngine(deviceManager: manager, store: store)
        let result = try await engine.downloadFile(entry, deleteAfterDownload: true)
        XCTAssertNil(result)
        XCTAssertEqual(transport.sentData.count, 1, "Fallback comparison transfers once, without a delete")
        let newFileID = try FileManager.default.attributesOfItem(atPath: audioURL.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(newFileID, oldFileID)
    }

    func testIndividualImportTransfersANewRecording() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RecordingStore(baseDirectory: directory)
        try await store.setup()
        let model = await DeviceModel(id: "test")
        let manager = DeviceManager(device: model)
        let bytes = Data([0x00, 0xFF, 0xFB, 0xAA])
        let transport = MockDeviceTransport()
        transport.queueFrameResponse(command: .transferFile, sequence: 1, body: bytes)
        await manager.connect(via: transport)
        let engine = SyncEngine(deviceManager: manager, store: store)
        let result = try await engine.downloadFile(FileEntry(filename: "recording.hda", size: UInt32(bytes.count)))
        XCTAssertNotNil(result)
        XCTAssertNotNil(result?.recordedAt, "Unrecognized device filenames retain the file-date fallback")
        XCTAssertEqual(transport.sentData.count, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("recording.mp3")), Data([0xFF, 0xFB, 0xAA]))
    }

    func testMissingDeviceChecksumAfterAValidatedImportFallsBackToComparison() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RecordingStore(baseDirectory: directory)
        try await store.setup()
        let model = await DeviceModel(id: "test")
        let manager = DeviceManager(device: model)
        let transport = MockDeviceTransport()
        await manager.connect(via: transport)
        let bytes = Data([0xFF, 0xFB, 0xAA, 0xAA])
        try await store.storeRecording(hdaData: bytes,
            entry: manager.scopedEntry(FileEntry(filename: "recording.hda", size: 4, md5: "bb8e5c306ef0dfbe6fa05803f2ed69ab")))
        transport.queueFrameResponse(command: .transferFile, sequence: 1, body: bytes)
        let engine = SyncEngine(deviceManager: manager, store: store)
        let result = try await engine.downloadFile(FileEntry(filename: "recording.hda", size: 4, md5: String(repeating: "0", count: 32)))
        XCTAssertNil(result)
        XCTAssertEqual(transport.sentData.count, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("recording.mp3")), bytes)
    }

    func testSyncAllRepairsCorruptionThenSkipsVerifiedAudio() async throws {
        for corrupt in [true, false] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = RecordingStore(baseDirectory: directory)
            try await store.setup()
            let model = await DeviceModel(id: "test")
            let manager = DeviceManager(device: model)
            let transport = MockDeviceTransport()
            await manager.connect(via: transport)
            let bytes = Data([0xFF, 0xFB, 0xAA, 0xAA])
            let entry = FileEntry(filename: "recording.hda", size: 4, md5: "bb8e5c306ef0dfbe6fa05803f2ed69ab")
            try await store.storeRecording(hdaData: bytes, entry: manager.scopedEntry(entry))
            if corrupt { try Data([0xBB]).write(to: directory.appendingPathComponent("recording.mp3")) }
            transport.queueFrameResponse(command: .fileCount, sequence: 1, body: Data([0, 0, 0, 1]))
            var fileList = Data([0, 0, 0, 13])
            fileList.append(Data("recording.hda".utf8))
            fileList.append(Data([0, 0, 0, 4]))
            fileList.append(Data(repeating: 0, count: 6))
            fileList.append(Data([0xbb, 0x8e, 0x5c, 0x30, 0x6e, 0xf0, 0xdf, 0xbe,
                                  0x6f, 0xa0, 0x58, 0x03, 0xf2, 0xed, 0x69, 0xab]))
            transport.queueFrameResponse(command: .fileList, sequence: 2, body: fileList)
            if corrupt { transport.queueFrameResponse(command: .transferFile, sequence: 3, body: bytes) }
            let engine = SyncEngine(deviceManager: manager, store: store)
            let result = try await engine.syncAll()
            XCTAssertTrue(result.failed.isEmpty)
            XCTAssertEqual(result.downloaded.count, corrupt ? 1 : 0)
            XCTAssertEqual(result.skipped, corrupt ? [] : ["recording.hda"])
            XCTAssertEqual(transport.sentData.count, corrupt ? 3 : 2)
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("recording.mp3")), bytes)
        }
    }

    func testCLIPipelineVerifiesExistingAudioInLegacyAndSharedLibraries() async throws {
        for shared in [false, true] {
            for corrupt in [true, false] {
                let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let directory = parent.appendingPathComponent("library")
                defer { try? FileManager.default.removeItem(at: parent) }
                let store = RecordingStore(baseDirectory: directory)
                try await store.setup()
                let model = await DeviceModel(id: "test")
                let manager = DeviceManager(device: model)
                let transport = MockDeviceTransport()
                await manager.connect(via: transport)
                let bytes = Data([0xFF, 0xFB, 0xAA, 0xAA])
                let entry = FileEntry(filename: "recording.hda", size: 4, md5: "bb8e5c306ef0dfbe6fa05803f2ed69ab")
                try await store.storeRecording(hdaData: bytes, entry: manager.scopedEntry(entry))
                let witness = parent.appendingPathComponent("local-witness")
                let identity = try await SharedLibraryWriterIdentityStore(file: parent.appendingPathComponent("local-writer.json"), installationAnchor: "fixture").load()
                if shared {
                    let coordinator = SharedLibraryCoordinator(root: directory, writerID: identity.writer, witnessDirectory: witness)
                    _ = try await coordinator.enable(); _ = try await coordinator.projectOutputs()
                }
                let session = try await RecordingLibrarySession.open(root: directory, witnessDirectory: witness, identity: { identity })
                if corrupt { try Data([0xBB]).write(to: directory.appendingPathComponent("recording.mp3")) }
                transport.queueFrameResponse(command: .fileCount, sequence: 1, body: Data([0, 0, 0, 1]))
                var fileList = Data([0, 0, 0, 13])
                fileList.append(Data("recording.hda".utf8))
                fileList.append(Data([0, 0, 0, 4]))
                fileList.append(Data(repeating: 0, count: 6))
                fileList.append(Data([0xbb, 0x8e, 0x5c, 0x30, 0x6e, 0xf0, 0xdf, 0xbe, 0x6f, 0xa0, 0x58, 0x03, 0xf2, 0xed, 0x69, 0xab]))
                transport.queueFrameResponse(command: .fileList, sequence: 2, body: fileList)
                if corrupt { transport.queueFrameResponse(command: .transferFile, sequence: 3, body: bytes) }
                try await session.pipeline.downloadAndTranscribeAll(deviceManager: manager, skipTranscription: true)
                XCTAssertEqual(transport.sentData.count, corrupt ? 3 : 2)
                XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("recording.mp3")), bytes)
                await manager.disconnect()
            }
        }
    }

    func testSyncAllContinuesAfterAnExistingFileCannotBeVerified() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let access = RecordingFileAccess(availability: { _ in .local }, requestDownload: { _ in },
            readFile: { url in
                if url.lastPathComponent == "a.mp3" { throw CocoaError(.fileReadNoPermission) }
                return try Data(contentsOf: url)
            })
        let store = RecordingStore(baseDirectory: directory, fileAccess: access)
        try await store.setup()
        let model = await DeviceModel(id: "test")
        let manager = DeviceManager(device: model)
        let transport = MockDeviceTransport()
        await manager.connect(via: transport)
        let bytes = Data([0xFF, 0xFB, 0xAA, 0xAA])
        try await store.storeRecording(hdaData: bytes,
            entry: manager.scopedEntry(FileEntry(filename: "a.hda", size: 4, md5: "bb8e5c306ef0dfbe6fa05803f2ed69ab")))
        transport.queueFrameResponse(command: .fileCount, sequence: 1, body: Data([0, 0, 0, 2]))
        var body = Data()
        for name in ["a.hda", "b.hda"] {
            body.append(Data([0, 0, 0, 5]) + Data(name.utf8) + Data([0, 0, 0, 4]))
            body.append(Data(repeating: 0, count: 6))
            body.append(name == "a.hda"
                ? Data([0xbb, 0x8e, 0x5c, 0x30, 0x6e, 0xf0, 0xdf, 0xbe, 0x6f, 0xa0, 0x58, 0x03, 0xf2, 0xed, 0x69, 0xab])
                : Data(repeating: 0, count: 16))
        }
        transport.queueFrameResponse(command: .fileList, sequence: 2, body: body)
        transport.queueFrameResponse(command: .transferFile, sequence: 3, body: bytes)
        let engine = SyncEngine(deviceManager: manager, store: store)
        let result = try await engine.syncAll()
        XCTAssertEqual(result.failed.map { $0.0 }, ["a.hda"])
        XCTAssertEqual(result.downloaded.map(\.filename), ["b.mp3"])
        XCTAssertEqual(transport.sentData.count, 3)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("a.mp3")), bytes)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("b.mp3")), bytes)
    }

    func testSameNamedImportsKeepLegacyAndBothRecorderIdentitiesInLocalAndSharedLibraries() async throws {
        for shared in [false, true] {
            let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let root = parent.appendingPathComponent("library")
            defer { try? FileManager.default.removeItem(at: parent) }
            let legacy = RecordingStore(baseDirectory: root)
            try await legacy.setup()
            let legacyBytes = Data([0xFF, 0xFB, 0x11, 0x11])
            let entry = FileEntry(filename: "recording.hda", size: 4, md5: "bb8e5c306ef0dfbe6fa05803f2ed69ab")
            try await legacy.storeRecording(hdaData: legacyBytes, entry: entry)
            let writer = try await SharedLibraryWriterIdentityStore(file: parent.appendingPathComponent("writer.json"),
                installationAnchor: "fixture").load()
            let session = try await RecordingLibrarySession.open(root: root, enable: shared,
                witnessDirectory: parent.appendingPathComponent("witness"), identity: { writer })
            let store = session.recordings
            let bytes = Data([0xFF, 0xFB, 0xAA, 0xAA])
            var sourceIDs: [String] = []
            var paths: [String] = []
            for serial in ["P1-test", "Mini-test", "P1-test"] {
                let manager = DeviceManager(device: await DeviceModel(id: "fixture"))
                let usb = MockDeviceTransport()
                usb.queueFrameResponse(command: .deviceInfo, sequence: 1, body: Data([1, 2, 3, 4]) + Data(serial.utf8))
                await manager.connect(via: usb)
                _ = try await manager.queryDeviceInfo()
                let sourceID = await manager.importSourceID
                let badges = await store.allImportedDeviceFilenames(sourceID: sourceID)
                let alreadyImported = sourceIDs.contains(sourceID)
                XCTAssertEqual(badges.contains(entry.filename), alreadyImported)
                if !alreadyImported {
                    usb.queueFrameResponse(command: .transferFile, sequence: 2, body: bytes)
                    usb.queueFrameResponse(command: .deleteFile, sequence: 3, body: Data([0]))
                }
                let engine = SyncEngine(deviceManager: manager, store: store)
                let result = try await engine.downloadFile(entry, deleteAfterDownload: true)
                if alreadyImported {
                    XCTAssertNil(result)
                    XCTAssertEqual(usb.sentData.count, 1)
                } else {
                    paths.append(try XCTUnwrap(result).filename)
                    sourceIDs.append(sourceID)
                    XCTAssertEqual(usb.sentData.compactMap { JensenFrame.decode(from: $0)?.command }, [.deviceInfo, .transferFile, .deleteFile])
                }
                await manager.disconnect()
            }
            XCTAssertEqual(Set(paths).count, 2)
            XCTAssertFalse(paths.contains("recording.mp3"))
            for path in paths { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), bytes) }
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("recording.mp3")), legacyBytes)
            let manager = DeviceManager(device: await DeviceModel(id: "fixture"))
            let usb = MockDeviceTransport()
            usb.queueFrameResponse(command: .deviceInfo, sequence: 1, body: Data([1, 2, 3, 4]) + Data("Mini-test".utf8))
            let changedBytes = Data([0xFF, 0xFB, 0x42, 0x42])
            usb.queueFrameResponse(command: .transferFile, sequence: 2, body: changedBytes)
            await manager.connect(via: usb)
            _ = try await manager.queryDeviceInfo()
            let mini = SyncEngine(deviceManager: manager, store: store)
            let changed = try await mini.downloadFile(FileEntry(filename: entry.filename, size: 4))
            let firstPath = try XCTUnwrap(paths.first)
            let miniPath = try XCTUnwrap(paths.dropFirst().first)
            XCTAssertEqual(changed?.filename, miniPath)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(firstPath)), bytes)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(miniPath)), changedBytes)

            let persisted = try await RecordingLibrarySession.open(root: root,
                witnessDirectory: parent.appendingPathComponent("witness"), identity: { writer })
            let badges = await persisted.recordings.allImportedDeviceFilenamesBySource()
            XCTAssertEqual(badges, Dictionary(uniqueKeysWithValues: sourceIDs.map { ($0, Set([entry.filename])) }))
        }
    }

    func testReplacingConnectionDuringImportBlocksAutoDeleteOnNewRecorder() async throws {
        actor ReplacingTransport: DeviceTransport {
            let manager: DeviceManager
            let replacement: MockDeviceTransport
            let bytes: Data
            init(manager: DeviceManager, replacement: MockDeviceTransport, bytes: Data) {
                self.manager = manager
                self.replacement = replacement
                self.bytes = bytes
            }
            func open() async throws {}
            func close() async {}
            func send(_ data: Data) async throws {}
            func receive(maxLength: Int) async throws -> Data {
                await manager.connect(via: replacement)
                return JensenFrame(command: .transferFile, sequence: 1, body: bytes).encode()
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecordingStore(baseDirectory: root)
        try await store.setup()
        let manager = DeviceManager(device: await DeviceModel(id: "fixture"))
        let second = MockDeviceTransport()
        let bytes = Data([0xFF, 0xFB, 0xAA, 0xAA])
        await manager.connect(via: ReplacingTransport(manager: manager, replacement: second, bytes: bytes))
        let originalID = await manager.importSourceID
        let engine = SyncEngine(deviceManager: manager, store: store)
        do {
            _ = try await engine.downloadFile(FileEntry(filename: "same.hda", size: 4), deleteAfterDownload: true)
            XCTFail("Auto-delete completed after a connection change")
        } catch HiDockError.noDevice {}
        XCTAssertTrue(second.sentData.isEmpty)
        let badges = await store.allImportedDeviceFilenamesBySource()
        XCTAssertEqual(badges, [originalID: ["same.hda"]])
    }

    func testMissingSerialAndStaleFileCannotDeleteOnReplacementConnection() async throws {
        let manager = DeviceManager(device: await DeviceModel(id: "same-model"))
        let old = MockDeviceTransport()
        await manager.connect(via: old)
        let entry = try await manager.scopedEntry(FileEntry(filename: "same.hda", size: 4))
        let replacement = MockDeviceTransport()
        await manager.connect(via: replacement)
        let sourceID = await manager.importSourceID
        XCTAssertNotEqual(entry.sourceID, sourceID)
        do {
            try await manager.deleteFile(entry: entry)
            XCTFail("A stale file was accepted for deletion")
        } catch HiDockError.noDevice {}
        XCTAssertTrue(replacement.sentData.isEmpty)
    }

    func testTranscriptStoreRoundTrip() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = TranscriptStore(baseDirectory: tmpDir)

        let transcript = Transcript(
            recordingFilename: "2026Mar30-172146-Rec00.hda",
            transcriptionModel: "parakeet-tdt-1.0",
            hasSpeakerLabels: true,
            segments: [
                .init(startTime: 0, endTime: 10, text: "Hello world", speakerID: "S1"),
                .init(startTime: 10, endTime: 20, text: "Hi there", speakerID: "S2"),
            ],
            speakerNames: ["S1": "Alice", "S2": "Bob"]
        )

        let mp3Name = "2026Mar30-172146-Rec00.mp3"
        try await store.save(transcript, mp3Filename: mp3Name)
        let hasSaved = await store.hasTranscript(for: mp3Name)
        XCTAssertTrue(hasSaved)

        let loaded = await store.transcript(for: mp3Name)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded!.segments.count, 2)
        XCTAssertEqual(loaded!.speakerNames["S1"], "Alice")

        // Test loadAll from fresh store
        let store2 = TranscriptStore(baseDirectory: tmpDir)
        try await store2.loadAll()
        let reloaded = await store2.transcript(for: mp3Name)
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(reloaded!.segments.count, 2)
    }

    func testTranscriptStoreSpeakerRename() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = TranscriptStore(baseDirectory: tmpDir)
        let mp3Name = "test.mp3"

        let transcript = Transcript(
            recordingFilename: "test.hda",
            transcriptionModel: "test",
            hasSpeakerLabels: true,
            segments: [.init(startTime: 0, endTime: 5, text: "Test", speakerID: "S1")],
            speakerNames: ["S1": "Speaker 1"]
        )

        try await store.save(transcript, mp3Filename: mp3Name)
        try await store.updateSpeakerNames(for: mp3Name, names: ["S1": "CEO"])

        let updated = await store.transcript(for: mp3Name)
        XCTAssertEqual(updated!.speakerNames["S1"], "CEO")
    }

    func testTranscriptStoreDelete() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = TranscriptStore(baseDirectory: tmpDir)
        let mp3Name = "test.mp3"

        let transcript = Transcript(
            recordingFilename: "test.hda",
            transcriptionModel: "test",
            hasSpeakerLabels: false,
            segments: [.init(startTime: 0, endTime: 5, text: "Test")]
        )

        try await store.save(transcript, mp3Filename: mp3Name)
        let hasIt = await store.hasTranscript(for: mp3Name)
        XCTAssertTrue(hasIt)

        try await store.delete(for: mp3Name)
        let gone = await store.hasTranscript(for: mp3Name)
        XCTAssertFalse(gone)
    }
}
