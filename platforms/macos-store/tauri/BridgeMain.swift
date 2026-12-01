import Foundation
import OpenUsage

@main
struct StoreBridge {
    static func main() async {
        guard CommandLine.arguments.dropFirst().elementsEqual(["--desktop-bridge"]),
              let suite = ProcessInfo.processInfo.environment["TOKENPLAN_DEFAULTS_SUITE"] else { return }
        // Foundation treats the containing app's identifier as this helper's own domain.
        guard let defaults = suite == Bundle.main.bundleIdentifier ? .standard : UserDefaults(suiteName: suite) else { return }
        await DesktopBridge.serve(defaults: defaults)
    }
}
