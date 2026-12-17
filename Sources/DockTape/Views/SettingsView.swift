// © 2026 High Gain Design. All rights reserved.

import SwiftUI
import HiDockKit

struct SettingsView: View {
    @Bindable var state: AppState
    @State private var storageMode: StorageMode = .icloud
    @State private var showLocationChangedAlert = false

    var body: some View {
        TabView(selection: $state.settingsTab) {
            generalSettings
                .tabItem { Label("General", systemImage: "gear") }
                .tag("general")

            SpeechSettingsView(isTranscribing: state.transcription.isTranscribing)
                .tabItem { Label("Speech", systemImage: "waveform") }
                .tag("speech")

            AISettingsView(health: state.summaryConnection)
                .tabItem { Label("AI", systemImage: "sparkles") }
                .tag("ai")

            TemplateSettingsView(state: state)
                .tabItem { Label("Templates", systemImage: "doc.plaintext") }
                .tag("templates")

            if let device = state.device.model, let settings = device.settings {
                deviceSettings(settings, on: state.device)
                    .id(ObjectIdentifier(state.device))
                    .tabItem { Label("Device", systemImage: "waveform") }
                    .tag("device")
            }

            aboutView
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag("about")
        }
        .frame(width: 450)
        .onAppear {
            let raw = UserDefaults.standard.string(forKey: "storageMode") ?? "icloud"
            storageMode = StorageMode(rawValue: raw) ?? .icloud
        }
        .alert("Storage Location Changed", isPresented: $showLocationChangedAlert) {
            Button("OK") {}
        } message: {
            Text("DockTape will now look for recordings in the new location. Your existing recordings are not moved — use Finder to move them if needed.")
        }
    }

    private var generalSettings: some View {
        Form {
            Section("Sync") {
                Toggle("Auto-sync clock on connect", isOn: $state.autoSyncClock)
                Toggle("Auto-delete from device after download", isOn: $state.autoDeleteAfterDownload)
            }

            Section("Storage Location") {
                Picker("Store recordings in", selection: Binding(
                    get: { storageMode },
                    set: { mode in
                        storageMode = mode
                        handleStorageModeChange(mode)
                    }
                )) {
                    Text("iCloud Drive").tag(StorageMode.icloud)
                    Text("This Mac").tag(StorageMode.local)
                    Text("Custom Folder\u{2026}").tag(StorageMode.custom)
                }
                .disabled(isProcessing)

                if isProcessing {
                    Label("Can't change while processing is in progress.", systemImage: "hourglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if state.isICloudUnavailable {
                    Label("iCloud Drive is not available. Using local storage.", systemImage: "exclamationmark.icloud")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Text(state.library.store.baseDirectory.path(percentEncoded: false))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Section("Shared Library") {
                sharedLibrarySettings
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var sharedLibrarySettings: some View {
        if state.sharedLibrary.hasInterruptedSetup && state.sharedLibrary.phase != .connecting {
            Button("Finish Enabling Shared Library") {
                let library = state.library
                Task { _ = await state.enableSharedLibrary(for: library) }
            }
                .disabled(isProcessing)
            Text("Setup was interrupted on this Mac. Finish here before joining from another Mac. Recordings stay in place.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            switch state.sharedLibrary.phase {
            case .legacy:
                Button("Enable Shared Library") {
                    let library = state.library
                    Task { _ = await state.enableSharedLibrary(for: library) }
                }
                    .disabled(isProcessing)
                Text("Use a DockTape build with shared-library support on every Mac sharing this folder. Recordings stay in place.")
                    .font(.caption).foregroundStyle(.secondary)
            case .connecting:
                HStack { ProgressView().controlSize(.small); Text("Opening shared library…") }
            case .ready:
                Label("Shared library enabled", systemImage: "checkmark.circle")
                Text("Independent edits are combined. Audio deletion waits for all participating Macs.")
                    .font(.caption).foregroundStyle(.secondary)
            case .readOnly:
                Label("Read-only on this Mac", systemImage: "lock")
                Button("Join Shared Library") {
                    Task {
                        do { try await state.sharedLibrary.requestAccess(); await state.refreshAll() }
                        catch { state.sharedLibrary.message = error.localizedDescription }
                    }
                }.disabled(isProcessing)
                Text("Keep the other participating Macs running until this Mac is ready to make changes.")
                    .font(.caption).foregroundStyle(.secondary)
            case .failed:
                Button("Retry Shared Library") {
                    Task {
                        do { try await state.setup() }
                        catch { state.sharedLibrary.message = error.localizedDescription }
                    }
                }.disabled(isProcessing)
            }
        }
        if state.sharedLibrary.coordinator != nil {
            Button("Review Shared Library…") { state.sharedLibrary.showsReview = true }
        }
        if let message = state.sharedLibrary.message { Text(message).font(.caption).foregroundStyle(.red) }
        Text("For Dropbox, choose a folder managed by its desktop app. Readable transcripts and summaries stay alongside the recordings.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func deviceSettings(_ settings: DeviceSettings, on session: DeviceState) -> some View {
        Form {
            DeviceSettingsSection(settings: settings) { updated in
                Task { await state.updateDeviceSettings(updated, on: session) }
            }
        }
        .formStyle(.grouped)
    }

    private var aboutView: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text("DockTape")
                .font(.title.bold())
            Text("HiDock Manager")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Text("Import HiDock recordings and transcribe on this Mac or with your chosen speech provider. Summaries use your chosen local or cloud provider.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)

            Spacer().frame(height: 8)

            Text("© 2026 High Gain Design. All rights reserved.")
                .font(.caption2)
                .foregroundStyle(.quaternary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var isProcessing: Bool {
        state.transcription.isTranscribing || state.summarization.isSummarizing || state.device.isDeviceBusy || state.sharedLibrary.isBusy
    }

    private func handleStorageModeChange(_ mode: StorageMode) {
        if mode == .custom {
            chooseCustomLocation()
        } else {
            Task {
                showLocationChangedAlert = await state.switchStorageLocation(to: mode)
                if !showLocationChangedAlert {
                    let raw = UserDefaults.standard.string(forKey: "storageMode") ?? "icloud"
                    storageMode = StorageMode(rawValue: raw) ?? .icloud
                }
            }
        }
    }

    private func chooseCustomLocation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Select where to store downloaded recordings"

        if panel.runModal() == .OK, let url = panel.url {
            Task {
                showLocationChangedAlert = await state.switchStorageLocation(to: .custom, customURL: url)
                if !showLocationChangedAlert {
                    let raw = UserDefaults.standard.string(forKey: "storageMode") ?? "icloud"
                    storageMode = StorageMode(rawValue: raw) ?? .icloud
                }
            }
        } else {
            // User cancelled — revert picker to previous mode
            let raw = UserDefaults.standard.string(forKey: "storageMode") ?? "icloud"
            storageMode = StorageMode(rawValue: raw) ?? .icloud
        }
    }
}
