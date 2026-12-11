import AppKit
import ApplicationServices
import CoreMedia
import ScreenCaptureKit

/// Turns the physical displays into one wide display.
///
/// macOS gets a virtual display as wide as all physical displays together (2 × 2560×1440 → 5120×1440).
/// That virtual display is where apps, the menu bar, the Dock and the cursor live. Span captures it and
/// shows each physical display its own slice, in a full-screen window that ignores the mouse.
@MainActor
final class Spanner: NSObject, SCStreamOutput, SCStreamDelegate {
    private(set) var isRunning = false
    /// Called when the span stops on its own (for example when capture fails).
    var onStop: (() -> Void)?

    private var virtualDisplay: CGVirtualDisplay?
    private var virtualID: CGDirectDisplayID = 0
    private var physical: [CGDirectDisplayID] = []            // left to right
    private var originalOrigins: [CGDirectDisplayID: CGPoint] = [:]
    private var slices: [CGRect] = []                          // each physical display's part of the virtual display, in its local points
    private var stream: SCStream?
    private var overlays: [NSWindow] = []
    private var sliceLayers: [CALayer] = []
    private var mouseMonitor: Any?

    enum SpanError: LocalizedError {
        case needTwoDisplays, virtualDisplayFailed, captureFailed

        var errorDescription: String? {
            switch self {
            case .needTwoDisplays: "Span needs at least two displays side by side."
            case .virtualDisplayFailed: "macOS refused to create the virtual display."
            case .captureFailed: "Could not capture the virtual display. Check the Screen Recording permission."
            }
        }
    }

    // MARK: - Start / stop

    func start() async throws {
        guard !isRunning else { return }

        // The physical displays, left to right, and where they are now (to put them back later).
        let ids = activeDisplays()
            .filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            .sorted { CGDisplayBounds($0).minX < CGDisplayBounds($1).minX }
        guard ids.count >= 2 else { throw SpanError.needTwoDisplays }
        physical = ids
        originalOrigins = Dictionary(uniqueKeysWithValues: ids.map { ($0, CGDisplayBounds($0).origin) })

        // Lay the physical displays side by side, top-aligned, inside one wide canvas.
        var x: CGFloat = 0
        slices = ids.map { id in
            let size = CGDisplayBounds(id).size
            defer { x += size.width }
            return CGRect(x: x, y: 0, width: size.width, height: size.height)
        }
        let width = Int(x)
        let height = Int(slices.map(\.height).max() ?? 0)
        let millimeters = ids.map { CGDisplayScreenSize($0) }
        let size = CGSize(width: millimeters.map(\.width).reduce(0, +), height: millimeters.map(\.height).max() ?? 0)

        guard let display = makeVirtualDisplay(width: width, height: height, sizeInMillimeters: size) else {
            throw SpanError.virtualDisplayFailed
        }
        virtualDisplay = display
        virtualID = display.displayID

        do {
            try await bringUp(width: width, height: height)
            isRunning = true
        } catch {
            await stop() // never leave the screens covered
            throw error
        }
    }

