import AppKit
import SwiftUI

@main
struct PortCatMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
        app.run()
    }
}

/// Owns the menu bar item: the animated cat plus a small outdated-count badge.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let manager = PortManager()
    private let notifier = Notifier()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var menuFrames: [CatMood: [NSImage]] = [:]
    private var animationTimer: Timer?
    private var currentMood: CatMood?
    private var animationStartedAt: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        for mood in CatMood.allCases {
            menuFrames[mood] = CatArt.frames(for: mood, pixel: 1, template: true)
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeft
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.toolTip = "PortCat"
        }

        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = NSHostingController(rootView: PopoverView(manager: manager))

        notifier.setup()
        notifier.onUpdate = { [weak self] category in
            guard let manager = self?.manager else { return }
            Task {
                switch category {
                case NotifyID.codexCategory:  await manager.updateCodex()
                case NotifyID.extrasCategory: await manager.updateAllExtras()
                default:                      await manager.upgradeAll()
                }
            }
        }
        notifier.onSnooze = { [weak self] in self?.manager.snoozeAlerts() }
        notifier.onOpen = { [weak self] in self?.showPopover() }
        manager.notifier = notifier

        manager.onChange = { [weak self] in self?.stateChanged() }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(motionPreferenceChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        stateChanged()
        manager.start()
    }

    // MARK: Cat animation

    private func stateChanged() {
        updateBadge()
        let mood = manager.mood
        guard mood != currentMood else { return }
        currentMood = mood
        restartAnimation(for: mood)
    }

    @objc private func motionPreferenceChanged(_ notification: Notification) {
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if let currentMood { restartAnimation(for: currentMood) }
    }

    private func restartAnimation(for mood: CatMood) {
        animationTimer?.invalidate()
        animationTimer = nil
        animationStartedAt = mood == .waving ? manager.waveStartedAt : Date()
        showFrame()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let startedAt = animationStartedAt,
              let frames = menuFrames[mood], !frames.isEmpty else { return }
        if mood == .waving, Date().timeIntervalSince(startedAt) >= mood.waveDuration(count: frames.count) {
            return
        }
        let timer = Timer(timeInterval: 1.0 / mood.fps, target: self,
                          selector: #selector(showFrame), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)   // keeps animating while menus are open
        animationTimer = timer
    }

    @objc private func showFrame() {
        guard let mood = currentMood, let frames = menuFrames[mood], !frames.isEmpty else { return }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let startedAt = animationStartedAt {
            let elapsed = Date().timeIntervalSince(startedAt)
            statusItem.button?.image = frames[mood.frameIndex(at: elapsed, count: frames.count)]
            if mood == .waving, elapsed >= mood.waveDuration(count: frames.count) {
                animationTimer?.invalidate()
                animationTimer = nil
            }
        } else {
            statusItem.button?.image = frames[0]
        }
    }

    private func updateBadge() {
        let count = manager.updateCount
        guard let button = statusItem?.button else { return }
        let title = manager.statusTitle
        var status = [title]
        if count > 0, title != manager.availableUpdatesText { status.append(manager.availableUpdatesText) }
        if !manager.checkFailures.isEmpty, title != "Update check incomplete" {
            status.append("Update check incomplete")
        }
        if manager.isChecking, !manager.isBusy { status.append("Checking for updates") }
        let label = "PortCat — " + status.joined(separator: ", ")
        button.toolTip = label
        button.setAccessibilityLabel(label)
        if count > 0 {
            button.attributedTitle = NSAttributedString(
                string: "\(count)",
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)])
        } else {
            button.attributedTitle = NSAttributedString(string: "")
        }
    }

    // MARK: Popover

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            Task { await manager.refreshIfStale() }
        }
    }

    private func showPopover() {
        guard !popover.isShown else { return }
        togglePopover(nil)
    }
}
