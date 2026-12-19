import ServiceManagement
import SwiftUI

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static var requiresApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static var statusName: String {
        switch SMAppService.mainApp.status {
        case .notRegistered: "notRegistered"
        case .enabled: "enabled"
        case .requiresApproval: "requiresApproval"
        case .notFound: "notFound"
        @unknown default: "unknown"
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            guard service.status != .enabled else { return }
            try service.register()
        } else {
            guard service.status != .notRegistered else { return }
            try service.unregister()
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

enum MenuBarIcon {
    static let visibleKey = "showMenuBarIcon"

    static func show() {
        UserDefaults.standard.set(true, forKey: visibleKey)
    }
}

struct SettingsView: View {
    let model: MixerModel
    @AppStorage(MenuBarIcon.visibleKey) private var showsMenuBarIcon = true
    @State private var journalBytes: UInt64 = 0

    private var launchBinding: Binding<Bool> {
        Binding(
            get: { model.launchAtLogin },
            set: { model.setLaunchAtLogin($0) }
        )
    }

    private var softClipBinding: Binding<Bool> {
        Binding(
            get: { model.softClip },
            set: { model.softClip = $0 }
        )
    }

    private var limitBoostBinding: Binding<Bool> {
        Binding(
            get: { model.limitBoost },
            set: { model.limitBoost = $0 }
        )
    }

    private var perAppOutputBinding: Binding<Bool> {
        Binding(
            get: { model.perAppOutput },
            set: { model.perAppOutput = $0 }
        )
    }

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: launchBinding)
                if let notice = model.loginItemNotice {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("Open") { LoginItem.openSystemSettings() }
                            .font(.caption)
                    }
                }
                Toggle("Show toolbar icon", isOn: $showsMenuBarIcon)
                Text("When the icon is hidden, open Buried Anchor again from Finder or Spotlight to bring it back.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("General")
            }

            Section {
                Toggle("Limit peaks when boosting", isOn: limitBoostBinding)
                Text(
                    "Turns the controlled mix down briefly when a boosted peak would clip. "
                        + "Acts only while an app is above 100%, and then delays controlled apps by "
                        + "\(BoostLimiter.lookaheadMilliseconds) ms."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Toggle("Soft saturation", isOn: softClipBinding)
                Text(
                    "Soft saturation rounds off the controlled mix above 70% of full scale, "
                        + "including signals below clipping. With both on, the limiter works first. "
                        + "With both off, peaks are clipped at full scale. "
                        + "This affects controlled apps only."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Toggle("Per-app output (experimental)", isOn: perAppOutputBinding)
                Text(
                    "Adds an Output menu to each app's right-click menu. "
                        + "Not yet verified on hardware; off, every app uses the system default output."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Output")
            }

            Section {
                LabeledContent("Journal", value: Self.byteCount(journalBytes))
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(
                        "Always on. Records source, device and capture events for troubleshooting; "
                            + "no audio is stored. Rotates automatically at about 10 MB."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Show in Finder") { DiagnosticLog.revealInFinder() }
                        .font(.caption)
                }
            } header: {
                Text("Diagnostics")
            }

            Section {
                LabeledContent("Version", value: Self.version)
                LabeledContent("System audio", value: model.permission.isGranted ? "Allowed" : "Not allowed")
                if !model.permission.isGranted {
                    HStack {
                        Spacer(minLength: 0)
                        Button("Open Privacy Settings") { AudioCapturePermission.openSystemSettings() }
                            .font(.caption)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            model.refreshSettingsState()
            journalBytes = DiagnosticLog.bytesOnDisk()
        }
    }

    private static func byteCount(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}
