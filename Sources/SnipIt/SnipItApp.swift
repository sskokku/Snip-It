import AppKit
import SnipItCore
import SwiftUI

@main
struct SnipItApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Snip It", id: "main") {
            ContentView(model: delegate.model)
        }
        .defaultSize(width: 640, height: 640)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !model.queue.isRunning }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.queue.isRunning else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Clips are still being made"
        alert.informativeText = "Quitting now stops them. Finished clips are kept."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        Task {
            await model.queue.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
