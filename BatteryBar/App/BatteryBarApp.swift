import AppKit
import SwiftUI
import Combine

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let appState = AppState()
    let updateChecker = UpdateChecker()
    let energyMonitor = EnergyHogMonitor()

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var cancellable: AnyCancellable?
    private var lastMenuBarModel: MenuBarDisplayModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = "--"
            button.setAccessibilityTitle("Battery data unavailable")
            button.target = self
            button.action = #selector(togglePopover)
        }

        popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let panelController = NSHostingController(
            rootView: DetailPanel(
                appState: appState,
                updateChecker: updateChecker,
                energyMonitor: energyMonitor
            )
        )

        panelController.sizingOptions = [.preferredContentSize]
        popover.contentViewController = panelController

        cancellable = appState.$smoothedReading
            .sink { [weak self] reading in
                self?.updateStatusBar(reading)
            }

        appState.start()
        CrashGuard.install()
        Task { [weak self] in
            await self?.updateChecker.checkIfNeeded()
        }
    }

    private func updateStatusBar(_ reading: BatteryReading?) {
        guard let button = statusItem.button else { return }
        guard let reading else {
            if lastMenuBarModel != nil || button.image != nil || button.title != "--" {
                lastMenuBarModel = nil
                button.image = nil
                button.title = "--"
                button.setAccessibilityTitle("Battery data unavailable")
            }
            return
        }

        let model = MenuBarDisplayModel(reading)
        guard model != lastMenuBarModel else { return }
        lastMenuBarModel = model
        button.image = MenuBarRenderer.renderLabel(model)
        button.title = ""
        button.setAccessibilityTitle(model.accessibilityDescription)
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverWillShow(_ notification: Notification) {
        energyMonitor.setPanelVisible(true)
        Task { [weak self] in
            await self?.updateChecker.checkIfNeeded()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        energyMonitor.setPanelVisible(false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        energyMonitor.stopPolling()
        appState.prepareForTermination()
        CrashGuard.markCleanExit()
    }
}

@main
enum BatteryBarMain {
    @MainActor
    static func main() {
        // Recovery helpers must not create app state or write battery history.
        CrashGuard.handleHelperInvocationIfNeeded()
        BatteryBarApp.main()
    }
}

struct BatteryBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}
