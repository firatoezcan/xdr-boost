import Cocoa
import MetalKit
import Carbon.HIToolbox

// MARK: - Kill switch: `xdr-boost --kill` terminates any running instance
if CommandLine.arguments.contains("--kill") || CommandLine.arguments.contains("-k") {
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    proc.arguments = ["-f", "xdr-boost"]
    proc.standardOutput = pipe
    proc.standardError = pipe
    try? proc.run()
    proc.waitUntilExit()
    fputs("All xdr-boost instances killed\n", stderr)
    exit(0)
}

class Renderer: NSObject, MTKViewDelegate {
    var commandQueue: MTLCommandQueue
    init(device: MTLDevice) { self.commandQueue = device.makeCommandQueue()! }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let desc = view.currentRenderPassDescriptor,
              let buf = commandQueue.makeCommandBuffer(),
              let enc = buf.makeRenderCommandEncoder(descriptor: desc) else { return }
        enc.endEncoding()
        if let drawable = view.currentDrawable {
            buf.present(drawable)
        }
        buf.commit()
    }
}

// MARK: - Gamma table helpers

let kGammaTableSize: UInt32 = 256

func captureGammaTable(displayId: CGDirectDisplayID) -> ([CGGammaValue], [CGGammaValue], [CGGammaValue])? {
    var r = [CGGammaValue](repeating: 0, count: Int(kGammaTableSize))
    var g = [CGGammaValue](repeating: 0, count: Int(kGammaTableSize))
    var b = [CGGammaValue](repeating: 0, count: Int(kGammaTableSize))
    var count: UInt32 = 0
    let result = CGGetDisplayTransferByTable(displayId, kGammaTableSize, &r, &g, &b, &count)
    return result == .success ? (r, g, b) : nil
}

// Maps boost level [1.0..4.0] to a safe gamma factor [1.0..safeMax].
// Gamma factors above ~1.6 clip mid-tones and cause a blown-out look.
// safeMax is derived from the display's potential EDR headroom, capped at 1.6.
func safeGammaFactor(boostLevel: Double, screen: NSScreen) -> Float {
    let potential = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
    let safeMax = min(max(potential, 1.0), 1.6)
    let factor = 1.0 + (boostLevel - 1.0) / 3.0 * (safeMax - 1.0)
    return Float(max(1.0, factor))
}

func applyGammaBoost(displayId: CGDirectDisplayID, base: ([CGGammaValue], [CGGammaValue], [CGGammaValue]), factor: Float) {
    var r = base.0, g = base.1, b = base.2
    for i in 0..<r.count { r[i] *= factor }
    for i in 0..<g.count { g[i] *= factor }
    for i in 0..<b.count { b[i] *= factor }
    CGSetDisplayTransferByTable(displayId, kGammaTableSize, &r, &g, &b)
}

