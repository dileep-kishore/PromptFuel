import AppKit
import Combine
import OSLog
import PromptFuelCore
import SwiftUI

@main
@MainActor
enum PromptFuelMain {
    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = MenuController(arguments: CommandLine.arguments)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

final class MenuPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private(set) var hostedPopup: NSView?
    private var reducedTransparency: Bool?

    func install(_ host: NSView) {
        hostedPopup = host
        updateMaterial(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
    }

    func updateMaterial(reduceTransparency: Bool) {
        guard let host = hostedPopup, reduceTransparency != reducedTransparency else { return }
        reducedTransparency = reduceTransparency
        let bounds = NSRect(origin: .zero, size: contentRect(forFrameRect: frame).size)
        host.removeFromSuperview()
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        if reduceTransparency {
            let box = NSBox(frame: bounds)
            box.boxType = .custom
            box.titlePosition = .noTitle
            box.contentViewMargins = .zero
            box.borderWidth = 0
            box.cornerRadius = 16
            box.fillColor = .windowBackgroundColor
            box.contentView = host
            contentView = box
        } else if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: bounds)
            glass.cornerRadius = 16
            glass.contentView = host
            contentView = glass
        } else {
            let effect = NSVisualEffectView(frame: bounds)
            effect.material = .popover
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 16
            effect.layer?.masksToBounds = true
            effect.addSubview(host)
            contentView = effect
        }
    }
}

