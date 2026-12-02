import Cocoa
import MetalKit
import Carbon.HIToolbox
import SwiftUI
import ServiceManagement

private enum DefaultsKey {
    static let boostLevel = "boostLevel"
    static let enabled = "enabled"
}

private func formattedBoost(_ value: Double) -> String {
    let rounded = (value * 10).rounded() / 10
    return rounded.truncatingRemainder(dividingBy: 1) == 0
        ? "\(Int(rounded))x"
        : String(format: "%.1fx", rounded)
}

private func versionComponents(_ version: String) -> [Int] {
    version
        .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        .split(separator: ".")
        .map { Int($0) ?? 0 }
}

private func isVersion(_ candidate: String, newerThan current: String) -> Bool {
    let lhs = versionComponents(candidate)
    let rhs = versionComponents(current)
    let count = max(lhs.count, rhs.count)

    for index in 0..<count {
        let left = index < lhs.count ? lhs[index] : 0
        let right = index < rhs.count ? rhs[index] : 0
        if left != right {
            return left > right
        }
    }

    return false
}

private var sunStatusImageCache: [String: NSImage] = [:]

private func sunStatusImage(boostLevel: Double, isActive: Bool) -> NSImage {
    let clampedLevel = min(max(boostLevel, 1.0), 3.0)
    let boostBucket = Int(round(((clampedLevel - 1.0) / 2.0) * 16.0))
    let cacheKey = "\(isActive)-\(boostBucket)"
    if let cachedImage = sunStatusImageCache[cacheKey] {
        return cachedImage
    }

    let size = NSSize(width: 18, height: 18)
    let image = NSImage(size: size)
    let normalized = CGFloat(boostBucket) / 16.0
    let center = CGPoint(x: size.width / 2, y: size.height / 2)
    let coreRadius: CGFloat = isActive ? 2.8 + normalized * 0.5 : 2.5
    let rayInner: CGFloat = 5.0
    let rayOuter: CGFloat = 5.9 + normalized * 2.9
    let alpha: CGFloat = isActive ? 1.0 : 0.62

    image.lockFocus()
    defer {
        image.unlockFocus()
        image.isTemplate = true
    }

    NSColor.black.withAlphaComponent(alpha).setStroke()
    let rays = NSBezierPath()
    rays.lineWidth = isActive ? 1.8 : 1.5
    rays.lineCapStyle = .round

    for index in 0..<8 {
        let angle = CGFloat(index) * .pi / 4
        let inner = CGPoint(
            x: center.x + cos(angle) * rayInner,
            y: center.y + sin(angle) * rayInner
        )
        let outer = CGPoint(
            x: center.x + cos(angle) * rayOuter,
            y: center.y + sin(angle) * rayOuter
        )
        rays.move(to: inner)
        rays.line(to: outer)
    }
    rays.stroke()

    let coreRect = NSRect(
        x: center.x - coreRadius,
        y: center.y - coreRadius,
        width: coreRadius * 2,
        height: coreRadius * 2
    )
    let core = NSBezierPath(ovalIn: coreRect)
    if isActive {
        NSColor.black.withAlphaComponent(alpha).setFill()
        core.fill()
    } else {
        core.lineWidth = 1.5
        core.stroke()
    }

    sunStatusImageCache[cacheKey] = image
    return image
}

private func runProcess(_ executable: String, _ arguments: [String]) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = arguments
    try? proc.run()
    proc.waitUntilExit()
}

private func matchingProcessIDs(named processName: String) -> [pid_t] {
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    proc.arguments = ["-x", processName]
    proc.standardOutput = pipe
    proc.standardError = Pipe()
    try? proc.run()
    proc.waitUntilExit()

    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    guard let output = String(data: data, encoding: .utf8) else { return [] }
    return output.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
}

// MARK: - Kill switch

if CommandLine.arguments.contains("--kill") || CommandLine.arguments.contains("-k") {
    let currentPID = ProcessInfo.processInfo.processIdentifier
    let targets = Set(
        matchingProcessIDs(named: "SunrayScanout")   // the .app bundle executable
        + matchingProcessIDs(named: "sunray-scanout") // the bare installed binary
        + matchingProcessIDs(named: "SunrayXDR")
        + matchingProcessIDs(named: "xdr-boost")
        + matchingProcessIDs(named: "XDRBoost")
    )
    for pid in targets where pid != currentPID {
        kill(pid, SIGTERM)
    }
    fputs("All Sunray Scanout instances killed\n", stderr)
    exit(0)
}

// MARK: - Single instance
//
// Runs before anything touches the display. A second copy that got as far as
// activating would also restore the transfer table on its way out, switching
// the boost off underneath the instance that is actually in charge.

// An advisory file lock rather than a PID comparison: PIDs wrap around, and two
// copies launched in the same instant would both see the other as older and both
// exit. The kernel releases this on exit however the process dies.

let instanceLockPath = "/tmp/sunray-scanout-\(getuid()).lock"
let instanceLockFD = open(instanceLockPath, O_CREAT | O_RDWR, 0o644)
if instanceLockFD < 0 || flock(instanceLockFD, LOCK_EX | LOCK_NB) != 0 {
    fputs("Sunray Scanout is already running — exiting\n", stderr)
    exit(0)
}

// MARK: - Metal overlay renderer

final class Renderer: NSObject, MTKViewDelegate {
    private let commandQueue: MTLCommandQueue
    var onFirstFrame: (() -> Void)?

    init(device: MTLDevice) {
        self.commandQueue = device.makeCommandQueue()!
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let desc = view.currentRenderPassDescriptor,
              let buffer = commandQueue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: desc) else { return }

        encoder.endEncoding()
        if let drawable = view.currentDrawable {
            buffer.present(drawable)
        }
        if let callback = onFirstFrame {
            onFirstFrame = nil
            buffer.addCompletedHandler { _ in
                DispatchQueue.main.async {
                    callback()
                }
            }
        }
        buffer.commit()
    }
}

// MARK: - Headroom patch
//
// A small emissive EDR surface whose only job is to keep the display in EDR
// mode, so the transfer table has headroom to map SDR content into. It is
// parked behind the camera housing, where there are no physical pixels, so it
// costs nothing visually. Verified to keep rendering through Space transitions.

final class HeadroomPatch {
    private var window: NSWindow?
    private var renderer: Renderer?
    private let device = MTLCreateSystemDefaultDevice()

