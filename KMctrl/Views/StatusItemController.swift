import AppKit
import Combine
import SwiftUI

/// The menu-bar item on macOS 12, where SwiftUI's MenuBarExtra isn't available: an AppKit status
/// item opening the same `MenuBarView` in a popover, shown and hidden by the same setting.
@MainActor
final class StatusItemController: NSObject {
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private var visible: AnyCancellable?
    private var wifi: AnyCancellable?
    private var onWiFi = false

    func install(model: AppModel) {
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: MenuBarView().kmctrlEnvironment(model))
        visible = model.settings.$menuBarVisible.removeDuplicates().sink { [weak self] on in self?.show(on) }
        wifi = model.$onWiFi.removeDuplicates().sink { [weak self] on in
            self?.onWiFi = on
            self?.item?.button?.image = MenuBarIcon.image(onWiFi: on)
        }
    }

    private func show(_ on: Bool) {
        if on, item == nil {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            i.button?.image = MenuBarIcon.image(onWiFi: onWiFi)
            i.button?.target = self
            i.button?.action = #selector(toggle(_:))
            item = i
        } else if !on, let i = item {
            popover.performClose(nil)
            NSStatusBar.system.removeStatusItem(i)
            item = nil
        }
    }

    @objc private func toggle(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
}