@MainActor
final class MenuController: NSObject, NSApplicationDelegate {
    let model: AppModel
    let preferences: PinPreferences
    let navigation = PopupNavigation()
    let capsule = CapsuleView(frame: .zero)
    let panel = MenuPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 580),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private(set) var item: NSStatusItem!
    private var cancellables: Set<AnyCancellable> = []
    private var eventMonitors: [Any] = []
    private var updateQueued = false
    private var terminating = false
    private var recentReadings: [PinID:Date] = [:]
    private let uiCheck: Bool
    private let probeDirectory: URL?
    private let suiteName: String
    private let defaults: UserDefaults
    private let uiTesting: Bool
    private let fixtureAccount: PinID?
    private let showFixtureOverview: Bool
    private let signposter = OSSignposter(subsystem: PromptFuelPaths.identifier, category: "menu")
    private(set) var lastPaintMilliseconds = 0.0

    init(arguments: [String], model injectedModel: AppModel? = nil) {
        let probe = arguments.contains("--ui-check")
        uiCheck = probe
        let testID = arguments.firstIndex(of: "--ui-testing").flatMap { index in
            arguments.indices.contains(index + 1) ? UUID(uuidString: arguments[index + 1]) : nil
        }
        uiTesting = testID != nil
        fixtureAccount = testID.flatMap { _ in
            arguments.firstIndex(of: "--fixture-account").flatMap { index in
                arguments.indices.contains(index + 1) ? PinID(rawValue: arguments[index + 1]) : nil
            }
        }
        showFixtureOverview = testID != nil && arguments.contains("--show-overview")
        if let testID {
            suiteName = "io.github.dileep-kishore.PromptFuel.ui-testing." + testID.uuidString
        } else {
            suiteName = probe ? "io.github.dileep-kishore.PromptFuel.ui-check." + UUID().uuidString : PromptFuelPaths.identifier
        }
        if Bundle.main.bundleIdentifier == suiteName {
            defaults = .standard
        } else if let isolated = UserDefaults(suiteName: suiteName) {
            defaults = isolated
        } else {
            fputs("PromptFuel could not open its preferences domain.\n", stderr)
            exit(1)
        }
        if probe || testID != nil { NativeUICheck.configureFixture(defaults) }
        preferences = PinPreferences(defaults: defaults)
        probeDirectory = probe ? FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true) : nil
        model = injectedModel ?? AppModel(offline: probe || testID != nil || arguments.contains("--offline"),
                         fixtureDirectory: probeDirectory, fixtureDefaults: defaults,
                         uiFixture: testID != nil ? NativeUICheck.sample(at: Date()) : nil)
        super.init()
        if testID != nil, let index = arguments.firstIndex(of: "--appearance"), arguments.indices.contains(index + 1) {
            switch arguments[index + 1] {
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            default: break
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: 160)
        item.isVisible = false
        guard let button = item.button else {
            fputs("PromptFuel could not create a menu bar item.\n", stderr)
            NSApp.terminate(nil)
            return
        }
        button.title = ""
        button.target = self
        button.action = #selector(toggleMenu)
        button.addSubview(capsule)
        button.setAccessibilityIdentifier("PromptFuel.status")
        button.setAccessibilityRole(.menuButton)
        panel.title = "PromptFuel"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        updateStrip()
        Publishers.Merge(model.objectWillChange, preferences.objectWillChange)
            .sink { [weak self] in self?.scheduleUpdate() }.store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.scheduleUpdate() }.store(in: &cancellables)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .sink { [weak self] _ in
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { self?.capsule.stopAnimation() }
                self?.panel.updateMaterial(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
            }.store(in: &cancellables)
        if let probeDirectory {
            DispatchQueue.main.async { [self] in
                Task { @MainActor in
                    let ok = await NativeUICheck.run(self, defaults: defaults, directory: probeDirectory)
                    model.stop()
                    try? FileManager.default.removeItem(at: probeDirectory)
                    defaults.removePersistentDomain(forName: suiteName)
                    NSStatusBar.system.removeStatusItem(item)
                    exit(ok ? 0 : 1)
                }
            }
        } else if showFixtureOverview {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                openMenu()
                navigation.account = fixtureAccount
            }
        } else if !uiTesting {
            model.start()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if uiCheck || uiTesting { return .terminateNow }
        if !terminating {
            terminating = true
            closeMenu()
            Task { @MainActor in
                await model.flush()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        closeMenu()
        model.stop()
        if let item { NSStatusBar.system.removeStatusItem(item) }
    }

    private func scheduleUpdate() {
        guard !updateQueued else { return }
        updateQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateQueued = false
            self.updateStrip()
        }
    }

    func updateStrip() {
        guard let button = item?.button else { return }
        guard model.loadState != .loading else { return }
        if panel.hostedPopup == nil {
            let view = PopupView(model: model, preferences: preferences, navigation: navigation,
                                 previewMotion: { [weak self] in self?.capsule.animate() })
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            panel.install(host)
        }
        if model.loadState == .failed {
            capsule.isHidden = true
            button.title = "PF !"
            item.length = 41
            button.setAccessibilityLabel("Open PromptFuel, saved refresh state unreadable")
            button.toolTip = model.cacheNotice
            if !item.isVisible { item.isVisible = true }
            return
        }
        let screen = button.window?.screen ?? NSScreen.main
        let rightArea = screen?.auxiliaryTopRightArea?.width
        let budget = max(160, min(540, rightArea.map { $0 * 0.65 } ?? ((screen?.frame.width ?? 1300) * 0.3)))
        let readings = menuReadings(snapshot: model.snapshot, preferences: preferences, now: model.now)
        var stamps: [PinID:Date] = [:]
        for reading in readings {
            stamps[reading.id] = reading.observedAt
        }
        let refreshed = stamps.contains { recentReadings[$0.key] != $0.value }
        capsule.update(readings: readings, budget: budget, animated: refreshed)
        recentReadings = stamps
        item.length = capsule.intrinsicContentSize.width
        capsule.frame.origin = CGPoint(x: 0, y: (button.bounds.height - capsule.bounds.height) / 2)
        button.setAccessibilityLabel(capsule.accessibilitySummary)
        button.toolTip = capsule.accessibilitySummary
        if !item.isVisible { item.isVisible = true }
    }

    @objc func toggleMenu() {
        if panel.isVisible { closeMenu() } else { openMenu() }
    }

    private func openMenu() {
        guard model.loadState != .loading, let button = item?.button, let anchorWindow = button.window else { return }
        let begin = DispatchTime.now().uptimeNanoseconds
        let state = signposter.beginInterval("ClickToDraw")
        model.advanceDisplayClock()
        navigation.reset()
        let anchor = anchorWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = anchorWindow.screen ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(400, bounds.width - 12)
        let height = min(model.loadState == .failed ? 175 : 572, bounds.height - 12)
        let x = max(bounds.minX + 5, min(anchor.maxX - width, bounds.maxX - width - 5))
        let y = max(bounds.minY + 5, min(anchor.minY - height - 3, bounds.maxY - height))
        panel.setFrame(CGRect(x: x, y: y, width: width, height: height), display: false)
        panel.makeKeyAndOrderFront(nil)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        CATransaction.flush()
        lastPaintMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000
        signposter.endInterval("ClickToDraw", state)
        installEventMonitors()
        if model.loadState == .ready { model.menuOpened() }
    }

    func closeMenu() {
        eventMonitors.forEach(NSEvent.removeMonitor)
        eventMonitors.removeAll()
        panel.orderOut(nil)
        navigation.reset()
    }

    private func installEventMonitors() {
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            self?.closeMenu()
        }) { eventMonitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown], handler: { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown, event.keyCode == 53 {
                if !self.navigation.back() { self.closeMenu() }
                return nil
            }
            if event.type != .keyDown, let target = event.window,
               target != self.panel, target != self.item.button?.window,
               target.level.rawValue < NSWindow.Level.popUpMenu.rawValue {
                self.closeMenu()
            }
            return event
        }) { eventMonitors.append(monitor) }
    }
}