    /// Only the patch's existence matters, not its area: measured on this panel,
    /// a 1pt patch takes headroom from 1.0 to 3.2, the same as the 181x28 one
    /// this replaced. Size is the first thing to raise if a future macOS stops
    /// engaging EDR for something this small.
    ///
    /// Filling the notch was actively harmful. `auxiliaryTopLeftArea` and friends
    /// describe the notch's bounding *box*, but the cutout's lower corners are
    /// rounded, so a rect filling that box sits outside the arc at those corners
    /// and shows as bright pixels either side of the notch.
    private static let patchSize: CGFloat = 1

    private func patchRect(for screen: NSScreen) -> NSRect? {
        let f = screen.frame
        let size = Self.patchSize
        // Both auxiliary areas must exist. Defaulting a nil area to zero width
        // would compute the "notch" as the entire width of the display and park
        // a full-width emissive band across the top of the screen.
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            let notchWidth = f.width - left.width - right.width
            let notchHeight = screen.safeAreaInsets.top
            if notchWidth > size, notchHeight > size {
                return NSRect(x: f.minX + left.width + (notchWidth - size) / 2,
                              y: f.maxY - notchHeight + (notchHeight - size) / 2,
                              width: size, height: size)
            }
        }
        // No notch: nowhere on this panel can hide a lit pixel. The previous
        // fallback parked one in the bottom-right corner, which is not hidden at
        // all — it is a bright dot on the desktop. Report that there is no place
        // for it instead, and let the caller decline to boost.
        return nil
    }

    /// - Returns: false when the patch could not be placed, which means EDR mode
    ///   cannot be engaged and the caller must not write a boosted table.
    @discardableResult
    func raise(on screen: NSScreen) -> Bool {
        if window != nil { return true }
        guard let device, let rect = patchRect(for: screen) else { return false }
        let w = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .screenSaver
        w.backgroundColor = .clear
        w.isOpaque = false
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.hidesOnDeactivate = false
        w.canHide = false
        w.sharingType = .none
        w.animationBehavior = .none
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let view = MTKView(frame: NSRect(origin: .zero, size: rect.size), device: device)
        view.colorPixelFormat = .rgba16Float
        view.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 10
        view.clearColor = MTLClearColor(red: 8, green: 8, blue: 8, alpha: 1)
        (view.layer as? CAMetalLayer)?.wantsExtendedDynamicRangeContent = true

        let r = Renderer(device: device)
        view.delegate = r
        renderer = r
        w.contentView = view
        w.orderFrontRegardless()
        window = w
        return true
    }

    @discardableResult
    func reassert(on screen: NSScreen) -> Bool {
        guard let w = window else { return raise(on: screen) }
        // A display change can move the patch onto a panel with no notch, where
        // there is no longer anywhere to put it. Drop it rather than leaving it
        // at stale coordinates that are now on visible glass.
        guard let target = patchRect(for: screen) else { drop(); return false }
        if w.frame != target { w.setFrame(target, display: false) }
        if !w.isVisible { w.orderFrontRegardless() }
        return true
    }

    func drop() {
        window?.orderOut(nil)
        window = nil
        renderer = nil
    }
}

// MARK: - Transfer table
//
// The boost itself. macOS does not clamp the display transfer table to 1.0, so
// baseline x gain maps SDR content up into the EDR headroom. This is applied at
// scanout, after all compositing, which is why it survives Space transitions
// where a compositing-filter overlay does not.

final class TransferTable {
    static let size = 256

    private var baseline: ([Float], [Float], [Float])?

    var hasBaseline: Bool { baseline != nil }

    /// Captures whatever the system currently holds — display profile, Night
    /// Shift tint, calibration. Only ever call this from a restored state.
    ///
    /// Discards the old baseline on failure rather than keeping it. A stale
    /// baseline is worse than none: apply() would write an old profile's curve
    /// over the user's current one, and matchesExpected() would then compare
    /// against that same stale value and report everything as fine.
    @discardableResult
    func captureBaseline(_ display: CGDirectDisplayID) -> Bool {
        var r = [Float](repeating: 0, count: Self.size)
        var g = r, b = r
        var count: UInt32 = 0
        let err = CGGetDisplayTransferByTable(display, UInt32(Self.size), &r, &g, &b, &count)
        guard err == .success, count == UInt32(Self.size) else {
            baseline = nil
            fputs("Baseline capture failed (err \(err.rawValue), count \(count))\n", stderr)
            return false
        }
        baseline = (r, g, b)
        return true
    }

    /// Compared against baseline x gain rather than against our last write, so a
    /// stale baseline can never validate itself.
    func matchesExpected(_ display: CGDirectDisplayID, gain: Float) -> Bool {
        guard let (br, _, _) = baseline else { return false }
        var r = [Float](repeating: 0, count: Self.size)
        var g = r, b = r
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(display, UInt32(Self.size), &r, &g, &b, &count) == .success,
              count == UInt32(Self.size) else { return false }
        for i in stride(from: 0, to: Self.size, by: 8) where abs(r[i] - br[i] * gain) > 0.02 {
            return false
        }
        return true
    }

    func apply(_ display: CGDirectDisplayID, gain: Float) {
        guard let (br, bg, bb) = baseline else { return }
        var r = [Float](repeating: 0, count: Self.size)
        var g = r, b = r
        for i in 0..<Self.size {
            r[i] = br[i] * gain
            g[i] = bg[i] * gain
            b[i] = bb[i] * gain
        }
        let err = CGSetDisplayTransferByTable(display, UInt32(Self.size), &r, &g, &b)
        if err != .success { fputs("Table apply failed (err \(err.rawValue))\n", stderr) }
    }

    /// Undo the boost on one display without touching any other.
    ///
    /// CGDisplayRestoreColorSyncSettings is global: it resets the transfer table
    /// on every display for every process, so using it as the routine "off"
    /// switch discards calibration on external monitors this app never touched,
    /// and stomps ramps owned by other tools. Writing our own baseline back at
    /// gain 1.0 is the scoped equivalent. The global reset stays only as a
    /// fallback for when we never managed to capture a baseline.
    func restore(_ display: CGDirectDisplayID?) {
        if let display, baseline != nil {
            apply(display, gain: 1.0)
        } else {
            CGDisplayRestoreColorSyncSettings()
        }
    }

    /// Drops to the profile default and forgets our baseline. Only for teardown
    /// paths where the display is going away and scoping no longer applies.
    func hardRestore() {
        baseline = nil
        CGDisplayRestoreColorSyncSettings()
    }
}

// MARK: - App controller

