// Sidamo — menu bar toggle for keeping the MacBook awake with the lid shut.
//
// This file is a thin AppKit shell. All logic lives in SidamoCore (tested).
// While ON, the app also holds a PreventSystemSleep power assertion — the
// same assertion `caffeinate -s` holds — as belt-and-braces on AC power.
// Quitting always restores normal sleep so the laptop never cooks in a bag.

import AppKit
import IOKit.pwr_mgt
import ServiceManagement
import SidamoCore

let controller = PowerController()

// MARK: - CLI mode (--status | --on | --off), used for scripting and E2E tests

if let exitCode = CLI.run(
    arguments: CommandLine.arguments,
    controller: controller,
    stdout: { print($0) },
    stderr: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
) {
    exit(exitCode)
}

// MARK: - Power assertion (in-process equivalent of `caffeinate -s`)

var assertionID: IOPMAssertionID = 0

func createAssertion() {
    guard assertionID == 0 else { return }
    IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventSystemSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Sidamo — keep awake with lid shut" as CFString,
        &assertionID)
}

func releaseAssertion() {
    if assertionID != 0 {
        IOPMAssertionRelease(assertionID)
        assertionID = 0
    }
}

// MARK: - Menu bar app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    let toggleItem = NSMenuItem(title: "Keep Awake (Lid Shut)",
                                action: #selector(toggle), keyEquivalent: "")
    let launchAtLoginItem = NSMenuItem(title: "Launch at Login",
                                       action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
    let quitItem = NSMenuItem(title: "Quit Sidamo",
                              action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")

    /// Last state the UI showed — lets us log external changes exactly once.
    var lastShownState: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.app.notice("Sidamo launched")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        toggleItem.target = self
        launchAtLoginItem.target = self
        menu.delegate = self
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        menu.addItem(launchAtLoginItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)

        // Left click toggles directly. Right click shows the menu (Quit, etc).
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        // Adopt an already-on state (set via CLI or a previous run).
        if controller.sleepDisabled() { createAssertion() }
        refresh()

        // Keep the icon honest if the state changes outside the app.
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Safety: quitting always restores normal sleep. Best effort, no dialogs.
        Log.app.notice("quitting — restoring normal sleep")
        releaseAssertion()
        if controller.sleepDisabled() { _ = controller.setSleepDisabled(false) }
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    @objc func statusItemClicked() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            refresh()
            menu.popUp(positioning: nil,
                       at: NSPoint(x: 0, y: statusItem.button?.bounds.height ?? 0),
                       in: statusItem.button)
        } else {
            toggle()
        }
    }

    @objc func toggle() {
        Log.app.notice("toggle requested (currently \(controller.sleepDisabled() ? "on" : "off", privacy: .public))")
        if controller.sleepDisabled() {
            releaseAssertion()
            if !controller.setSleepDisabledWithSetup(false) {
                alert("Couldn't restore normal sleep. Run manually:\n"
                    + "sudo pmset -a disablesleep 0")
            }
        } else {
            if controller.setSleepDisabledWithSetup(true) {
                createAssertion()
            } else {
                alert("Couldn't disable lid-shut sleep "
                    + "(authorization was cancelled or failed).")
            }
        }
        refresh()
    }

    @objc func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            alert("Couldn't change Launch at Login: \(error.localizedDescription)")
        }
        refresh()
    }

    func refresh() {
        let on = controller.sleepDisabled()
        if let last = lastShownState, last != on {
            Log.app.notice("state changed: \(last ? "on" : "off", privacy: .public) → \(on ? "on" : "off", privacy: .public)")
        }
        lastShownState = on
        let symbol = on ? "cup.and.saucer.fill" : "cup.and.saucer"
        let description = on ? "Sidamo: keeping awake" : "Sidamo: normal sleep"
        if let image = NSImage(systemSymbolName: symbol,
                               accessibilityDescription: description) {
            image.isTemplate = true
            statusItem.button?.image = image
        }
        statusItem.button?.toolTip = description
        toggleItem.state = on ? .on : .off
        launchAtLoginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        quitItem.title = on ? "Quit Sidamo (Restores Normal Sleep)" : "Quit Sidamo"
        if on { createAssertion() } else { releaseAssertion() }
    }

    func alert(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "Sidamo"
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
