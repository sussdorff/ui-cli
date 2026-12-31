import Foundation

@main
struct HelperMain {
    @MainActor static func main() {
        // AppKit takes over the run loop during modal review. Keep it alive until
        // asynchronous authentication and the response have completed.
        Task { @MainActor in
            await UniFiApproval.run()
            exit(0)
        }
        RunLoop.main.run()
        exit(1)
    }
}