final class XDRApp: NSObject, NSApplicationDelegate, ObservableObject {
    var statusItem: NSStatusItem!
    var device: MTLDevice!
    var hotkeyRef: EventHotKeyRef?
    var watchdogTimer: Timer?
    var pendingRebuild: DispatchWorkItem?

    let patch = HeadroomPatch()
    let table = TransferTable()

    /// Writing the transfer table itself fires a display reconfiguration
    /// notification. Without this guard the handler treats our own write as an
    /// external change, adopts the boosted table as the new baseline, and the
    /// gain compounds on every tick.
    private var selfInflictedUntil = Date.distantPast

    /// Consecutive watchdog ticks where the table was not what we wrote. Used to
    /// stop an endless tug-of-war with another process that owns the ramp.
    private var driftTicks = 0
    private let maxDriftTicks = 8
    private var pendingGainApply: DispatchWorkItem?

    /// Drives the gain up in step with the headroom while macOS ramps it after
    /// the patch appears. Measured on this panel: headroom leaves 1.2 about
    /// 0.1s after the patch is shown, passes 2.1 at ~0.6s and 3.1 at ~0.9s.
    private var rampTimer: Timer?
    private static let rampTimeout: TimeInterval = 4.0

    /// The watchdog retries activation every few seconds. These keep a failed
    /// retry from beeping and logging on every tick.
    private var hasWarnedUnsupported = false
    private var hasWarnedNoDisplay = false
    private var hasWarnedNoPatchSite = false

    /// The gain currently written to the display, so the watchdog can tell its
    /// own intended change apart from someone else overwriting the table.
    private var lastWrittenGain: Float?

    @Published var isActive = false
    var shouldBeActive = false
    @Published var boostLevel: Double = 2.0
    @Published var maxEDR: CGFloat = 1.0
    @Published var currentEDR: CGFloat = 1.0
    @Published var activationPulse = 0
    @Published var bypassEnabled = false
    @Published private(set) var isPanelVisible = false

    private let panelSize = NSSize(width: 330, height: 344)
    private var panelWindow: NSPanel?
    private var popoverController: ControlPanelViewController!
    private var eventMonitor: Any?

    var isSupported: Bool {
        maxEDR > 1.0
    }

    var maxBoostLevel: Double {
        min(3.0, max(1.0, Double(maxEDR)))
    }

    var displayEDRHeadroom: Double {
        max(1.0, Double(maxEDR))
    }

    var effectiveBoostLevel: Double {
        min(boostLevel, maxBoostLevel)
    }

    /// The gain actually written to the table. Never exceeds the headroom the
    /// panel currently has, or highlights would clip instead of brightening.
    var appliedGain: Float {
        guard isActive, !bypassEnabled else { return 1.0 }
        let ceiling = max(1.0, Double(currentEDR) - 0.1)
        return Float(min(effectiveBoostLevel, ceiling))
    }

    /// Reflects bypass, and the case where headroom forced the gain below the
    /// requested level — both previously invisible in the UI.
    var statusLabel: String {
        guard isActive else { return "Off" }
        if bypassEnabled { return "Bypassed" }
        if Double(appliedGain) < effectiveBoostLevel - 0.05 {
            return "On — limited to \(formattedBoost(Double(appliedGain))) by headroom"
        }
        return "On"
    }

