// © 2026 High Gain Design. All rights reserved.

import SwiftUI
import HiDockKit
import HiDockKitUSB

private enum SidebarRow: Hashable {
    case library(SidebarSelection)
    case recorder(USBDeviceMonitor.USBDevice.ID)
}

struct SidebarView: View {
    @Bindable var state: AppState

    @State private var renamingFolder: FolderSelection? = nil
    @State private var renameText: String = ""
    @State private var isCreatingFolder: Bool = false
    @State private var newFolderName: String = ""

    var body: some View {
        VStack(spacing: 0) {
            List(selection: sidebarSelection) {
                Section(header: libraryHeader) {
                    Label {
                        HStack {
                            Text("All Recordings")
                            Spacer()
                            if state.library.recordings.count > 0 {
                                Text("\(state.library.recordings.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary)
                                    .clipShape(Capsule())
                            }
                        }
                    } icon: {
                        Image(systemName: "folder")
                    }
                    .tag(SidebarRow.library(.allRecordings))
                    .dropDestination(for: RecordingSelection.self) { selections, _ in
                        Task {
                            for selection in selections { await state.moveRecording(selection: selection, toFolder: nil) }
                        }
                        return true
                    }

                    ForEach(state.library.folderSelections) { selection in
                        let folder = selection.name
                        Label {
                            HStack {
                                if renamingFolder == selection {
                                    TextField("Folder name", text: $renameText)
                                        .textFieldStyle(.roundedBorder)
                                        .onSubmit { commitRename(selection: renamingFolder ?? selection) }
                                        .onExitCommand { renamingFolder = nil }
                                } else {
                                    Text(folder)
                                }
                                Spacer()
                                let count = state.library.recordings.filter { $0.folder == folder }.count
                                if count > 0 {
                                    Text("\(count)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.quaternary)
                                        .clipShape(Capsule())
                                }
                            }
                        } icon: {
                            Image(systemName: "folder")
                        }
                        .tag(SidebarRow.library(.folder(folder)))
                        .contextMenu {
                            Button("Rename...") {
                                renameText = folder
                                renamingFolder = selection
                            }
                            Divider()
                            Button("Delete Folder", role: .destructive) {
                                Task { await state.deleteFolder(selection: selection) }
                            }
                        }
                        .dropDestination(for: RecordingSelection.self) { recordings, _ in
                            Task {
                                for recording in recordings { await state.moveRecording(selection: recording, toFolder: selection) }
                            }
                            return true
                        }
                    }

                    Button {
                        isCreatingFolder = true
                        newFolderName = ""
                    } label: {
                        Label("New Folder", systemImage: "folder.badge.plus")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("New Folder")
                }

                if !state.attachedDevices.isEmpty {
                    Section("Devices") {
                        ForEach(state.attachedDevices, id: \.id) { recorder in
                            recorderRow(recorder)
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            if let progress = state.syncProgress {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress)
                        .tint(.blue)
                        .controlSize(.small)
                    Text(state.statusMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.blue.opacity(0.05))
            }

            if state.sharedLibrary.phase == .connecting {
                HStack { ProgressView().controlSize(.small); Text("Opening shared library…").font(.caption) }.padding(8)
            } else if state.sharedLibrary.phase == .readOnly {
                Label("Shared library: read-only", systemImage: "lock").font(.caption).foregroundStyle(.secondary).padding(8)
            } else if state.sharedLibrary.phase == .failed {
                Label("Shared library needs attention in Settings", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).padding(8)
            }
            Divider()
            deviceStatusBar
        }
        .frame(minWidth: 200)
        .alert("New Folder", isPresented: $isCreatingFolder) {
            TextField("Folder name", text: $newFolderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                guard !newFolderName.isEmpty else { return }
                Task {
                    do { try await state.library.createFolder(named: newFolderName) }
                    catch { state.errorMessage = error.localizedDescription }
                }
            }
        } message: {
            Text("Enter a name for the new folder.")
        }
        .background {
            DeviceInfoPresenter(state: state, session: state.device)
                .id(ObjectIdentifier(state.device))
        }
    }

    private func recorderRow(_ recorder: USBDeviceMonitor.USBDevice) -> some View {
        let isActive = state.activeDeviceID == recorder.id
        let sameModel = state.attachedDevices.filter { $0.model == recorder.model }
        return Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(sameModel.count > 1 ? recorder.displayLabel : "HiDock \(recorder.model.rawValue)")
                if isActive {
                    Group {
                        if state.device.isConnected {
                            Text("Active · \(state.device.files.count) files")
                        } else {
                            Text(state.isConnecting ? "Connecting…" : "Select to retry")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: isActive && state.device.isConnected ? "checkmark.circle.fill" : "waveform")
        }
        .tag(SidebarRow.recorder(recorder.id))
        .disabled(!isActive && state.device.isDeviceBusy)
    }

    private var sidebarSelection: Binding<SidebarRow?> {
        Binding {
            if state.selectedView == .device {
                // Keep a failed connection selectable so clicking it retries.
                guard state.device.isConnected || state.isConnecting else { return nil }
                return state.activeDeviceID.map(SidebarRow.recorder)
            }
            return .library(state.selectedView)
        } set: { row in
            switch row {
            case .library(let view):
                state.selectSidebar(view)
            case .recorder(let id):
                if let recorder = state.attachedDevices.first(where: { $0.id == id }) {
                    state.selectDevice(recorder)
                }
            case nil:
                break
            }
        }
    }

    private var libraryHeader: some View {
        HStack {
            Text("Library")
            Spacer()
            if state.sharedLibrary.coordinator != nil {
                if state.sharedLibrary.message != nil {
                    Button("Needs Review") { state.sharedLibrary.showsReview = true }
                        .font(.caption).buttonStyle(.borderless)
                        .help(state.sharedLibrary.message ?? "Review shared library")
                }
                Button { state.sharedLibrary.showsReview = true } label: { Image(systemName: "arrow.triangle.branch") }
                    .buttonStyle(.borderless).help("Review Shared Library")
                    .accessibilityLabel("Review Shared Library")
            }
        }
    }

    private func commitRename(selection: FolderSelection) {
        let newName = renameText.trimmingCharacters(in: .whitespaces)
        renamingFolder = nil
        guard !newName.isEmpty, newName != selection.name else { return }
        Task {
            await state.renameFolder(selection: selection, to: newName)
        }
    }

    // MARK: - Device Status Bar

    @ViewBuilder
    private var deviceStatusBar: some View {
        let session = state.device
        if session.isConnected, let device = session.model {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(.green).frame(width: 8, height: 8)
                        .accessibilityLabel("Connected")
                    Text("HiDock \(device.model.rawValue)")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Button {
                        session.showDeviceInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Device Info")
                }

                if let battery = device.battery {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Image(systemName: battery.isCharging ? "bolt.fill" : "battery.100")
                                .font(.caption2).foregroundStyle(DeviceColors.batteryColor(battery.level))
                            Text("Battery").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(battery.level)%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        ProgressView(value: Double(battery.level), total: 100)
                            .tint(DeviceColors.batteryColor(battery.level)).controlSize(.small)
                            .accessibilityLabel("Battery level")
                            .accessibilityValue("\(battery.level) percent")
                    }
                }

                if let card = device.cardInfo, card.isInserted {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Image(systemName: "internaldrive")
                                .font(.caption2).foregroundStyle(DeviceColors.storageColor(card.usagePercent))
                            Text("Storage").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            let freeGB = Double(card.freeBytes) / 1_073_741_824
                            let totalGB = Double(card.totalBytes) / 1_073_741_824
                            Text(String(format: "%.1f / %.1f GB", freeGB, totalGB))
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        ProgressView(value: card.usagePercent, total: 100)
                            .tint(DeviceColors.storageColor(card.usagePercent)).controlSize(.small)
                            .accessibilityLabel("Storage used")
                            .accessibilityValue(String(format: "%.0f percent", card.usagePercent))
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        } else {
            HStack(spacing: 6) {
                Circle().fill(.secondary.opacity(0.5)).frame(width: 8, height: 8)
                    .accessibilityLabel("Disconnected")
                Text(state.attachedDevices.isEmpty ? "No device connected" : state.statusMessage)
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
    }
}

private struct DeviceInfoPresenter: View {
    let state: AppState
    @Bindable var session: DeviceState

    var body: some View {
        Color.clear
            .sheet(isPresented: $session.showDeviceInfo) {
                NavigationStack {
                    DeviceInfoView(state: state, session: session)
                }
            }
    }
}