    func stop() async {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil

        if let stream { try? await stream.stopCapture() }
        stream = nil
        overlays.forEach { $0.orderOut(nil) }
        overlays = []
        sliceLayers = []

        if virtualDisplay != nil {
            // Hand every window back to the physical display under its slice, before the virtual display goes away.
            let origin = CGDisplayBounds(virtualID).origin
            await moveWindows(from: slices.map { $0.offsetBy(dx: origin.x, dy: origin.y) },
                        to: physical.map { CGDisplayBounds($0) })
            virtualDisplay = nil
            _ = await waitUntil { !self.activeDisplays().contains(self.virtualID) }

            // Put the physical displays back where they were.
            let online = Set(activeDisplays())
            configure { config in
                for (id, origin) in originalOrigins where online.contains(id) {
                    CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y))
                }
            }
        }
        isRunning = false
    }

    private func bringUp(width: Int, height: Int) async throws {
        guard await waitUntil({ self.activeDisplays().contains(self.virtualID) }) else {
            throw SpanError.virtualDisplayFailed
        }

        // The virtual display becomes the main display at (0,0). The physical displays only touch its
        // bottom-right corner, so the cursor has no edge to slide off.
        configure { config in
            CGConfigureDisplayOrigin(config, virtualID, 0, 0)
            var px = Int32(width)
            for (id, slice) in zip(physical, slices) {
                CGConfigureDisplayOrigin(config, id, px, Int32(height))
                px += Int32(slice.width)
            }
        }
        try? await Task.sleep(nanoseconds: 700_000_000) // let macOS and NSScreen catch up

        try await startCapture(width: width, height: height)

        for (id, slice) in zip(physical, slices) {
            guard let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { continue }
            let rect = CGRect(x: slice.minX / CGFloat(width), y: 0,
                              width: slice.width / CGFloat(width), height: slice.height / CGFloat(height))
            showOverlay(on: screen, contentsRect: rect)
        }

        // Windows that were on the physical displays move to the same spot on the virtual one.
        await moveWindows(from: physical.map { CGDisplayBounds($0) }, to: slices)

        CGDisplayMoveCursorToPoint(virtualID, CGPoint(x: width / 2, y: height / 2))
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepCursorOnVirtualDisplay() }
        }
    }

    // MARK: - Virtual display

    private func makeVirtualDisplay(width: Int, height: Int, sizeInMillimeters: CGSize) -> CGVirtualDisplay? {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.setDispatchQueue(DispatchQueue.main)
        descriptor.name = "Span"
        descriptor.maxPixelsWide = UInt32(width)
        descriptor.maxPixelsHigh = UInt32(height)
        descriptor.sizeInMillimeters = sizeInMillimeters
        descriptor.vendorID = 0x5350
        descriptor.productID = 0x414E
        descriptor.serialNum = 1

        guard let display = CGVirtualDisplay(descriptor: descriptor), display.displayID != 0 else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: UInt32(width), height: UInt32(height), refreshRate: 60)]
        return display.apply(settings) ? display : nil
    }

    // MARK: - Capture and overlays

    private func startCapture(width: Int, height: Int) async throws {
        var target: SCDisplay?
        for _ in 0..<20 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            target = content.displays.first { $0.displayID == virtualID }
            if target != nil { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard let target else { throw SpanError.captureFailed }

        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = 4

        let stream = SCStream(filter: SCContentFilter(display: target, excludingWindows: []),
                              configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
        try await stream.startCapture()
        self.stream = stream
    }

    private func showOverlay(on screen: NSScreen, contentsRect: CGRect) {
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.setFrame(screen.frame, display: false)
        window.level = .screenSaver // above the menu bar and the Dock
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        window.ignoresMouseEvents = true
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.isReleasedWhenClosed = false

        let layer = CALayer()
        layer.contentsGravity = .resize
        layer.contentsRect = contentsRect
        layer.contentsScale = screen.backingScaleFactor
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.layer = layer // layer-hosting view: we own the layer's contents
        view.wantsLayer = true
        window.contentView = view
        window.orderFrontRegardless()

        overlays.append(window)
        sliceLayers.append(layer)
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: status) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue()
        else { return }

        MainActor.assumeIsolated { // the stream delivers on the main queue
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for layer in sliceLayers { layer.contents = surface }
            CATransaction.commit()
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in
            await self.stop()
            self.onStop?()
        }
    }

    // MARK: - Cursor

    /// Safety net: if the cursor ever slips onto a physical display (where it would be hidden
    /// behind the overlay), put it back on the nearest edge of the virtual display.
    private func keepCursorOnVirtualDisplay() {
        guard let point = CGEvent(source: nil)?.location else { return }
        let bounds = CGDisplayBounds(virtualID)
        guard !bounds.contains(point) else { return }
        let clamped = CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX - 1),
                              y: min(max(point.y, bounds.minY), bounds.maxY - 1))
        CGWarpMouseCursorPosition(clamped)
        CGAssociateMouseAndMouseCursorPosition(1) // no input freeze after the warp
    }

    // MARK: - Windows

    /// Moves every app window whose center is in `sources[i]` to the same spot in `targets[i]`.
    /// Needs the Accessibility permission; without it, windows stay where they are.
    private func moveWindows(from sources: [CGRect], to targets: [CGRect]) async {
        guard AXIsProcessTrusted() else { return }
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.3) // don't hang on a frozen app

        func source(of window: AXUIElement) -> Int? {
            guard let frame = frame(of: window) else { return nil }
            return sources.firstIndex { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }
        }
        let windows = appWindows().filter { source(of: $0) != nil }

        // A full-screen window lives in its own Space on its display and can't be moved.
        // Take it out of full screen first, and put it back once it's on the other display.
        let fullScreen = windows.filter(isFullScreen)
        if !fullScreen.isEmpty {
            fullScreen.forEach { setFullScreen($0, false) }
            try? await Task.sleep(nanoseconds: 1_200_000_000) // exit animation
        }

        for window in windows {
            guard let frame = frame(of: window), let i = source(of: window) else { continue }
            var origin = CGPoint(x: frame.minX - sources[i].minX + targets[i].minX,
                                 y: frame.minY - sources[i].minY + targets[i].minY)
            if let position = AXValueCreate(.cgPoint, &origin) {
                AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
            }
        }

        if !fullScreen.isEmpty {
            try? await Task.sleep(nanoseconds: 300_000_000)
            fullScreen.forEach { setFullScreen($0, true) }
            try? await Task.sleep(nanoseconds: 1_000_000_000) // enter animation, before displays change again
        }
    }

    private func appWindows() -> [AXUIElement] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .flatMap { app -> [AXUIElement] in
                var value: CFTypeRef?
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success
                else { return [] }
                return value as? [AXUIElement] ?? []
            }
    }

    private func isFullScreen(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &value) == .success
            && (value as? Bool) == true
    }

    private func setFullScreen(_ window: AXUIElement, _ on: Bool) {
        AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, on ? kCFBooleanTrue : kCFBooleanFalse)
    }

    private func frame(of window: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &origin)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
    }

    // MARK: - Helpers

    private func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    private func configure(_ body: (CGDisplayConfigRef) -> Void) {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        body(config)
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