    var builtinDisplay: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &n) == .success else { return nil }
        for i in 0..<Int(n) where CGDisplayIsBuiltin(ids[i]) != 0 { return ids[i] }
        return nil
    }

    /// Strictly the built-in panel, or nil.
    ///
    /// Falling back to NSScreen.main here was wrong: when the built-in is
    /// mirrored or in clamshell it has no NSScreen of its own, and the fallback
    /// silently handed back the *external* display. Headroom would then be
    /// measured on one display while the transfer table was written to another
    /// — reading an external's 1.0 headroom and refusing to boost a perfectly
    /// capable XDR panel, or parking the emissive patch on the external so the
    /// built-in never entered EDR mode while the gain was written to it anyway,
    /// clipping instead of brightening.
    var builtinScreen: NSScreen? {
        guard let target = builtinDisplay else { return nil }
        return NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == target
        }
    }

    /// The display and its screen, or nil if the built-in panel is not currently
    /// something we can drive. Resolved as a pair so no caller can mix a display
    /// ID from one source with a screen from another.
    func resolveBuiltin() -> (CGDirectDisplayID, NSScreen)? {
        guard let display = builtinDisplay, let screen = builtinScreen else { return nil }
        return (display, screen)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let metalDevice = MTLCreateSystemDefaultDevice() else {
            fputs("No Metal device\n", stderr)
            exit(1)
        }

        device = metalDevice
        refreshDisplayCapabilities()
        loadInitialBoostLevel()
        setupStatusBar()
        setupPopover()
        registerGlobalHotkey()
        observeSystemEvents()
        migrateLaunchAgentToLoginItem()

        fputs("Sunray Scanout ready — click the menu bar icon or press Ctrl+Option+Cmd+V\n", stderr)
        fputs("Emergency kill: run `sunray-scanout --kill`\n", stderr)
        fputs("Boost range: 1x-\(formattedBoost(maxBoostLevel)) (display EDR headroom: \(formattedBoost(displayEDRHeadroom)))\n", stderr)

        // Upstream always starts off. With start-at-login that is the wrong
        // default, so the on/off state persists like the boost level does.
        if UserDefaults.standard.object(forKey: DefaultsKey.enabled) == nil
            || UserDefaults.standard.bool(forKey: DefaultsKey.enabled) {
            shouldBeActive = true
            activate()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        deactivate()
    }

    private func loadInitialBoostLevel() {
        let saved = UserDefaults.standard.double(forKey: DefaultsKey.boostLevel)
        let requested = saved > 0 ? saved : 2.0
        if CommandLine.arguments.count > 1, let argumentValue = Double(CommandLine.arguments[1]) {
            boostLevel = clampedBoost(argumentValue)
        } else {
            boostLevel = clampedBoost(requested)
        }
    }

    private func refreshDisplayCapabilities() {
        let screen = builtinScreen
        let newMax = screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
        let newCurrent = screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0
        // @Published fires on every assignment, equal or not. The ramp follower
        // calls this at 60Hz, so only assign real changes.
        if maxEDR != newMax { maxEDR = newMax }
        if currentEDR != newCurrent { currentEDR = newCurrent }
    }

    /// Re-clamps the gain against the live headroom until it reaches the
    /// requested level, instead of waiting a fixed time and writing it in one
    /// step. Brightness then rises as fast as macOS hands out headroom.
    private func followHeadroomRamp(_ display: CGDirectDisplayID) {
        rampTimer?.invalidate()
        let start = Date()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self, self.isActive, self.shouldBeActive, self.table.hasBaseline else {
                timer.invalidate()
                self?.rampTimer = nil
                return
            }
            self.refreshDisplayCapabilities()
            // Headroom moves in steps every ~50ms; skip writes that would not
            // change the table, since each one fires a reconfiguration event.
            if self.lastWrittenGain.map({ abs($0 - self.appliedGain) >= 0.01 }) ?? true {
                self.writeGain(display)
            }
            let reached = Double(self.appliedGain) >= self.effectiveBoostLevel - 0.005 || self.bypassEnabled
            if reached || Date().timeIntervalSince(start) > Self.rampTimeout {
                timer.invalidate()
                self.rampTimer = nil
                self.syncUI()
                fputs("XDR ON — \(formattedBoost(Double(self.appliedGain))) (headroom \(formattedBoost(Double(self.currentEDR)))) after \(String(format: "%.2f", Date().timeIntervalSince(start)))s\n", stderr)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        rampTimer = timer
    }

    private func clampedBoost(_ value: Double) -> Double {
        min(max(value, 1.0), 3.0)
    }

    private func persistBoostLevel() {
        UserDefaults.standard.set(boostLevel, forKey: DefaultsKey.boostLevel)
    }

    // MARK: - Status bar and popover

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }

        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(togglePopover(_:))
        updateStatusItem()
    }

    private func setupPopover() {
        popoverController = ControlPanelViewController(app: self)

        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePopover()
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }

        if panelWindow?.isVisible == true {
            closePopover()
        } else {
            popoverController.syncFromApp()
            showPanel(relativeTo: button)
        }
    }

    func closePopover() {
        panelWindow?.orderOut(nil)
        isPanelVisible = false
    }

    private func showPanel(relativeTo button: NSStatusBarButton) {
        let panel = panelWindow ?? makePanelWindow()
        panelWindow = panel

        if let buttonWindow = button.window {
            let buttonRect = button.convert(button.bounds, to: nil)
            let screenRect = buttonWindow.convertToScreen(buttonRect)
            let screen = buttonWindow.screen ?? NSScreen.main
            let visibleFrame = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero

            var origin = NSPoint(
                x: screenRect.midX - panelSize.width / 2,
                y: screenRect.minY - panelSize.height - 8
            )
            origin.x = min(max(origin.x, visibleFrame.minX + 8), visibleFrame.maxX - panelSize.width - 8)
            origin.y = max(origin.y, visibleFrame.minY + 8)

            panel.setFrame(NSRect(origin: origin, size: panelSize), display: true)
        }

        panel.invalidateShadow()
        panel.orderFrontRegardless()
        panel.makeKey()
        isPanelVisible = true
    }

    private func makePanelWindow() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]

        let content = popoverController.view
        content.frame = NSRect(origin: .zero, size: panelSize)
        content.autoresizingMask = [.width, .height]

        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: NSRect(origin: .zero, size: panelSize))
            glassView.autoresizingMask = [.width, .height]
            glassView.style = .regular
            glassView.cornerRadius = 28
            glassView.contentView = content
            panel.contentView = glassView
        } else {
            panel.contentView = content
        }

        return panel
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }

        button.image = sunStatusImage(boostLevel: effectiveBoostLevel, isActive: isActive)
        button.title = ""
        button.toolTip = isSupported
            ? "Sunray Scanout: \(statusLabel)"
            : "Sunray Scanout: unsupported display"
    }

    private func syncUI() {
        updateStatusItem()
        popoverController?.syncFromApp()
    }

    // MARK: - Global hotkey

    private func registerGlobalHotkey() {
        let hotkeyID = EventHotKeyID(signature: OSType(0x58445242), id: 1) // XDRB
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(kVK_ANSI_V),
            UInt32(controlKey | optionKey | cmdKey),
            hotkeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )

        if status == noErr {
            hotkeyRef = ref
            var eventType = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )

            InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
                let app = Unmanaged<XDRApp>.fromOpaque(userData!).takeUnretainedValue()
                DispatchQueue.main.async { app.toggleXDR() }
                return noErr
            }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), nil)
        } else {
            fputs("Could not register global hotkey Ctrl+Option+Cmd+V\n", stderr)
        }
    }

    // MARK: - System event handling

    private func observeSystemEvents() {
        let notificationCenter = NotificationCenter.default
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        notificationCenter.addObserver(
            self,
            selector: #selector(handleDisplayChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // No activeSpaceDidChange handler. The overlay build needed one to
        // re-assert itself after every swipe; a scanout table is unaffected by
        // Space transitions, which is the entire point of this fork.

        workspaceCenter.addObserver(
            self,
            selector: #selector(handleScreenWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )

        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.watchdogCheck()
        }
        // .common, not the default mode: while a menu is tracking or a modal is
        // up, the default mode does not run and the watchdog would stall exactly
        // when the user is interacting with the app.
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func watchdogCheck() {
        let previousHeadroom = currentEDR
        let previousGain = appliedGain
        refreshDisplayCapabilities()

        guard shouldBeActive else { return }

        if !isSupported {
            if isActive {
                deactivate()
                fputs("Watchdog — EDR unavailable, deactivated\n", stderr)
            }
            return
        }

        if !isActive {
            activate()
            return
        }

        guard let (display, screen) = resolveBuiltin() else { return }
        patch.reassert(on: screen)

        // Only write when the table is not already what we want. Rewriting on
        // every tick would generate a reconfiguration notification storm.
        guard !table.matchesExpected(display, gain: appliedGain) else {
            driftTicks = 0
            if abs(previousHeadroom - currentEDR) > 0.05 { syncUI() }
            return
        }

        // A mismatch caused by our OWN gain changing — headroom moved, so
        // appliedGain re-clamped — is not a foreign process fighting us. Without
        // this, oscillating headroom would run the drift counter up and the
        // back-off would freeze the gain at a stale value.
        if lastWrittenGain.map({ abs($0 - appliedGain) > 0.005 }) ?? true {
            driftTicks = 0
        }

        driftTicks += 1

        // Re-apply, do NOT re-baseline. apply() writes baseline x gain
        // absolutely, so repeating it is idempotent and cannot stack gain. A
        // full rebuild here would reset ColorSync globally every 3 seconds and,
        // worse, adopt a foreign ramp as the new baseline the moment any other
        // process touched the table.
        if driftTicks <= maxDriftTicks, table.hasBaseline {
            writeGain(display)
            if driftTicks == 1 {
                fputs("Watchdog — table drifted, re-applied at \(formattedBoost(Double(appliedGain)))\n", stderr)
            }
        } else if driftTicks == maxDriftTicks + 1 {
            // Something else owns the ramp and keeps winning. Stop fighting it
            // every 3 seconds; a real display event will trigger a fresh rebuild.
            fputs("Watchdog — another process keeps rewriting the transfer table, backing off\n", stderr)
        }

        if abs(previousHeadroom - currentEDR) > 0.05 || abs(previousGain - appliedGain) > 0.01 { syncUI() }
    }

    /// Re-baseline: only for activation, wake, and display reconfiguration, where
    /// the underlying profile may genuinely have changed. Restores first so the
    /// captured baseline is never a boosted table, which is what would let gain
    /// compound. Bails out if the capture fails rather than applying a stale one.
    @discardableResult
    private func rebuild(_ display: CGDirectDisplayID) -> Bool {
        markSelfInflicted()
        table.restore(display)
        guard table.captureBaseline(display) else {
            markSelfInflicted()
            fputs("Rebuild aborted — could not capture baseline; left unboosted\n", stderr)
            return false
        }
        writeGain(display)
        driftTicks = 0
        return true
    }

    /// The only place the gain reaches the display. Keeps lastWrittenGain in
    /// step with reality and brackets the write with the self-inflicted guard.
    private func writeGain(_ display: CGDirectDisplayID) {
        markSelfInflicted()
        table.apply(display, gain: appliedGain)
        markSelfInflicted()
        lastWrittenGain = appliedGain
    }

    private func markSelfInflicted() {
        selfInflictedUntil = Date().addingTimeInterval(2.0)
    }

    @objc private func handleScreenWake() {
        guard shouldBeActive else { return }
        scheduleRebuild(delay: 1.5)
    }

    @objc private func handleDisplayChange() {
        guard Date() >= selfInflictedUntil else { return }
        refreshDisplayCapabilities()

        guard isActive, shouldBeActive else {
            syncUI()
            return
        }

        guard isSupported else {
            deactivate()
            fputs("Display changed — EDR lost\n", stderr)
            syncUI()
            return
        }

        scheduleRebuild(delay: 1.0)
        syncUI()
    }

    private func scheduleRebuild(delay: Double) {
        pendingRebuild?.cancel()

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.shouldBeActive, self.isActive else { return }
            // Refresh first: resolving the display before this would let a
            // rebuild run against a display ID that the reconfiguration we are
            // responding to has already invalidated.
            self.refreshDisplayCapabilities()
            guard let (display, screen) = self.resolveBuiltin() else { return }
            self.patch.reassert(on: screen)
            if self.rebuild(display) {
                fputs("Rebuilt table at \(formattedBoost(Double(self.appliedGain)))\n", stderr)
                // After wake headroom can still be ramping; follow it rather
                // than leaving the gain capped until the next watchdog tick.
                self.followHeadroomRamp(display)
            }
            self.syncUI()
        }

        pendingRebuild = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - User actions

    @objc func toggleXDR() {
        if isActive {
            shouldBeActive = false
            deactivate()
        } else {
            shouldBeActive = true
            activate()
        }
        UserDefaults.standard.set(shouldBeActive, forKey: DefaultsKey.enabled)
    }

    func setBoostLevel(_ value: Double) {
        boostLevel = clampedBoost(value)
        persistBoostLevel()

        // Dragging the slider emits a continuous stream of these. A full rebuild
        // per event would reset ColorSync and recapture the baseline dozens of
        // times a second — visible flicker plus a reconfiguration storm. Only the
        // gain is changing, and apply() is idempotent from the existing baseline,
        // so coalesce into one cheap write.
        if isActive {
            pendingGainApply?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isActive, let display = self.builtinDisplay,
                      self.table.hasBaseline else { return }
                self.writeGain(display)
            }
            pendingGainApply = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
        }

        syncUI()
    }

    func setMaxBoost() {
        setBoostLevel(maxBoostLevel)
    }

    /// The overlay build offered a half-screen split to compare against. A
    /// scanout table covers the whole panel and cannot be split, so compare by
    /// bypassing instead: headroom stays engaged, the gain drops to 1.0.
    func toggleBypass() {
        guard isActive, let display = builtinDisplay, table.hasBaseline else { return }
        bypassEnabled.toggle()
        // Gain-only change; the baseline is unchanged, so no re-capture.
        writeGain(display)

        fputs("Compare — boost \(bypassEnabled ? "bypassed" : "restored")\n", stderr)
        syncUI()
    }

    func checkForUpdates() {
        guard let url = URL(string: "https://api.github.com/repos/SimonMaj/sunray-xdr/releases/latest") else { return }

        let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.2"
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)

        URLSession.shared.dataTask(with: request) { data, _, error in
            guard error == nil,
                  let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tagName = json["tag_name"] as? String,
                  let releaseURLString = json["html_url"] as? String,
                  let releaseURL = URL(string: releaseURLString) else {
                DispatchQueue.main.async {
                    self.showUpdateAlert(
                        title: "Could not check for updates",
                        message: "Open GitHub Releases instead?",
                        releaseURL: URL(string: "https://github.com/SimonMaj/sunray-xdr/releases")
                    )
                }
                return
            }

            DispatchQueue.main.async {
                if isVersion(tagName, newerThan: currentVersion) {
                    self.showUpdateAlert(
                        title: "Update available",
                        message: "Sunray XDR \(tagName) is available. You have \(currentVersion).",
                        releaseURL: releaseURL
                    )
                } else {
                    self.showUpdateAlert(
                        title: "You're up to date",
                        message: "Sunray XDR \(currentVersion) is the latest version.",
                        releaseURL: nil
                    )
                }
            }
        }.resume()
    }

    private func showUpdateAlert(title: String, message: String, releaseURL: URL?) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational

        if releaseURL != nil {
            alert.addButton(withTitle: "Open Releases")
            alert.addButton(withTitle: "OK")
        } else {
            alert.addButton(withTitle: "OK")
        }

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn, let releaseURL {
            NSWorkspace.shared.open(releaseURL)
        }
    }

    // MARK: - Start at login

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.sunray-scanout.agent.plist")
    }

    private var legacyLaunchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.xdr-boost.agent.plist")
    }

    var startsAtLogin: Bool {
        if #available(macOS 13.0, *), SMAppService.mainApp.status == .enabled {
            return true
        }
        return FileManager.default.fileExists(atPath: launchAgentURL.path)
            || FileManager.default.fileExists(atPath: legacyLaunchAgentURL.path)
    }

    func setStartsAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            setLoginItemRegistered(enabled)
        } else if enabled {
            installLaunchAgent()
        } else {
            removeLaunchAgent()
        }
        syncUI()
    }

    // On macOS 13+ start-at-login is a login item registered with
    // SMAppService, which LaunchServices launches the same way as opening the
    // app from Finder. A LaunchAgent that execs the binary directly gets
    // killed by launchd (OS_REASON_CODESIGNING) whenever Gatekeeper has not
    // yet approved the current ad-hoc build, so it fails after every rebuild.
    @available(macOS 13.0, *)
    private func setLoginItemRegistered(_ enabled: Bool) {
        removeLaunchAgent()
        do {
            if enabled {
                try SMAppService.mainApp.register()
                fputs("Start at login enabled\n", stderr)
            } else if SMAppService.mainApp.status != .notRegistered {
                try SMAppService.mainApp.unregister()
                fputs("Start at login disabled\n", stderr)
            }
        } catch {
            fputs("Could not change start at login: \(error.localizedDescription)\n", stderr)
        }
    }

    // Moves a start-at-login setting saved as a LaunchAgent by an older build
    // over to a login item.
    func migrateLaunchAgentToLoginItem() {
        guard #available(macOS 13.0, *) else { return }
        let hadAgent = FileManager.default.fileExists(atPath: launchAgentURL.path)
            || FileManager.default.fileExists(atPath: legacyLaunchAgentURL.path)
        if hadAgent {
            setLoginItemRegistered(true)
        }
    }

    private func installLaunchAgent() {
        guard let executablePath = Bundle.main.executableURL?.path else { return }
        removeLegacyLaunchAgent()

        let plist: [String: Any] = [
            "Label": "com.sunray-scanout",
            "ProgramArguments": [executablePath],
            "RunAtLoad": true,
            "ProcessType": "Interactive"
        ]

        do {
            let directory = launchAgentURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: launchAgentURL, options: .atomic)
            // Deliberately not loading it here. The job is RunAtLoad, so
            // loading it now would start a second copy immediately instead of
            // at the next login, which is what the toggle actually promises.
            fputs("Start at login enabled\n", stderr)
        } catch {
            fputs("Could not enable start at login: \(error.localizedDescription)\n", stderr)
        }
    }

    private func removeLaunchAgent() {
        // Deliberately no `launchctl unload` of our own label. If this instance
        // was started by launchd, unloading the job sends it SIGTERM — turning
        // "don't start at login" into "quit right now". Deleting the plist is
        // enough: the job simply is not there at the next login.
        do {
            if FileManager.default.fileExists(atPath: launchAgentURL.path) {
                try FileManager.default.removeItem(at: launchAgentURL)
            }
            removeLegacyLaunchAgent()
            fputs("Start at login disabled\n", stderr)
        } catch {
            fputs("Could not disable start at login: \(error.localizedDescription)\n", stderr)
        }
    }

    private func removeLegacyLaunchAgent() {
        runProcess("/bin/launchctl", ["unload", legacyLaunchAgentURL.path])
        try? FileManager.default.removeItem(at: legacyLaunchAgentURL)
    }

    @objc func quit() {
        deactivate()
        NSApp.terminate(nil)
    }

    // MARK: - XDR overlay

    func activate() {
        refreshDisplayCapabilities()
        guard isSupported else {
            // Deliberately does NOT clear shouldBeActive. The watchdog exists to
            // bring the boost back when the display becomes capable again (wake,
            // clamshell reopen, external unplug); clearing the intent here would
            // make that recovery impossible and the user would have to re-enable
            // by hand. Only an explicit toggle clears intent.
            if !hasWarnedUnsupported {
                hasWarnedUnsupported = true
                NSSound.beep()
                fputs("Display doesn't support XDR — will retry\n", stderr)
            }
            syncUI()
            return
        }
        hasWarnedUnsupported = false

        // Built-in present but not addressable (mirrored, clamshell): stay off
        // and let the watchdog retry rather than boosting the wrong display.
        guard let (display, screen) = resolveBuiltin() else {
            if !hasWarnedNoDisplay {
                hasWarnedNoDisplay = true
                fputs("Built-in display not addressable — will retry\n", stderr)
            }
            return
        }
        hasWarnedNoDisplay = false

        boostLevel = clampedBoost(boostLevel)
        persistBoostLevel()

        // Raise the headroom patch first — EDR mode has to be up before the
        // table is written, or the gain would clip against SDR white.
        //
        // The patch only works because it is invisible, and the notch is the only
        // place on the panel where a lit surface can hide. If it cannot be
        // placed, decline: a boosted table with no EDR mode behind it clips
        // highlights instead of brightening them.
        guard patch.raise(on: screen) else {
            if !hasWarnedNoPatchSite {
                hasWarnedNoPatchSite = true
                fputs("No notch to hide the headroom patch in — boost unavailable\n", stderr)
            }
            syncUI()
            return
        }
        hasWarnedNoPatchSite = false

        isActive = true
        bypassEnabled = false
        // Headroom ramps rather than snapping. Capture the baseline now (the
        // gain clamps to the ~1.0 headroom available this instant) and let the
        // ramp follower raise the gain as the headroom arrives.
        refreshDisplayCapabilities()
        if rebuild(display) {
            followHeadroomRamp(display)
        }

        activationPulse += 1
        syncUI()
    }

    func deactivate() {
        pendingRebuild?.cancel()
        pendingGainApply?.cancel()
        rampTimer?.invalidate()
        rampTimer = nil
        markSelfInflicted()
        // Scoped to our display so an external monitor's calibration survives.
        table.restore(builtinDisplay)
        markSelfInflicted()
        patch.drop()
        isActive = false
        bypassEnabled = false
        driftTicks = 0
        lastWrittenGain = nil

        fputs("XDR OFF\n", stderr)
        syncUI()
    }
}

