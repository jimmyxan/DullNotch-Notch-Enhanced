//
//  SoftwareUpdater.swift
//  boringNotch
//
//  Created by Richard Kunkli on 09/08/2024.
//  DullNotch: Sparkle reads this fork's appcast, attached to every GitHub release
//  (SUFeedURL in Info.plist), and installs updates signed with the fork's EdDSA key.
//

import Defaults
import Sparkle
import SwiftUI

/// The app's only updater. Settings, the menu bar and the status item all use it.
@MainActor
enum Updater {
    private static let delegate = UpdateDelegate()  // Sparkle keeps only a weak reference
    static let controller: SPUStandardUpdaterController = {
        let c = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: delegate, userDriverDelegate: nil)
        // Older builds saved SUEnableAutomaticChecks = false (the upstream feed was off), and saved
        // preferences win over Info.plist. Turn automatic updates on once; later the user's toggles rule.
        if !UserDefaults.standard.bool(forKey: "autoUpdatesTurnedOn") {
            c.updater.automaticallyChecksForUpdates = true
            c.updater.automaticallyDownloadsUpdates = true
            UserDefaults.standard.set(true, forKey: "autoUpdatesTurnedOn")
        }
        return c
    }()
    static var updater: SPUUpdater { controller.updater }
}

/// Anonymous usage ping to dullnotch.eu, at launch, then hourly while the notch gets opened and at least
/// daily: random install id, version, macOS,
/// Mac model, update state (toggles, last check, where the app runs), a few settings, and the notch
/// opens and launches counted since the last ping that got through. The server encrypts it before
/// storing; only the stats dashboard, with its passphrase, can read it. A failure changes nothing.
@MainActor
enum Telemetry {
    private static var timer: Timer?
    private static let d = UserDefaults.standard

    static func activate() {
        count("statsLaunches")
        #if DEBUG
        return // keep dev builds out of the numbers
        #endif
        ping()
        // ponytail: ~6 Upstash commands per ping, so the free 500k/month covers a few hundred Macs in daily use.
        let t = Timer(timeInterval: 3600, repeats: true) { _ in
            Task { @MainActor in
                if d.integer(forKey: "statsOpens") > 0 || Date().timeIntervalSince1970 - d.double(forKey: "statsLastPing") > 20 * 3600 { ping() }
            }
        }
        t.tolerance = 300
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    nonisolated static func count(_ key: String) {
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: key) + 1, forKey: key)
    }

    private static func ping() {
        let id = d.string(forKey: "installID") ?? {
            let new = UUID().uuidString
            d.set(new, forKey: "installID")
            return new
        }()
        var model = [CChar](repeating: 0, count: 64)
        var size = model.count
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let loc = AppMover.location.rawValue
        let opens = d.integer(forKey: "statsOpens"), launches = d.integer(forKey: "statsLaunches")
        let body: [String: String?] = [
            "id": id,
            "v": Bundle.main.releaseVersionNumber,
            "b": Bundle.main.buildVersionNumber,
            "os": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "model": String(cString: model),
            "lang": Locale.preferredLanguages.first,
            "check": Updater.updater.automaticallyChecksForUpdates ? "1" : "0",
            "install": Updater.updater.automaticallyDownloadsUpdates ? "1" : "0",
            "lastCheck": Updater.updater.lastUpdateCheckDate.map { String(Int($0.timeIntervalSince1970)) },
            "loc": loc,
            "widgets": Defaults[.homeWidgets].map(\.rawValue).joined(separator: ","),
            "lumen": Defaults[.lumenEnabled] ? "1" : "0",
            "viz": Defaults[.musicVisualizer].rawValue,
            "opens": String(opens),
            "launches": String(launches),
        ]
        // A body, not a query: request logs on the server never see the values.
        var request = URLRequest(url: URL(string: "https://www.dullnotch.eu/api/ping")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body.compactMapValues { $0 })
        URLSession.shared.dataTask(with: request) { _, response, _ in
            guard (response as? HTTPURLResponse)?.statusCode == 204 else { return }
            // Sent: take those off the counters, keeping what was counted meanwhile.
            Task { @MainActor in
                d.set(Date().timeIntervalSince1970, forKey: "statsLastPing")
                d.set(d.integer(forKey: "statsOpens") - opens, forKey: "statsOpens")
                d.set(d.integer(forKey: "statsLaunches") - launches, forKey: "statsLaunches")
            }
        }.resume()
    }
}

/// First launches outside Applications: offer to move the app there. Run from Downloads it is
/// translocated (Sparkle cannot replace it) and it is lost with the next Downloads cleanup.
/// The sandboxed app cannot write to /Applications, so the XPC helper does the copy.
@MainActor
enum AppMover {
    enum Location: String { case applications, translocated, other }

    static var location: Location {
        let path = Bundle.main.bundlePath
        if path.contains("/AppTranslocation/") { return .translocated }
        // NSHomeDirectory() is the sandbox container; the real home comes from the user database.
        let home = String(cString: getpwuid(getuid()).pointee.pw_dir)
        return path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/") ? .applications : .other
    }

