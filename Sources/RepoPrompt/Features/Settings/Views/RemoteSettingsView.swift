import AppKit
import CoreImage
import RepoPromptRemoteProtocol
import SwiftUI

struct RemoteSettingsView: View {
    @ObservedObject private var gateway: RemoteGatewayController
    @ObservedObject private var availability: RemoteAvailabilityController
    @State private var showingStorageReset = false
    private let onAppearConfigure: () -> Void

    init(
        gateway: RemoteGatewayController,
        onAppearConfigure: @escaping () -> Void = {}
    ) {
        _gateway = ObservedObject(wrappedValue: gateway)
        _availability = ObservedObject(wrappedValue: gateway.availabilityController)
        self.onAppearConfigure = onAppearConfigure
    }

    private static let authorityLevels: [RemoteAuthorityLevel] = [
        .observe, .respond, .control, .danger
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                gatewaySection
                if !gateway.pairedDevices.isEmpty {
                    pairedDevicesSection
                }
                pairingSection
                authorizationSection
                workspaceVoiceSection
                availabilitySection
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            onAppearConfigure()
            availability.refreshLaunchAtLoginStatus()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Connect your devices")
                .font(.largeTitle.weight(.semibold))
            Text("Connect RepoPrompt Remote to this Mac. Your Mac remains in control of its projects and agents.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var gatewaySection: some View {
        GroupBox("Remote access") {
            VStack(alignment: .leading, spacing: 14) {
                Toggle("Enable Remote", isOn: Binding(
                    get: { gateway.isEnabled },
                    set: { enabled in
                        Task { await gateway.setEnabled(enabled) }
                    }
                ))
                if gateway.isEnabled {
                    LabeledContent("Listener", value: listenerStatus)
                }
                if gateway.pairedDevices.count == 1, let device = gateway.pairedDevices.first,
                   let peer = gateway.irohDiagnostics.peers[device.id], peer.readiness == .connected, peer.path != .unknown
                {
                    LabeledContent("Iroh path") {
                        Text(peer.path.rawValue.replacingOccurrences(of: "_", with: " ").capitalized)
                    }
                }

                LabeledContent("Status") {
                    Text(gatewayStatus)
                        .foregroundStyle(gateway.isPhoneConnected ? Color.green : Color.secondary)
                }
                if gateway.isEnabled, !gateway.isRunning {
                    Button("Retry starting Remote") {
                        Task { await gateway.setEnabled(true) }
                    }
                }

                if let error = gateway.lastError, !error.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            .padding(8)
        }
    }

    private var listenerStatus: String {
        switch gateway.irohDiagnostics.state {
        case "starting": "Starting…"
        case "degraded": "Degraded · Retrying"
        default: gateway.isRunning ? "Ready" : "Unavailable"
        }
    }

    private var gatewayStatus: String {
        if gateway.isPaired {
            let count = gateway.irohDiagnostics.peers.values.count(where: { $0.readiness == .connected })
            return count == 0 ? "Paired" : "\(count) connected"
        }
        return switch gateway.pairingStatus {
        case .storageUnavailable: "Pairing storage unavailable"
        case .storageUnreadable: "Pairing storage unreadable"
        case .attemptExpired: "Pairing attempt expired"
        case .codeExpired: "Pairing code expired"
        case .credentialExpired: "Pairing expired"
        case .pending: "Pairing pending"
        case .paired: "Paired"
        case .idle, .codeReady:
            if gateway.isRunning {
                "Ready for pairing"
            } else if gateway.isEnabled {
                "Waiting for listener"
            } else {
                "Disabled"
            }
        }
    }

    private var pairedDevicesSection: some View {
        GroupBox("Paired devices") {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(gateway.pairedDevices) { device in
                    if device.id != gateway.pairedDevices.first?.id { Divider() }
                    RemoteDeviceRow(device: device, gateway: gateway)
                }
                if gateway.isRunning, gateway.isPaired, gateway.phoneReadiness == .offline {
                    Text("Open RepoPrompt Remote on a paired device to reconnect and finish syncing.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)
        }
    }

    private var pairingSection: some View {
        GroupBox("Pair a device") {
            VStack(alignment: .leading, spacing: 14) {
                if case .storageUnavailable = gateway.pairingStatus {
                    Text("Unlock this Mac’s Keychain and retry loading pairing.")
                        .foregroundStyle(.secondary)
                    Button("Retry Keychain") { gateway.retryPairingStorage() }
                } else if case .storageUnreadable = gateway.pairingStatus {
                    Text("This Mac can’t read its saved pairings. Reset pairing storage to generate a new code.")
                        .foregroundStyle(.secondary)
                    Button("Reset pairing storage", role: .destructive) { showingStorageReset = true }
                        .confirmationDialog("Reset Remote pairing storage?", isPresented: $showingStorageReset) {
                            Button("Reset pairing storage", role: .destructive) {
                                gateway.resetUnreadablePairingStorage()
                            }
                        } message: {
                            Text("All saved pairings will be removed. Each device will need a new code.")
                        }
                } else if case let .pending(deviceName, expiresAt) = gateway.pairingStatus {
                    Text("Waiting for \(deviceName) to save and confirm pairing. Reopen RepoPrompt Remote on that device to resume.")
                        .foregroundStyle(.secondary)
                    LabeledContent("Attempt expires") { Text(expiresAt, style: .timer).monospacedDigit() }
                    Button("Cancel pairing") { gateway.cancelPairing() }
                    Button("Generate new code") {
                        gateway.refreshPairingAdvertisement()
                    }
                    .disabled(!gateway.isRunning)
                } else if let pairingCode = gateway.pairingCode {
                    HStack(alignment: .top, spacing: 20) {
                        PairingQRCodeView(payload: pairingCode)
                            .frame(width: 220, height: 220)
                            .padding(10)
                            .background(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 10) {
                            Text("Scan this code with RepoPrompt Remote")
                                .font(.headline)
                            Text("Use the current RepoPrompt Remote app to scan this single-use code.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if case let .codeReady(expiresAt) = gateway.pairingStatus {
                                LabeledContent("Code expires") { Text(expiresAt, style: .timer).monospacedDigit() }
                            }
                            HStack {
                                Button("Generate new code") {
                                    gateway.refreshPairingAdvertisement()
                                }
                                Button("Copy pairing link") {
                                    copyPairingLink()
                                }
                                .disabled(gateway.pairingCode == nil)
                            }
                            Button("Cancel pairing") { gateway.cancelPairing() }
                        }
                    }
                } else {
                    Group {
                        if gateway.pairingStatus == .codeExpired || gateway.pairingStatus == .attemptExpired {
                            Text("Pairing expired. Generate a new code to try again.")
                        } else if !gateway.isEnabled {
                            Text("Enable Remote to generate a code.")
                        } else {
                            Text("Generate a single-use code for each device you want to add.")
                        }
                    }
                    .foregroundStyle(.secondary)
                    Button(gateway.isPaired ? "Add another device" : "Generate pairing code") {
                        gateway.refreshPairingAdvertisement()
                    }
                    .disabled(!gateway.isRunning)
                }
            }
            .padding(8)
        }
    }

    private var authorizationSection: some View {
        GroupBox("Default authorization") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Default authority", selection: Binding(
                    get: { gateway.defaultAuthority },
                    set: { gateway.defaultAuthority = $0 }
                )) {
                    ForEach(Self.authorityLevels, id: \.rawValue) { level in
                        Text(authorityTitle(level)).tag(level)
                    }
                }
                .pickerStyle(.menu)

                Text("All paired devices use this setting. Observe is read-only. Respond adds answers and one-time approvals, and Control adds run commands. Danger also permits changes to Codex tool settings for the entire Mac. Worktree merges, permission grants, and persistent approvals stay on the Mac. Push notifications are currently unavailable.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
        }
    }

    private var workspaceVoiceSection: some View {
        GroupBox("Workspace Voice") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Workspace Voice sends microphone audio from a paired device to OpenAI through Codex. It can also send workspace tool results to OpenAI, including file contents, chat transcripts, and settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if gateway.isPaired {
                    Text("Allow OpenAI data sharing for")
                        .font(.headline)
                    ForEach(gateway.pairedDevices.filter { !$0.isExpired }) { device in
                        Toggle(device.nickname, isOn: Binding(
                            get: { gateway.allowsWorkspaceVoiceDataSharing(deviceID: device.id) },
                            set: { gateway.setWorkspaceVoiceDataSharing($0, deviceID: device.id) }
                        ))
                    }
                } else {
                    Text("Pair a device to allow OpenAI data sharing for Workspace Voice.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)
        }
    }

    private var availabilitySection: some View {
        GroupBox("Desktop availability") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Launch RepoPrompt at login", isOn: Binding(
                    get: { availability.launchAtLoginEnabled },
                    set: { availability.setLaunchAtLogin($0) }
                ))

                LabeledContent("Active-run sleep policy") {
                    Text(availability.preventsIdleSleepForActiveRun ? "Keeping Mac awake" : "Not asserted")
                        .foregroundStyle(availability.preventsIdleSleepForActiveRun ? .green : .secondary)
                }

                Text("The Mac stays awake only while an agent is opening, working, blocked, or waiting for input.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let error = availability.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            .padding(8)
        }
    }

    private func copyPairingLink() {
        guard let pairingCode = gateway.pairingCode else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pairingCode, forType: .string)
    }