// MARK: - Control panel

private final class ControlPanelViewController: NSHostingController<BoostPanelView> {
    private weak var xdrApp: XDRApp?

    init(app: XDRApp) {
        self.xdrApp = app
        super.init(rootView: BoostPanelView(app: app))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
    }

    @MainActor @preconcurrency required dynamic init?(coder: NSCoder) {
        nil
    }

    func syncFromApp() {
        xdrApp?.objectWillChange.send()
    }
}

private struct RadiantSunIcon: View {
    let boostLevel: Double
    let isActive: Bool

    var body: some View {
        Canvas { context, size in
            let normalized = CGFloat((min(max(boostLevel, 1.0), 3.0) - 1.0) / 2.0)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let coreRadius: CGFloat = isActive ? 3.0 + normalized * 0.8 : 2.8
            let rayInner: CGFloat = 6.1
            let rayOuter: CGFloat = 7.0 + normalized * 3.6
            let color = isActive ? Color.yellow : Color.secondary

            var rays = Path()
            for index in 0..<8 {
                let angle = CGFloat(index) * .pi / 4
                rays.move(to: CGPoint(
                    x: center.x + cos(angle) * rayInner,
                    y: center.y + sin(angle) * rayInner
                ))
                rays.addLine(to: CGPoint(
                    x: center.x + cos(angle) * rayOuter,
                    y: center.y + sin(angle) * rayOuter
                ))
            }
            context.stroke(
                rays,
                with: .color(color.opacity(isActive ? 1 : 0.62)),
                style: StrokeStyle(lineWidth: isActive ? 2.0 : 1.6, lineCap: .round)
            )

            let coreRect = CGRect(
                x: center.x - coreRadius,
                y: center.y - coreRadius,
                width: coreRadius * 2,
                height: coreRadius * 2
            )
            let core = Path(ellipseIn: coreRect)
            if isActive {
                context.fill(core, with: .color(color))
                context.addFilter(.blur(radius: 3.5))
                context.fill(Path(ellipseIn: coreRect.insetBy(dx: -2.5, dy: -2.5)), with: .color(color.opacity(0.26)))
            } else {
                context.stroke(core, with: .color(color.opacity(0.7)), lineWidth: 1.6)
            }
        }
    }
}