class XDRApp: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    // 1x1 pixel overlay — just keeps EDR mode alive on the display
    var overlayWindow: NSWindow?
    var boostView: MTKView?
    var device: MTLDevice!
    var boostRenderer: Renderer?
    var isActive = false
    var shouldBeActive = false
    var boostLevel: Double = 2.0
    var maxEDR: CGFloat = 1.0
    var hotkeyRef: EventHotKeyRef?
    var watchdogTimer: Timer?

    // Gamma table state
    var capturedGamma: ([CGGammaValue], [CGGammaValue], [CGGammaValue])?
    var currentDisplayId: CGDirectDisplayID?

    // Track display topology so we ignore spurious notifications from our own gamma writes
    var trackedDisplayIds: Set<CGDirectDisplayID> = []

    var toggleItem: NSMenuItem!
    var shortcutItem: NSMenuItem!
    var boostItems: [NSMenuItem] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let dev = MTLCreateSystemDefaultDevice() else {
            fputs("No Metal device\n", stderr); exit(1)
        }
        device = dev
        maxEDR = NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
        guard maxEDR > 1.0 else {
            fputs("Display doesn't support XDR\n", stderr); exit(1)
        }

        if CommandLine.arguments.count > 1, let v = Double(CommandLine.arguments[1]) {
            boostLevel = min(max(v, 1.0), Double(maxEDR))
        }

        setupStatusBar()
        registerGlobalHotkey()
        observeSleepWake()
        fputs("XDR Boost ready — click menu bar icon or press Ctrl+Option+Cmd+V to toggle\n", stderr)
        fputs("Emergency kill: run `xdr-boost --kill` or press Ctrl+Option+Cmd+V\n", stderr)
        fputs("Max EDR: \(maxEDR)x\n", stderr)
    }

    // MARK: - Global Hotkey (Ctrl+Option+Cmd+V)

    func registerGlobalHotkey() {
        let hotkeyID = EventHotKeyID(signature: OSType(0x58445242), id: 1) // "XDRB"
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
            var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { (_, event, userData) -> OSStatus in
                let app = Unmanaged<XDRApp>.fromOpaque(userData!).takeUnretainedValue()
                DispatchQueue.main.async { app.toggleXDR() }
                return noErr
            }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), nil)
        } else {
            fputs("Could not register global hotkey (Ctrl+Option+Cmd+V)\n", stderr)
        }
    }

    // MARK: - Status Bar

    func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = "☀"
        }

        let menu = NSMenu()

        toggleItem = NSMenuItem(title: "Turn On", action: #selector(toggleXDR), keyEquivalent: "b")
        toggleItem.target = self
        menu.addItem(toggleItem)

        shortcutItem = NSMenuItem(title: "Shortcut: Ctrl+Option+Cmd+V", action: nil, keyEquivalent: "")
        shortcutItem.isEnabled = false
        menu.addItem(shortcutItem)

        menu.addItem(NSMenuItem.separator())

        let levelHeader = NSMenuItem(title: "Brightness Level", action: nil, keyEquivalent: "")
        levelHeader.isEnabled = false
        menu.addItem(levelHeader)

        let levels: [(String, Double)] = [
            ("Low — Subtle", 1.5),
            ("Medium — Normal", 2.0),
            ("High — Bright", 3.0),
            ("Max XDR", 4.0),
        ]

        for (title, level) in levels {
            let item = NSMenuItem(title: title, action: #selector(setBoostLevel(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(level * 100)
            item.state = (level == boostLevel) ? .on : .off
            menu.addItem(item)
            boostItems.append(item)
        }

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    // MARK: - Watchdog & Display Changes

    func observeSleepWake() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleDisplayChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(screensWake),
            name: NSWorkspace.screensDidWakeNotification, object: nil)

        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self, self.shouldBeActive else { return }

            if let window = self.overlayWindow {
                if !window.isVisible {
                    window.orderFrontRegardless()
                    fputs("Watchdog — window restored\n", stderr)
                }
            } else {
                self.isActive = false
                self.maxEDR = NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
                if self.maxEDR > 1.0 {
                    self.activate()
                    fputs("Watchdog — XDR recreated\n", stderr)
                }
            }
        }
    }

    @objc func screensWake() {
        guard isActive, let displayId = currentDisplayId, let gamma = capturedGamma, let screen = NSScreen.main else { return }
        applyGammaBoost(displayId: displayId, base: gamma, factor: safeGammaFactor(boostLevel: boostLevel, screen: screen))
        fputs("Screens woke — gamma reapplied\n", stderr)
    }

    @objc func handleDisplayChange() {
        // Check if the display topology actually changed (a new/removed display, or different main display).
        // We must ignore notifications fired by our own CGSetDisplayTransferByTable / CGDisplayRestoreColorSyncSettings calls.
        let newIds = Set(NSScreen.screens.compactMap {
            $0.deviceDescription[NSDeviceDescriptionKey(rawValue: "NSScreenNumber")] as? CGDirectDisplayID
        })
        let newMainId = NSScreen.main.flatMap {
            $0.deviceDescription[NSDeviceDescriptionKey(rawValue: "NSScreenNumber")] as? CGDirectDisplayID
        }
        guard newIds != trackedDisplayIds || newMainId != currentDisplayId else { return }
        trackedDisplayIds = newIds

        maxEDR = NSScreen.main?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0
        if isActive {
            deactivate()
            if maxEDR > 1.0 && shouldBeActive {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.activate()
                    fputs("Display changed — XDR refreshed\n", stderr)
                }
            }
        }
    }

    // MARK: - Toggle

    @objc func toggleXDR() {
        if isActive {
            shouldBeActive = false
            deactivate()
        } else {
            shouldBeActive = true
            activate()
        }
    }

    @objc func setBoostLevel(_ sender: NSMenuItem) {
        boostLevel = Double(sender.tag) / 100.0
        for item in boostItems {
            item.state = (item.tag == sender.tag) ? .on : .off
        }
        if isActive, let displayId = currentDisplayId, let gamma = capturedGamma, let screen = NSScreen.main {
            applyGammaBoost(displayId: displayId, base: gamma, factor: safeGammaFactor(boostLevel: boostLevel, screen: screen))
        }
    }

    // MARK: - XDR Overlay + Gamma boost

    func activate() {
        guard let screen = NSScreen.main else { return }
        guard let displayId = screen.deviceDescription[NSDeviceDescriptionKey(rawValue: "NSScreenNumber")] as? CGDirectDisplayID else { return }

        // Capture the current gamma table before we modify it
        guard let gamma = captureGammaTable(displayId: displayId) else {
            fputs("Failed to capture gamma table\n", stderr); return
        }
        capturedGamma = gamma
        currentDisplayId = displayId

        // 1x1 pixel window — just enough to keep EDR mode active on the display.
        // The actual brightness boost comes from the gamma table below.
        let tinyRect = NSRect(x: screen.frame.origin.x, y: screen.frame.origin.y + screen.frame.height - 1, width: 1, height: 1)
        let window = NSWindow(contentRect: tinyRect, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        if #available(macOS 13.0, *) {
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle, .canJoinAllApplications]
        } else {
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        }

        let edrView = MTKView(frame: NSRect(x: 0, y: 0, width: 1, height: 1), device: device)
        edrView.colorPixelFormat = .rgba16Float
        edrView.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        edrView.layer?.isOpaque = false
        edrView.preferredFramesPerSecond = 10
        // Value > 1.0 signals the display driver to enter EDR mode
        edrView.clearColor = MTLClearColor(red: 2.0, green: 2.0, blue: 2.0, alpha: 1.0)
        if let layer = edrView.layer as? CAMetalLayer {
            layer.wantsExtendedDynamicRangeContent = true
        }
        boostRenderer = Renderer(device: device)
        edrView.delegate = boostRenderer
        edrView.wantsLayer = true

        window.contentView = edrView
        window.orderFrontRegardless()
        overlayWindow = window
        boostView = edrView

        // Apply gamma boost — this is what actually makes the screen brighter.
        // Unlike the multiply overlay, gamma table changes survive Stage Manager transitions.
        applyGammaBoost(displayId: displayId, base: gamma, factor: safeGammaFactor(boostLevel: boostLevel, screen: screen))

        trackedDisplayIds = Set(NSScreen.screens.compactMap {
            $0.deviceDescription[NSDeviceDescriptionKey(rawValue: "NSScreenNumber")] as? CGDirectDisplayID
        })
        isActive = true
        statusItem.button?.title = "☀︎"
        toggleItem.title = "Turn Off"
        fputs("XDR ON — \(boostLevel)x (gamma)\n", stderr)
    }

    func deactivate() {
        overlayWindow?.orderOut(nil)
        overlayWindow = nil
        boostView = nil
        boostRenderer = nil

        // Restore original gamma table
        CGDisplayRestoreColorSyncSettings()
        capturedGamma = nil
        currentDisplayId = nil

        isActive = false
        statusItem.button?.title = "☀"
        toggleItem.title = "Turn On"
        fputs("XDR OFF\n", stderr)
    }

    @objc func quit() {
        deactivate()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let del = XDRApp()
app.delegate = del
signal(SIGINT) { _ in exit(0) }
signal(SIGTERM) { _ in exit(0) }
app.run()
