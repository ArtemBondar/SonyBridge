//
//  MenuBarController.swift
//  Status-bar item: a click opens the quick-controls panel, a right-click (or control-click) the menu.
//

import AppKit
import Combine
import SwiftUI

// Installed once from AppDelegate; shares the model with the window.
@objc final class MenuBarController: NSObject, NSMenuDelegate {
    private static var instance: MenuBarController?

    private let model = HeadphonesModel.shared
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()

    @objc static func install() {
        guard instance == nil else { return }
        // The panel can open before the window has appeared, so don't wait for it to apply the theme.
        AppTheme.stored.applyToApp()
        instance = MenuBarController()
        HeadphonesModel.shared.startAutomaticConnection()
    }

    private override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false

        let panel = NSHostingController(rootView: QuickControlsView(
            openWindow: { [weak self] in self?.popover.performClose(nil); Self.openMainWindow() },
            quit: { NSApp.terminate(nil) }
        ))
        if #available(macOS 13.0, *) { panel.sizingOptions = .preferredContentSize }
        popover.contentViewController = panel
        popover.behavior = .transient

        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateIcon()
        // objectWillChange fires before the new values land, so read them on the next main-loop turn.
        model.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateIcon() } }
            .store(in: &cancellables)
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            popover.performClose(nil)
            // A status item with a menu attached never sends its action, so attach it for this click only.
            statusItem.menu = menu
            sender.performClick(nil)
            statusItem.menu = nil
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            refreshMultipointIfIdle()
            if let panel = popover.contentViewController, #unavailable(macOS 13.0) {
                popover.contentSize = panel.view.fittingSize
            }
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    static func openMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.contentViewController != nil && !($0 is NSPanel) }?.makeKeyAndOrderFront(nil)
    }

    // Re-read so the panel or menu reflects changes made from the phone or the headset.
    private func refreshMultipointIfIdle() {
        if model.connected && !model.multipointBusy && !model.refreshingMultipoint {
            model.refreshMultipoint()
        }
    }

    private func updateIcon() {
        let levels = [model.batteryLeft, model.batteryRight].filter { $0 >= 0 }
        let headline = model.batteryLevel >= 0 ? model.batteryLevel : nil
        let battery = model.hasDualBattery ? (levels.min() ?? headline) : headline
        let text = model.connected ? battery.map { "\($0)" } ?? "–" : ""
        let button = statusItem.button
        button?.image = Self.batteryIcon(text: model.connected ? text : "–", battery: model.connected ? battery : nil)
        button?.imagePosition = .imageOnly
        button?.title = ""
        button?.appearsDisabled = !model.connected
        button?.toolTip = model.connected ? "\(model.deviceName) · Battery \(battery.map { "\($0)%" } ?? "unknown")" : "SonyBridge · No headphones connected"
    }

    // One template image keeps the battery number within a compact headphone outline.
    private static func batteryIcon(text: String, battery: Int?) -> NSImage {
        let size = NSSize(width: 24, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let band = NSBezierPath()
            band.lineWidth = 1.5
            band.lineCapStyle = .round
            band.appendArc(withCenter: NSPoint(x: 12, y: 8), radius: 9.5,
                           startAngle: 0, endAngle: 180, clockwise: false)
            NSColor.black.withAlphaComponent(battery == nil ? 1 : 0.25).setStroke()
            band.stroke()
            if let battery = battery, battery > 0 {
                let charge = NSBezierPath()
                charge.lineWidth = 1.5
                charge.lineCapStyle = .round
                charge.appendArc(withCenter: NSPoint(x: 12, y: 8), radius: 9.5,
                                 startAngle: 180, endAngle: 180 - CGFloat(min(battery, 100)) * 1.8,
                                 clockwise: true)
                NSColor.black.setStroke()
                charge.stroke()
            }
            NSBezierPath(roundedRect: NSRect(x: 1, y: 3, width: 3, height: 6), xRadius: 1.3, yRadius: 1.3).fill()
            NSBezierPath(roundedRect: NSRect(x: 20, y: 3, width: 3, height: 6), xRadius: 1.3, yRadius: 1.3).fill()
            let font = NSFont.monospacedDigitSystemFont(ofSize: text.count > 2 ? 7.1 : 9, weight: .semibold)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
            let label = text as NSString
            let bounds = label.boundingRect(with: NSSize(width: 100, height: 100),
                                            options: [.usesDeviceMetrics], attributes: attributes)
            label.draw(at: NSPoint(x: size.width / 2 - bounds.midX, y: 2), withAttributes: attributes)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = text == "–" ? "Headphones, battery unknown" : "Headphones, battery \(text) percent"
        return image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if model.connected {
            menu.addItem(disabledItem(model.deviceName))
            if model.hasPlaybackPinState {
                if model.thisMac != nil {
                    let pinned = model.playbackPinnedToThisMac
                    let pin = actionItem(pinned ? "Playback Fixed to This Mac" : "Pin Playback to This Mac", #selector(pinToThisMac))
                    pin.state = pinned ? .on : .off
                    pin.isEnabled = !pinned && !model.multipointBusy
                    menu.addItem(pin)
                } else {
                    menu.addItem(disabledItem("This Mac isn't a connected device"))
                }
                if model.playbackPinned {
                    let unfix = actionItem("Unfix Playback", #selector(unfixPlayback))
                    unfix.isEnabled = !model.multipointBusy
                    menu.addItem(unfix)
                }
            }
            if model.multipointBusy {
                menu.addItem(disabledItem("Sending…"))
            } else if let error = model.errorMessage {
                menu.addItem(disabledItem(error))
            }
            refreshMultipointIfIdle()
        } else {
            menu.addItem(disabledItem("No headphones connected"))
            let connect = actionItem(model.connecting ? "Connecting…" : "Connect Headphones", #selector(connectHeadphones))
            connect.isEnabled = !model.connecting
            menu.addItem(connect)
        }
        menu.addItem(.separator())
        menu.addItem(actionItem("Open SonyBridge", #selector(openWindow)))
        menu.addItem(actionItem("Quit SonyBridge", #selector(quit), key: "q"))
    }

    @objc private func pinToThisMac() { model.pinPlaybackToThisMac() }
    @objc private func unfixPlayback() { model.setPlaybackPinned(false) }
    @objc private func openWindow() { Self.openMainWindow() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func connectHeadphones() {
        NSApp.activate(ignoringOtherApps: true)
        model.connect()
    }

    private func actionItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}