private struct SolarAtmosphereView: View {
    let boostLevel: Double

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 24.0)) { timeline in
            Canvas { context, size in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let normalized = CGFloat((min(max(boostLevel, 1.0), 3.0) - 1.0) / 2.0)
                let source = CGPoint(x: 42, y: 48)
                let panelRect = CGRect(origin: .zero, size: size)
                let bloomRadius = max(size.width, size.height) * (0.86 + normalized * 0.16)

                context.fill(
                    Path(panelRect),
                    with: .radialGradient(
                        Gradient(stops: [
                            .init(color: Color.yellow.opacity(0.16 + normalized * 0.06), location: 0.00),
                            .init(color: Color.orange.opacity(0.07 + normalized * 0.03), location: 0.22),
                            .init(color: Color.yellow.opacity(0.025), location: 0.48),
                            .init(color: Color.clear, location: 0.86)
                        ]),
                        center: source,
                        startRadius: 0,
                        endRadius: bloomRadius
                    )
                )

                context.drawLayer { layer in
                    layer.addFilter(.blur(radius: 16))

                    for index in 0..<6 {
                        let phase = time * 0.22 + Double(index) * 0.76
                        let angle = CGFloat(0.10 + Double(index) * 0.20 + sin(phase) * 0.028)
                        let spread = CGFloat(0.055 + normalized * 0.014)
                        let length = max(size.width, size.height) * (1.28 + normalized * 0.12)
                        let start = CGFloat(12 + index * 12)

                        var ray = Path()
                        ray.move(to: CGPoint(
                            x: source.x + cos(angle) * start,
                            y: source.y + sin(angle) * start
                        ))
                        ray.addLine(to: CGPoint(
                            x: source.x + cos(angle - spread) * length,
                            y: source.y + sin(angle - spread) * length
                        ))
                        ray.addLine(to: CGPoint(
                            x: source.x + cos(angle + spread) * length,
                            y: source.y + sin(angle + spread) * length
                        ))
                        ray.closeSubpath()

                        let shimmer = CGFloat((sin(phase * 0.8) + 1) / 2)
                        layer.fill(
                            ray,
                            with: .linearGradient(
                                Gradient(stops: [
                                    .init(color: Color.yellow.opacity(0.060 + shimmer * 0.018), location: 0.00),
                                    .init(color: Color.orange.opacity(0.020), location: 0.35),
                                    .init(color: Color.clear, location: 1.00)
                                ]),
                                startPoint: source,
                                endPoint: CGPoint(
                                    x: source.x + cos(angle) * length,
                                    y: source.y + sin(angle) * length
                                )
                            )
                        )
                    }
                }
            }
            .drawingGroup(opaque: false)
        }
        .blendMode(.screen)
        .opacity(0.78)
        .allowsHitTesting(false)
    }
}