    /// Calls `launch` unless the app is being moved, in which case the copy in Applications starts instead.
    static func offerIfNeeded(then launch: @escaping () -> Void) {
        #if DEBUG
        return launch() // Xcode runs builds from DerivedData
        #endif
        let d = UserDefaults.standard
        guard location != .applications, !d.bool(forKey: "moveToApplicationsDeclined") else { return launch() }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Move DullNotch to Applications?"
        alert.informativeText = "DullNotch is running from \(location == .translocated ? "your Downloads" : "outside the Applications folder"). "
            + "In Applications it is always there, and it can update itself automatically. "
            + "The copy you opened goes to the Trash."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        let move = alert.runModal() == .alertFirstButtonReturn
        if alert.suppressionButton?.state == .on { d.set(true, forKey: "moveToApplicationsDeclined") }
        guard move else { return launch() }

        Task {
            guard let path = await XPCHelperClient.shared.installInApplications(Bundle.main.bundlePath) else {
                let failed = NSAlert()
                failed.messageText = "DullNotch could not be moved"
                failed.informativeText = "Drag DullNotch into the Applications folder in Finder, then open it from there."
                failed.runModal()
                return launch()
            }
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config) { _, error in
                Task { @MainActor in
                    if error == nil { NSApp.terminate(nil) } else { launch() }
                }
            }
        }
    }
}

/// An update downloaded in the background would wait for the user to quit. Offer a restart instead,
/// and ask again every 6 hours until they take it. Returning true hands the install over to us;
/// Sparkle still installs it if the app quits first.
final class UpdateDelegate: NSObject, SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock install: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        DispatchQueue.main.async { MainActor.assumeIsolated { UpdateBanner.offerRestart(version: version, install: install) } }
        return true
    }
}

struct CheckForUpdatesView: View {
    var body: some View {
        Button("Check for Updates…") { Updater.controller.checkForUpdates(nil) }
    }
}

struct UpdaterSettingsView: View {
    @State private var check = Updater.updater.automaticallyChecksForUpdates
    @State private var install = Updater.updater.automaticallyDownloadsUpdates

    var body: some View {
        Section {
            Toggle("Check for updates automatically", isOn: $check)
                .onChange(of: check) { Updater.updater.automaticallyChecksForUpdates = $1 }
            Toggle("Download and install updates automatically", isOn: $install)
                .onChange(of: install) { Updater.updater.automaticallyDownloadsUpdates = $1 }
                .disabled(!check)
        } header: {
            Text("Software updates")
        } footer: {
            Text("Updates are installed when you quit DullNotch.")
        }
    }
}

/// Shown once after the app version changes (Sparkle installs updates on quit, so this is the next launch):
/// a small pill under the notch for 4 s. Onboarding and the hello animation only run on the first launch ever.
@MainActor
enum UpdateBanner {
    private static var panel: NSPanel?
    private static var reminder: Timer?

    /// "DullNotch updated to x" for 4 s, after an update was installed.
    static func show() {
        let version = Bundle.main.releaseVersionNumber ?? ""
        present(Label("DullNotch updated to \(version)", systemImage: "checkmark.seal.fill"), interactive: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { hide() }
    }

    /// An update is downloaded: restart now, or be asked again in 6 hours.
    static func offerRestart(version: String, install: @escaping () -> Void) {
        reminder?.invalidate()
        present(HStack(spacing: 12) {
            Label("DullNotch \(version) is ready", systemImage: "arrow.down.circle.fill")
            Button("Restart Now") {
                hide()
                install()  // Sparkle installs and relaunches the app
            }
            .buttonStyle(PillButton(prominent: true))
            Button("Later") {
                hide()
                let t = Timer(timeInterval: 6 * 3600, repeats: false) { _ in
                    Task { @MainActor in offerRestart(version: version, install: install) }
                }
                RunLoop.main.add(t, forMode: .common)
                reminder = t
            }
            .buttonStyle(PillButton(prominent: false))
        }, interactive: true)
    }

    private struct PillButton: ButtonStyle {
        let prominent: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(prominent ? .black : .white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(prominent ? .white : .white.opacity(0.18), in: Capsule())
                .opacity(configuration.isPressed ? 0.7 : 1)
        }
    }

    /// A black pill just under the menu bar, on the screen with the notch.
    private static func present(_ content: some View, interactive: Bool) {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
        panel?.orderOut(nil)
        let view = NSHostingView(rootView: content
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .padding(.leading, 14)
            .padding(.trailing, interactive ? 6 : 14)
            .padding(.vertical, interactive ? 6 : 8)
            .background(.black, in: Capsule()))
        let size = view.fittingSize
        let p = NSPanel(contentRect: NSRect(x: screen.frame.midX - size.width / 2,
                                            y: screen.visibleFrame.maxY - 8 - size.height,
                                            width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = !interactive
        p.collectionBehavior = [.canJoinAllSpaces, .stationary]
        p.contentView = view
        p.alphaValue = 0
        p.orderFrontRegardless()
        panel = p
        NSAnimationContext.runAnimationGroup { $0.duration = 0.3; p.animator().alphaValue = 1 }
    }

    private static func hide() {
        guard let p = panel else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.4; p.animator().alphaValue = 0 }) {
            Task { @MainActor in
                p.orderOut(nil)
                if panel === p { panel = nil }
            }
        }
    }
}
