import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before anything touches the network.
        if CommandLine.arguments.contains("--selftest") {
            Task { @MainActor in await SelfTest.run() }
            return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--render-preview"),
           CommandLine.arguments.indices.contains(index + 1) {
            MainActor.assumeIsolated {
                // Render cached readings without starting another network poller.
                let renderer = ImageRenderer(content: PopoverView(store: UsageStore.shared)
                    .background(Color(nsColor: .windowBackgroundColor)))
                renderer.scale = 2
                guard let tiff = renderer.nsImage?.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: tiff),
                      let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
                do {
                    try png.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
                    print("Rendered cached usage panel")
                    exit(0)
                } catch { exit(1) }
            }
        }
        if CommandLine.arguments.contains("--check-claude-auth") {
            Task {
                do {
                    let original = try ClaudeKeychain.read()
                    let token = try await ClaudeAuth().token(rejected: original.accessToken)
                    let saved = try ClaudeKeychain.read()
                    print("Claude refresh: token changed=\(token != original.accessToken), saved=\(token == saved.accessToken), valid=\(!saved.needsRefresh(at: Date()))")
                    exit(token == saved.accessToken && !saved.needsRefresh(at: Date()) ? 0 : 1)
                } catch {
                    print("Claude refresh failed: \((error as? UsageError)?.text ?? error.localizedDescription)")
                    exit(1)
                }
            }
            return
        }
        // Login restoration or a stray build bundle must not create a second poller.
        if let identifier = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) {
            NSApp.terminate(nil)
            return
        }
        // Poll from launch, not from first open, so the status-bar number is live
        // even when the panel has never been shown.
        MainActor.assumeIsolated { UsageStore.shared.start() }
        // CAU_DUMP=1 — what the running app found and what the bar would say,
        // then exit. The bar's text cannot be read from outside the process.
        if ProcessInfo.processInfo.environment["CAU_DUMP"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                MainActor.assumeIsolated {
                    let store = UsageStore.shared
                    print("accounts: \(store.codex.map { "\($0.account.title) [\($0.account.tag)] \($0.snapshot.subtitle ?? "?")" })")
                    for slot in store.codex {
                        print("  \(slot.account.tag): plan=\(slot.snapshot.plan ?? "-") meters=\(slot.snapshot.meters.map { "\($0.label) \(Int($0.percent))%" }) error=\(slot.snapshot.error ?? "none")")
                    }
                    print("Claude: meters=\(store.claude.meters.count) error=\(store.claude.error ?? "none")")
                    print("Google/agy: meters=\(store.agy.meters.count) error=\(store.agy.error ?? "none")")
                    print("bar: \(store.menuBarLabel)")
                    exit(0)
                }
            }
        }
    }
}

@main
struct CodingAgentUsageApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = UsageStore.shared

    var body: some Scene {
        MenuBarExtra {
            PopoverView(store: store)
        } label: {
            Text(store.menuBarLabel)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .help(store.menuBarHelp)
                .accessibilityLabel(store.menuBarHelp)
        }
        // .window is what makes it a panel anchored under the icon rather than a
        // dropdown menu or a free-floating window.
        .menuBarExtraStyle(.window)
    }
}