private struct BoostSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let isActive: Bool
    let isEnabled: Bool

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let progress = CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
                .clamped(to: 0...1)
            let knobSize: CGFloat = 20
            let knobX = progress * (width - knobSize) + knobSize / 2

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .frame(height: 6)

                Capsule()
                    .fill((isActive ? Color.yellow : Color.secondary).opacity(isActive ? 0.82 : 0.42))
                    .frame(width: max(knobX, 6), height: 6)

                Circle()
                    .fill(Color.white.opacity(isEnabled ? 0.94 : 0.52))
                    .frame(width: knobSize, height: knobSize)
                    .shadow(color: Color.black.opacity(0.22), radius: 3, y: 1)
                    .position(x: knobX, y: proxy.size.height / 2)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard isEnabled else { return }
                        let clampedX = min(max(gesture.location.x, knobSize / 2), width - knobSize / 2)
                        let nextProgress = Double((clampedX - knobSize / 2) / (width - knobSize))
                        value = range.lowerBound + nextProgress * (range.upperBound - range.lowerBound)
                    }
            )
        }
        .frame(height: 24)
        .opacity(isEnabled ? 1 : 0.48)
    }
}

private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

private struct BoostPanelView: View {
    @ObservedObject var app: XDRApp
    @State private var activationGlow = false

    private var boostBinding: Binding<Double> {
        Binding(
            get: { app.effectiveBoostLevel },
            set: { app.setBoostLevel($0) }
        )
    }

    private var activeBinding: Binding<Bool> {
        Binding(
            get: { app.isActive },
            set: { enabled in
                if enabled != app.isActive {
                    app.toggleXDR()
                }
            }
        )
    }