    private func authorityTitle(_ level: RemoteAuthorityLevel) -> String {
        switch level {
        case .observe: "Observe (read-only)"
        case .respond: "Respond"
        case .control: "Control"
        case .danger: "Danger"
        }
    }
}

private struct RemoteDeviceRow: View {
    let device: RemotePairedDevice
    @ObservedObject var gateway: RemoteGatewayController
    @State private var editing = false
    @State private var nickname = ""
    @State private var renameError: String?
    @State private var confirmingRemoval = false
    @FocusState private var focused: Bool

    private var status: String {
        if device.isExpired { return "Expired" }
        return switch gateway.irohDiagnostics.peers[device.id]?.readiness ?? .offline {
        case .offline: "Offline"
        case .syncing: "Syncing"
        case .connected: "Connected"
        case .legacyActive: "Active (legacy)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if editing {
                    TextField("Device nickname", text: $nickname)
                        .focused($focused)
                        .onSubmit(save)
                        .onAppear { focused = true }
                    Button("Save", action: save)
                    Button("Cancel") { editing = false }
                } else {
                    Text(device.nickname).font(.headline).lineLimit(2)
                    Spacer()
                    Button("Rename") {
                        nickname = device.nickname
                        renameError = nil
                        editing = true
                    }
                    Button("Unpair", role: .destructive) { confirmingRemoval = true }
                        .confirmationDialog("Unpair \(device.nickname)?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                            Button("Unpair", role: .destructive) { gateway.revokePairedDevice(id: device.id) }
                        } message: {
                            Text("This device will need a new code to reconnect.")
                        }
                }
            }
            if editing, let renameError {
                Text(renameError).foregroundStyle(.red)
            }
            HStack {
                Text(status)
                if !device.isExpired {
                    Text("· Expires \(device.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private func save() {
        do {
            try gateway.renameDevice(id: device.id, nickname: nickname)
            editing = false
        } catch {
            renameError = error.localizedDescription
        }
    }
}

private struct PairingQRCodeView: NSViewRepresentable {
    let payload: String

    private static let imageCache = NSCache<NSString, NSImage>()
    private static let imageContext = CIContext()

    func makeCoordinator() -> Coordinator {
        Coordinator(payload: payload)
    }

    func makeNSView(context: Context) -> NSImageView {
        let imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.image = Self.image(for: payload)
        return imageView
    }

    func updateNSView(_ imageView: NSImageView, context: Context) {
        guard context.coordinator.payload != payload else { return }
        context.coordinator.payload = payload
        imageView.image = Self.image(for: payload)
    }

    final class Coordinator {
        var payload: String

        init(payload: String) {
            self.payload = payload
        }
    }

    private static func image(for payload: String) -> NSImage? {
        let cacheKey = payload as NSString
        if let cached = imageCache.object(forKey: cacheKey) {
            return cached
        }

        let filter = CIFilter(name: "CIQRCodeGenerator")
        filter?.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter?.setValue("Q", forKey: "inputCorrectionLevel")
        guard let output = filter?.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = imageContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: 220, height: 220))
        imageCache.setObject(image, forKey: cacheKey)
        return image
    }
}
