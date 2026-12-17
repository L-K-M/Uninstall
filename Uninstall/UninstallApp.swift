import AppKit
import SwiftUI

extension Notification.Name {
    /// Focuses the search field, as ⌘F does in every other Mac app.
    static let uninstallFocusSearch = Notification.Name("UninstallFocusSearch")

    /// Rescans the application directories.
    static let uninstallScanAgain = Notification.Name("UninstallScanAgain")

    /// Rescans including app containers.
    static let uninstallScanIncludingContainers = Notification.Name("UninstallScanIncludingContainers")
    static let uninstallShowHistory = Notification.Name("UninstallShowHistory")
    static let uninstallExportList = Notification.Name("UninstallExportList")
}

@main
struct UninstallApp: App {
    @State private var research = AppResearchSession()

    var body: some Scene {
        Window("Uninstall", id: "uninstall") {
            ContentView(research: research)
        }
        .defaultSize(width: 960, height: 620)
        .windowResizability(.contentMinSize)
        .commands {
            UprootCommands()
            LensCommands()
            CommandGroup(replacing: .appInfo) {
                Button("About Uninstall") {
                    let credits = NSAttributedString(string: "Review installed apps and move selected files to the Trash.")
                    NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
                }
            }
            CommandGroup(after: .saveItem) {
                Button("Export Current List…") {
                    NotificationCenter.default.post(name: .uninstallExportList, object: nil)
                }
                .keyboardShortcut("e", modifiers: .command)
            }
            CommandGroup(after: .textEditing) {
                Button("Find") {
                    NotificationCenter.default.post(name: .uninstallFocusSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                Button("Removal History…") {
                    NotificationCenter.default.post(name: .uninstallShowHistory, object: nil)
                }
                Divider()
                Button("Scan Again") {
                    NotificationCenter.default.post(name: .uninstallScanAgain, object: nil)
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Scan Including App Containers") {
                    NotificationCenter.default.post(name: .uninstallScanIncludingContainers, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
            }
        }
        Settings {
            AIResearchSettings()
        }
    }
}