    private var loginBinding: Binding<Bool> {
        Binding(
            get: { app.startsAtLogin },
            set: { app.setStartsAtLogin($0) }
        )
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            ZStack {
                if app.isActive && app.isPanelVisible {
                    SolarAtmosphereView(boostLevel: app.effectiveBoostLevel)
                        .transition(.opacity)
                }

                panelContent
                    .frame(width: 292)
                    .padding(18)
            }
                .frame(width: 330, height: 344)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay { activationGlowOverlay }
                .onChange(of: app.activationPulse) { _, _ in
                    playActivationGlow()
                }
                .animation(.easeOut(duration: 0.28), value: app.isActive)
        } else {
            panelContent
                .frame(width: 292)
                .padding(18)
                .background(
                    Color.primary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 28, style: .continuous)
                )
        }
    }

    private var panelContent: some View {
        VStack(spacing: 13) {
            header
            Divider().opacity(0.38)
            controls
            Divider().opacity(0.26)
            settings
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            RadiantSunIcon(boostLevel: app.effectiveBoostLevel, isActive: app.isActive)
                .frame(width: 24, height: 24)
                .animation(.spring(response: 0.28, dampingFraction: 0.72), value: app.effectiveBoostLevel)
                .animation(.spring(response: 0.24, dampingFraction: 0.7), value: app.isActive)

            VStack(alignment: .leading, spacing: 1) {
                Text("Sunray Scanout")
                    .font(.system(size: 16, weight: .semibold))
                Text(app.isSupported ? "Liquid Retina XDR" : "XDR unavailable")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()
        }
    }

    @ViewBuilder
    private var activationGlowOverlay: some View {
        RoundedRectangle(cornerRadius: 28, style: .continuous)
            .strokeBorder(
                LinearGradient(
                    colors: [
                        Color.yellow.opacity(0.85),
                        Color.white.opacity(0.75),
                        Color.yellow.opacity(0.25),
                        Color.clear
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: activationGlow ? 1.6 : 0.4
            )
            .shadow(color: Color.yellow.opacity(activationGlow ? 0.46 : 0), radius: 18)
            .opacity(activationGlow ? 1 : 0)
            .allowsHitTesting(false)
    }

    private func playActivationGlow() {
        guard app.isActive else { return }

        activationGlow = false
        withAnimation(.easeOut(duration: 0.14)) {
            activationGlow = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.62) {
            withAnimation(.easeOut(duration: 0.55)) {
                activationGlow = false
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    // The gain actually written, not the slider position. When
                    // headroom is lower than the requested level these differ,
                    // and showing the request would be a lie about the screen.
                    Text(formattedBoost(app.isActive ? Double(app.appliedGain) : app.effectiveBoostLevel))
                        .font(.system(size: 29, weight: .semibold, design: .default))
                        .monospacedDigit()
                    Text(app.statusLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Toggle("", isOn: activeBinding)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(.yellow)
                    .disabled(!app.isSupported)
            }

            BoostSlider(
                value: boostBinding,
                range: 1.0...max(app.maxBoostLevel, 1.1),
                isActive: app.isActive,
                isEnabled: app.isSupported
            )

            HStack {
                Text("1x")
                Spacer()
                Text(formattedBoost(app.maxBoostLevel))
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.tertiary)

            HStack(spacing: 7) {
                presetButton("Soft", value: 1.5)
                presetButton("2x", value: 2.0)
                presetButton("Max", value: app.maxBoostLevel)
            }
        }
    }

    @ViewBuilder
    private func presetButtonBackground(selected: Bool) -> some View {
        if #available(macOS 26.0, *) {
            Capsule()
                .fill(selected ? Color.yellow.opacity(0.20) : Color.clear)
        } else {
            Capsule()
                .fill(selected ? Color.yellow.opacity(0.20) : Color.primary.opacity(0.04))
        }
    }

    private var settings: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 10) {
                    Text("Start with macOS")
                        .font(.system(size: 12, weight: .medium))

                    Toggle("", isOn: loginBinding)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                Spacer()

                utilityIconButton(
                    symbol: "circle.lefthalf.filled",
                    isActive: app.bypassEnabled,
                    help: "Compare — temporarily bypass the boost"
                ) {
                    app.toggleBypass()
                }
                .disabled(!app.isSupported || !app.isActive)

                utilityIconButton(
                    symbol: "arrow.clockwise",
                    isActive: false,
                    help: "Check for updates"
                ) {
                    app.checkForUpdates()
                }
            }

            Divider().opacity(0.34)

            compactLabel("keyboard", "Ctrl Option Cmd V")

            HStack(spacing: 7) {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 14)
                Text("Survives Space switches")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    app.quit()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "power")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Exit")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help("Exit Sunray Scanout")
            }

            if !app.isSupported {
                Text("Requires a MacBook Pro Liquid Retina XDR display.")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func utilityIconButton(
        symbol: String,
        isActive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isActive ? .yellow : .secondary)
        .background(
            Circle()
                .fill(isActive ? Color.yellow.opacity(0.18) : Color.primary.opacity(0.05))
        )
        .overlay(
            Circle()
                .strokeBorder(Color.primary.opacity(isActive ? 0.16 : 0.08), lineWidth: 1)
        )
        .help(help)
    }

    private func presetButton(_ title: String, value: Double) -> some View {
        let selected = abs(value - app.effectiveBoostLevel) < 0.05
        return Button {
            app.setBoostLevel(value)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? .primary : .secondary)
        .contentShape(Capsule())
        .background { presetButtonBackground(selected: selected) }
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(selected ? 0.16 : 0.08), lineWidth: 1)
        )
        .disabled(!app.isSupported || value > app.maxBoostLevel + 0.01)
    }

    private func compactLabel(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
                .frame(width: 14)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let delegate = XDRApp()
app.delegate = delegate

// SIGTERM is how `--kill`, `launchctl unload` and logout all stop us, so it is
// the path that most needs to put the display back. `signal(2)` handlers ran
// `exit(0)` directly, which skips applicationWillTerminate — the boosted
// transfer table stayed applied with no process left alive to restore it, and
// the documented emergency kill was the one route that could not clean up.
//
// A dispatch source delivers on the main queue instead of in signal context, so
// the normal AppKit termination path (and with it deactivate/restore) can run.
// SIG_IGN stops the default disposition from killing us first.
let terminationSignals: [DispatchSourceSignal] = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { NSApp.terminate(nil) }
    source.resume()
    return source
}

app.run()
