cat << 'EOF' > /tmp/install_trackpad_magic.sh
#!/bin/zsh
set -e
killall -9 TrackpadEdgeMeter TrackpadMagic 2>/dev/null || true
rm -rf /Applications/TrackpadEdgeMeter.app /Applications/TrackpadMagic.app /tmp/TrackpadMagic* /tmp/IconSet.iconset /tmp/make_icon.swift 2>/dev/null || true
mkdir -p /Applications/TrackpadMagic.app/Contents/MacOS /Applications/TrackpadMagic.app/Contents/Resources /tmp/IconSet.iconset

cat << 'IC' > /tmp/make_icon.swift
import Cocoa

let sizes = [16, 32, 128, 256, 512]
for s in sizes {
    for scale in [1, 2] {
        let px = s * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let fpx = CGFloat(px)
        let bg = NSBezierPath(roundedRect: NSRect(x: fpx * 0.06, y: fpx * 0.06, width: fpx * 0.88, height: fpx * 0.88),
                              xRadius: fpx * 0.22, yRadius: fpx * 0.22)
        NSColor(calibratedWhite: 0.08, alpha: 1.0).setFill()
        bg.fill()
        NSColor(calibratedWhite: 0.94, alpha: 1.0).setFill()
        let barW = max(2, fpx * 0.055)
        let padY = fpx * 0.22
        let h = fpx * 0.56
        NSBezierPath(roundedRect: NSRect(x: fpx * 0.25, y: padY, width: barW, height: h), xRadius: barW * 0.5, yRadius: barW * 0.5).fill()
        NSBezierPath(roundedRect: NSRect(x: fpx * 0.75 - barW, y: padY, width: barW, height: h), xRadius: barW * 0.5, yRadius: barW * 0.5).fill()
        NSGraphicsContext.restoreGraphicsState()
        let name = scale == 1 ? "icon_\(s)x\(s).png" : "icon_\(s)x\(s)@2x.png"
        let data = rep.representation(using: .png, properties: [:])!
        try! data.write(to: URL(fileURLWithPath: "/tmp/IconSet.iconset/\(name)"))
    }
}
IC
swift /tmp/make_icon.swift
iconutil -c icns /tmp/IconSet.iconset -o /Applications/TrackpadMagic.app/Contents/Resources/AppIcon.icns

cat << 'SW' > /tmp/TrackpadMagic.swift
import Cocoa
import CoreGraphics
import Darwin
import CoreAudio

