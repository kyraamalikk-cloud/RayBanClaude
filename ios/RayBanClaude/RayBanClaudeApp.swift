import SwiftUI
import UIKit
import MWDATCore

/// Whether the Meta SDK is ready – without a successful configuration, Wearables.shared must not be used
@MainActor
enum WearablesSupport {
    static var isConfigured = false
}

/// How this process was started – iOS also starts the app in the background when the glasses connect
/// (bluetooth / external-accessory background modes). Logged once per process start.
@MainActor
enum LaunchInfo {
    private(set) static var summary: String?

    static func record(state: UIApplication.State, options: [UIApplication.LaunchOptionsKey: Any]?) {
        var reasons: [String] = []
        if options?[.bluetoothCentrals] != nil { reasons.append("bluetooth-central restore") }
        if options?[.bluetoothPeripherals] != nil { reasons.append("bluetooth-peripheral restore") }
        if options?[.url] != nil { reasons.append("url") }
        if options?[.location] != nil { reasons.append("location") }
        if options?[.remoteNotification] != nil { reasons.append("notification") }
        let stateLabel: String
        switch state {
        case .active: stateLabel = "active"
        case .inactive: stateLabel = "inactive"
        case .background: stateLabel = "background"
        @unknown default: stateLabel = "?"
        }
        let background = state == .background
        if reasons.isEmpty {
            reasons.append(background ? "no launch option (iOS woke the app, e.g. the glasses connected)" : "opened by the user")
        }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        summary = "LAUNCH v\(version) build \(build) · app state \(stateLabel) · \(background ? "background" : "foreground") launch · reason: \(reasons.joined(separator: ", "))"
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        LaunchInfo.record(state: application.applicationState, options: launchOptions)
        return true
    }
}

@main
struct RayBanClaudeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var viewModel: SessionViewModel

    init() {
        // The DAT SDK must be configured before any access to Wearables.shared
        do {
            try Wearables.configure()
            WearablesSupport.isConfigured = true
        } catch {
            print("[App] Could not configure Meta SDK: \(error)")
        }
        _viewModel = StateObject(wrappedValue: SessionViewModel())
    }

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
                .tint(.appAccent)
                // Pairing QR code (raybanclaude://pair?…) and callbacks from the Meta AI app
                .onOpenURL { url in viewModel.handleIncomingURL(url) }
        }
    }
}
