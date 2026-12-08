import SwiftUI
import Sparkle

/// Update checks, with Sparkle. On its second launch FluidCraft asks once whether to check
/// automatically (Sparkle's own question); FluidCraft › Check for Updates… checks at any time. A
/// check downloads the list of releases (appcast.xml) from FluidCraft's GitHub releases and sends
/// nothing about the Mac or its cases. An update is installed only when it carries a valid
/// signature from FluidCraft's signing key (SUPublicEDKey) and passes Sparkle's code-signature check.
///
/// Builds without a feed or key in their Info.plist (`swift run`, tests) and runs driven by
/// FLUIDCRAFT_SCRIPT have no updater.
@Observable
final class Updates {
    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?
    /// Check for Updates… is possible now (not while a check is running).
    var canCheck = false

    init() {
        let info = Bundle.main.infoDictionary ?? [:]
        guard info["SUFeedURL"] != nil, info["SUPublicEDKey"] != nil,
              ProcessInfo.processInfo.environment["FLUIDCRAFT_SCRIPT"] == nil else {
            controller = nil
            return
        }
        let c = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        controller = c
        observation = c.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let can = updater.canCheckForUpdates
            DispatchQueue.main.async { self?.canCheck = can }
        }
    }

    var isAvailable: Bool { controller != nil }

    func checkForUpdates() { controller?.checkForUpdates(nil) }

    var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyDownloads: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { controller?.updater.automaticallyDownloadsUpdates = newValue }
    }

    var lastCheck: Date? { controller?.updater.lastUpdateCheckDate }
}

/// Settings › General: whether FluidCraft checks for updates on its own.
struct UpdateSettingsSection: View {
    let updates: Updates
    @State private var automatic = false
    @State private var download = false
    @State private var last: Date?

    var body: some View {
        Section("Updates") {
            if updates.isAvailable {
                Toggle("Check for updates automatically", isOn: $automatic)
                    .onChange(of: automatic) { _, v in updates.automaticallyChecks = v }
                Toggle("Download and install updates automatically", isOn: $download)
                    .onChange(of: download) { _, v in updates.automaticallyDownloads = v }
                    .disabled(!automatic)
                HStack {
                    Text(last.map { "Last checked \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Not checked yet")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Check Now") { updates.checkForUpdates(); refreshSoon() }.disabled(!updates.canCheck)
                }
                Text("A check downloads the list of FluidCraft releases from GitHub, about once a day, and sends nothing about this Mac or your cases. Updates are verified with FluidCraft's signing key before they are installed.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("This copy of FluidCraft was built without update checks; new versions are on GitHub.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear(perform: refresh)
    }

    private func refresh() {
        automatic = updates.automaticallyChecks
        download = updates.automaticallyDownloads
        last = updates.lastCheck
    }

    private func refreshSoon() { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { refresh() } }
}