typealias MTDeviceRef = UnsafeMutableRawPointer
struct MTPoint { var x: Float; var y: Float }
struct MTReadout { var pos: MTPoint; var vel: MTPoint }
struct MTTouch {
    var frame: Int32; var timestamp: Double; var pathIndex: Int32; var state: UInt32
    var fingerID: Int32; var handID: Int32; var normalizedVector: MTReadout
    var zTotal: Float; var field9: Int32; var angle: Float; var majorAxis: Float
    var minorAxis: Float; var absoluteVector: MTReadout; var field14: Int32
    var field15: Int32; var zDensity: Float
}
typealias MTContactCallback = @convention(c) (MTDeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
typealias MTCreateListFn = @convention(c) () -> Unmanaged<CFArray>?
typealias MTRegisterCbFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
typealias MTStartFn = @convention(c) (MTDeviceRef, Int32) -> Void
typealias DSGetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
typealias DSSetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

final class GestureEngine {
    static let shared = GestureEngine()
    private var mtRegisterCb: MTRegisterCbFn?
    private var mtStart: MTStartFn?
    private var dsGetBrightness: DSGetFn?
    private var dsSetBrightness: DSSetFn?
    private var retainedDevices: [AnyObject] = []
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var volTimer: Timer?
    private var targetVolume: Float?
    private var lastYRight: Float?
    private var lastYLeft: Float?
    private var lastBriTime: TimeInterval = 0
    private var inEdgeZone = false {
        didSet {
            guard oldValue != inEdgeZone else { return }
            let nowLocked = inEdgeZone
            DispatchQueue.main.async {
                if nowLocked {
                    let loc = NSEvent.mouseLocation
                    let screenH = NSScreen.main?.frame.height ?? 0
                    self.anchorPoint = CGPoint(x: loc.x, y: max(0, screenH - loc.y))
                    CGAssociateMouseAndMouseCursorPosition(0)
                    NSCursor.hide()
                } else {
                    if let anchor = self.anchorPoint {
                        CGWarpMouseCursorPosition(anchor)
                    }
                    CGAssociateMouseAndMouseCursorPosition(1)
                    NSCursor.unhide()
                    self.anchorPoint = nil
                }
            }
        }
    }
    private var anchorPoint: CGPoint?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        loadAPIs()
        installMouseTap()
        startVolumeSmoother()
        for dev in createDevices() {
            mtRegisterCb?(dev, GestureEngine.callback)
            mtStart?(dev, 0)
        }
    }

    private func installMouseTap() {
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue) |
            (1 << CGEventType.otherMouseDragged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, refcon in
                guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
                let eng = Unmanaged<GestureEngine>.fromOpaque(refcon).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let t = eng.eventTap { CGEvent.tapEnable(tap: t, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                if eng.inEdgeZone {
                    if let anchor = eng.anchorPoint {
                        CGWarpMouseCursorPosition(anchor)
                    }
                    return nil
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let src = runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func startVolumeSmoother() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.volTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
                guard let self = self, let target = self.targetVolume else { return }
                let cur = self.getSystemVolume()
                let diff = target - cur
                if abs(diff) < 0.004 {
                    self.writeSystemVolume(target)
                    self.targetVolume = nil
                } else {
                    self.writeSystemVolume(cur + diff * 0.45)
                }
            }
        }
    }

    private func loadAPIs() {
        if let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY) {
            if let s = dlsym(h, "MTRegisterContactFrameCallback") { mtRegisterCb = unsafeBitCast(s, to: MTRegisterCbFn.self) }
            if let s = dlsym(h, "MTDeviceStart") { mtStart = unsafeBitCast(s, to: MTStartFn.self) }
        }
        for p in [
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness"
        ] {
            if let h = dlopen(p, RTLD_LAZY) {
                if dsGetBrightness == nil, let g = dlsym(h, "DisplayServicesGetBrightness") {
                    dsGetBrightness = unsafeBitCast(g, to: DSGetFn.self)
                }
                if dsSetBrightness == nil, let s = dlsym(h, "DisplayServicesSetBrightness") {
                    dsSetBrightness = unsafeBitCast(s, to: DSSetFn.self)
                }
            }
        }
    }

    private func createDevices() -> [MTDeviceRef] {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY),
              let sym = dlsym(h, "MTDeviceCreateList") else { return [] }
        let fn = unsafeBitCast(sym, to: MTCreateListFn.self)
        guard let cfArr = fn()?.takeRetainedValue() else { return [] }
        let objs = cfArr as [AnyObject]
        retainedDevices = objs
        return objs.map { Unmanaged.passUnretained($0).toOpaque() }
    }

    private func defaultOutputDevice() -> AudioObjectID {
        var devID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return devID
    }

    private func getSystemVolume() -> Float {
        let devID = defaultOutputDevice()
        guard devID != 0 else { return 0.5 }
        var vol = Float32(0.5)
        var size = UInt32(MemoryLayout<Float32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(devID, &addr) {
            AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &vol)
            return vol
        }
        for ch: AudioObjectPropertyElement in [1, 2] {
            addr.mElement = ch
            if AudioObjectHasProperty(devID, &addr) {
                AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &vol)
                return vol
            }
        }
        return vol
    }

    private func writeSystemVolume(_ val: Float) {
        let devID = defaultOutputDevice()
        let clamped = max(0.0, min(1.0, val))
        if devID != 0 {
            var vol = Float32(clamped)
            let size = UInt32(MemoryLayout<Float32>.size)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(devID, &addr) {
                AudioObjectSetPropertyData(devID, &addr, 0, nil, size, &vol)
                return
            }
            for ch: AudioObjectPropertyElement in [1, 2] {
                addr.mElement = ch
                if AudioObjectHasProperty(devID, &addr) {
                    AudioObjectSetPropertyData(devID, &addr, 0, nil, size, &vol)
                }
            }
        }
    }

    private func nudgeVolume(_ delta: Float) {
        let base = targetVolume ?? getSystemVolume()
        targetVolume = max(0.0, min(1.0, base + delta))
    }

    private func setBrightnessDelta(_ delta: Float) {
        let now = Date().timeIntervalSince1970
        guard now - lastBriTime > 0.03 else { return }
        lastBriTime = now
        let displayID = CGMainDisplayID()
        var cur: Float = 0.5
        if let getFn = dsGetBrightness, let setFn = dsSetBrightness {
            _ = getFn(displayID, &cur)
            _ = setFn(displayID, max(0.0, min(1.0, cur + delta)))
        }
    }

    static let callback: MTContactCallback = { _, rawTouches, count, _, _ in
        let engine = GestureEngine.shared
        guard let rawTouches = rawTouches, count > 0 else {
            engine.inEdgeZone = false
            return 0
        }
        let touches = rawTouches.bindMemory(to: MTTouch.self, capacity: Int(count))
        let edge: Float = 0.04
        var seenR = false, seenL = false
        for i in 0..<Int(count) {
            let t = touches[i]
            if t.state < 3 { continue }
            let x = t.normalizedVector.pos.x
            let y = t.normalizedVector.pos.y
            if x > (1.0 - edge) {
                seenR = true
                if let prev = engine.lastYRight {
                    let dy = y - prev
                    if abs(dy) > 0.012 {
                        engine.nudgeVolume(dy * 0.65)
                        engine.lastYRight = y
                    }
                } else {
                    engine.lastYRight = y
                }
            } else if x < edge {
                seenL = true
                if let prev = engine.lastYLeft {
                    let dy = y - prev
                    if abs(dy) > 0.012 {
                        engine.setBrightnessDelta(dy * 0.65)
                        engine.lastYLeft = y
                    }
                } else {
                    engine.lastYLeft = y
                }
            }
        }
        if !seenR { engine.lastYRight = nil }
        if !seenL { engine.lastYLeft = nil }
        engine.inEdgeZone = (seenR || seenL)
        return 0
    }
}

