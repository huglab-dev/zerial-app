import AppKit
import SwiftUI

@main
struct SerialTermApp: App {
    @StateObject private var controller = SerialAppController()

    var body: some Scene {
        Window("Zerial", id: "main") {
            ContentView(controller: controller)
                .frame(minWidth: 760, minHeight: 460)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    controller.logger.stopLoggingSyncForTermination()
                    controller.session.disconnect(userInitiated: false)
                    controller.portMonitor.stop()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1040, height: 680)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    controller.updater.checkForUpdates(userInitiated: true)
                }
                .disabled(controller.updater.status == .checking || controller.updater.isInstalling)
            }

            CommandMenu("Session") {
                Button(controller.session.state.isActiveOrReconnecting ? "Disconnect" : "Connect") {
                    controller.toggleConnection()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!controller.session.state.isActiveOrReconnecting && controller.selectedPort == nil)

                Divider()

                Button(controller.logger.isLogging ? "Stop Logging" : "Start Logging") {
                    controller.toggleLogging()
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!controller.logger.isLogging && controller.selectedPort == nil && !controller.session.state.isActiveOrReconnecting)

                Button("Send Break") {
                    controller.session.sendBreak()
                }
                .keyboardShortcut("b", modifiers: .command)
                .disabled(!controller.session.state.isConnected)

                Divider()

                Button("Clear Terminal") {
                    controller.bridge.clear()
                }
                .keyboardShortcut("k", modifiers: .command)

                Divider()

                Button("Zoom In") {
                    controller.bridge.zoomIn()
                }
                .keyboardShortcut("+", modifiers: .command)

                Button("Zoom Out") {
                    controller.bridge.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Actual Size") {
                    controller.bridge.resetZoom()
                }
                .keyboardShortcut("0", modifiers: .command)
            }
        }
    }
}
