// © 2026 High Gain Design. All rights reserved.

import AppKit
import HiDockKit
import HiDockKitUSB

extension DockTapeImportTests {
    // Answer the actual device handshake. Hold a single audio read until the
    // session closes so that unplug and cancellation are deterministic.
    private actor Recorder: DeviceTransport {
        let serial: String
        var openCount = 0
        var closeCount = 0
        var waitingForAudio = false
        var commands: [JensenCommand] = []
        private var request: JensenFrame?
        private var read: CheckedContinuation<Data, Error>?

        let openGate: ReadGate?

        init(_ serial: String, openGate: ReadGate? = nil) {
            self.serial = serial
            self.openGate = openGate
        }
        func open() async throws {
            openCount += 1
            if let openGate { await openGate.wait() }
        }
        func close() async {
            closeCount += 1
            read?.resume(throwing: TransportError.deviceNotFound)
            read = nil
        }
        func send(_ data: Data) throws {
            guard let frame = JensenFrame.decode(from: data) else { throw Failure(description: "Malformed request") }
            commands.append(frame.command)
            request = frame
        }
        func receive(maxLength: Int) async throws -> Data {
            guard let frame = request else { throw Failure(description: "Read before send") }
            let bytes: Data
            switch frame.command {
            case .deviceInfo: bytes = Data([1, 0, 0, 0]) + Data(serial.utf8)
            case .battery: bytes = Data([0, 80])
            case .cardInfo, .getSettings: bytes = Data(repeating: 0, count: 12)
            case .fileCount: bytes = Data(repeating: 0, count: 4)
            case .setTime: bytes = Data()
            case .transferFile:
                waitingForAudio = true
                return try await withCheckedThrowingContinuation { read = $0 }
            default: throw Failure(description: "Unexpected mock device command: \(frame.command)")
            }
            return JensenFrame(command: frame.command, sequence: frame.sequence, body: bytes).encode()
        }
    }

    @MainActor
    static func multiDeviceChecks(root: URL) async throws {
        typealias Attachment = USBDeviceMonitor.USBDevice
        let p1 = Attachment(vendorID: DeviceConstants.vendorIDActions, productID: DeviceConstants.pidP1,
                            id: 11, locationID: 1, address: 1)
        let mini = Attachment(vendorID: DeviceConstants.vendorIDHiDockUSB, productID: DeviceConstants.pidHiDockP1MiniUSB,
                              id: 22, locationID: 2, address: 2)
        let openGate = ReadGate()
        let left = Recorder("synthetic-P1", openGate: openGate), right = Recorder("synthetic-P1-Mini")
        let state = AppState(baseDirectory: root, makeTransport: { $0.id == p1.id ? left : right })
        try await state.library.setup()
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(description: message) }
        }
        func awaitState(_ ready: @MainActor () async -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !(await ready()) {
                try require(ContinuousClock.now < deadline, "Timed out waiting for attachment transition")
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        state.reconcileDevices([mini])
        try await awaitState { state.device.isConnected && !state.isConnecting }
        let first = state.device
        state.reconcileDevices([p1, mini])
        try require(state.device === first && state.attachedDevices.count == 2, "An arriving recorder must preserve the active session")
        state.reconcileDevices([mini])
        try require(state.device === first && state.device.isConnected, "Unplugging an idle recorder must preserve the session")
        state.reconcileDevices([mini, p1])
        state.selectDevice(mini)
        first.model?.files = [FileEntry(filename: "synthetic.hda", size: 256)]
        let controller = MainWindowController(appState: state)
        guard let window = controller.window else { throw Failure(description: "Missing main window") }
        defer { controller.close() }
        window.orderBack(nil)
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        window.setContentSize(NSSize(width: 1040, height: 610))
        window.displayIfNeeded()
        let chosenFrame = window.frame
        try require(chosenFrame.height >= 610, "The main window must accept a normal user-selected height")

        func checkWindow(_ phase: String) async throws {
            // Let SwiftUI invalidate its hosting constraints and AppKit apply them.
            try await Task.sleep(for: .milliseconds(150))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try require(window.frame.equalTo(chosenFrame), "Window changed during \(phase): \(chosenFrame) → \(window.frame)")
        }

        state.selectDevice(p1)
        try await awaitState { await openGate.waiting }
        try await checkWindow("recorder handshake")
        await openGate.release()
        try await awaitState { state.device.isConnected && !state.isConnecting }
        try require(state.activeDeviceID == p1.id && state.selectedView == .device, "Manual selection must open the requested recorder")
        try await checkWindow("manual switch")
        let selected = state.device
        let file = FileEntry(filename: "unplug-during-import.hda", size: 256)
        let job = Task { await state.downloadFile(file, on: selected) }
        try await awaitState { await left.waitingForAudio }
        state.selectDevice(mini)
        try require(state.device === selected, "A manual switch must wait while a transfer owns the recorder")
        state.reconcileDevices([mini])
        try await awaitState { state.device.isConnected && !state.isConnecting }
        await job.value
        try await checkWindow("automatic failover")
        try require(state.activeDeviceID == mini.id && state.device.model?.serialNumber == "synthetic-P1-Mini",
                    "Removing the active recorder must open the attached peer without a second attach event")
        try require(await right.openCount == 2, "Peer was reopened exactly once")
        let peerCommands = await right.commands
        try require(!peerCommands.contains(.transferFile) && !peerCommands.contains(.deleteFile), "An interrupted operation must stay bound to its source")
        try require(state.errorMessage == nil && !state.device.isDeviceBusy, "Stale completion must leave the new recorder usable")
        state.reconcileDevices([])
        try await awaitState { await right.closeCount == 2 }
        try require(state.activeDeviceID == nil && state.selectedView == .allRecordings, "Last unplug clears the active recorder")
        print("Multi-device session checks passed, including window geometry during connection, manual selection, inactive detach and unplug during a real import path.")
    }
}