final class AppController: NSObject, NSApplicationDelegate {
    private var setupWindow: NSWindow?
    private let setupKey = "TrackpadMagicEdgesSetupDone_v6"

    func applicationDidFinishLaunching(_ notification: Notification) {
        GestureEngine.shared.start()
        if !UserDefaults.standard.bool(forKey: setupKey) {
            NSApp.setActivationPolicy(.regular)
            showSetupWindow()
        } else {
            NSApp.setActivationPolicy(.prohibited)
        }
    }

    private func showSetupWindow() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 175),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.center()
        win.title = "TrackpadMagic"
        win.isReleasedWhenClosed = false
        let info = NSTextField(labelWithString: "Bedienungshilfen & Eingabeüberwachung aktivieren, dann Fertig klicken.")
        info.frame = NSRect(x: 24, y: 108, width: 372, height: 40)
        let axBtn = NSButton(title: "Bedienungshilfen", target: self, action: #selector(openAX))
        axBtn.frame = NSRect(x: 24, y: 54, width: 178, height: 34)
        let imBtn = NSButton(title: "Eingabeüberwachung", target: self, action: #selector(openIM))
        imBtn.frame = NSRect(x: 218, y: 54, width: 178, height: 34)
        let doneBtn = NSButton(title: "Fertig & nie wieder öffnen", target: self, action: #selector(finishSetup))
        doneBtn.frame = NSRect(x: 218, y: 14, width: 178, height: 30)
        [info, axBtn, imBtn, doneBtn].forEach { win.contentView?.addSubview($0) }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setupWindow = win
    }

    @objc private func openAX() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openIM() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func finishSetup() {
        UserDefaults.standard.set(true, forKey: setupKey)
        setupWindow?.orderOut(nil)
        setupWindow = nil
        NSApp.setActivationPolicy(.prohibited)
    }
}

private let appDelegate = AppController()
let app = NSApplication.shared
app.delegate = appDelegate
app.run()
SW

swiftc -O /tmp/TrackpadMagic.swift -framework CoreAudio -o /Applications/TrackpadMagic.app/Contents/MacOS/TrackpadMagic

cat << 'PL' > /Applications/TrackpadMagic.app/Contents/Info.plist
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>TrackpadMagic</string>
    <key>CFBundleIdentifier</key><string>com.steffen.TrackpadMagic</string>
    <key>CFBundleName</key><string>TrackpadMagic</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSUIElement</key><true/>
</dict></plist>
PL

xattr -cr /Applications/TrackpadMagic.app
codesign --force --deep --sign - /Applications/TrackpadMagic.app
touch /Applications/TrackpadMagic.app
killall -9 Finder 2>/dev/null || true
open -n /Applications/TrackpadMagic.app
EOF
chmod +x /tmp/install_trackpad_magic.sh && /tmp/install_trackpad_magic.sh