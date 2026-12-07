#if os(iOS)
import CoreImage
import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import UIKit
import os

/// Presents decoded remote video over a black background, preserving the image aspect ratio.
@MainActor
public final class RemoteVideoSurface: UIView, UIGestureRecognizerDelegate {
    /// Called once per session after Metal reports that a rendered frame appeared onscreen.
    /// Set this before submitting frames. Presentation feedback is available on physical iOS devices.
    public var onFirstPresentation: ((UUID) -> Void)?

    private struct Session {
        let id: UUID
        let diagnostics: VideoSessionDiagnostics?
        var hasPresented = false
        var anchor: VideoPresentationAnchor?
    }

    private struct Frame {
        let image: CIImage
        let timestamp: CMTime?
    }

    private struct TouchContact {
        let start: CGPoint
        let startPosition: CGPoint
        var lastPosition: CGPoint
        var hasDragged = false
    }

    private enum Mount: Equatable {
        case standalone
        case mounted(UUID)
        case dismantled
    }

    @MainActor
    private final class Presentation {
        var didRender = false
        var presentedUptimeNanoseconds: UInt64?
        var didConfirm = false
    }

    private lazy var renderer = Renderer()
    private lazy var videoContact = UILongPressGestureRecognizer(target: self, action: #selector(videoContactChanged(_:)))
    private let touchIndicator = UIView(frame: CGRect(x: 0, y: 0, width: 24, height: 24))
    private var onVideoTap: ((CGPoint) -> Void)?
    private var onVideoTouch: ((RemoteVideoTouchPhase, CGPoint) -> Void)?
    private var contact: TouchContact?
    var presentationAnchor: VideoPresentationAnchor? { session?.anchor }
    private var session: Session?
    private var mount: Mount = .standalone
    private var target: RenderTarget?
    private var latestFrame: Frame?
    private var pendingFrame: Frame?
    private var inFlightPresentation: Presentation?
    private var latestSubmission: Presentation?
    private var presentationRetry: Task<Void, Never>?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    /// Starts a session on a black surface. Use a fresh identifier for each connection.
    public func beginSession(_ id: UUID, diagnostics: VideoSessionDiagnostics? = nil) {
        guard session?.id != id else { return }
        clearImage()
        session = Session(id: id, diagnostics: diagnostics)
    }

    /// Offers a decoded 420v image. Keep the buffer read-only after submitting it.
    public func submit(_ image: CVPixelBuffer, sessionID: UUID, timestamp: CMTime? = nil) {
        guard session?.id == sessionID,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return }
        let ciImage = CIImage(cvPixelBuffer: image)
        guard !ciImage.extent.isEmpty else { return }
        let frame = Frame(image: ciImage, timestamp: timestamp)
        latestFrame = frame
        pendingFrame = frame
        renderNextImage()
    }

    /// Clears the active session's image and discards any pending frame for that session.
    public func endSession(_ id: UUID) {
        guard session?.id == id else { return }
        session = nil
        clearImage()
    }

    func mountRepresentable(_ id: UUID) {
        if case .mounted(let previousID) = mount, previousID != id {
            resetRenderTarget()
        }
        mount = .mounted(id)
        setNeedsLayout()
    }

    func setInputHandlers(
        tap: ((CGPoint) -> Void)?, touch: ((RemoteVideoTouchPhase, CGPoint) -> Void)?, for id: UUID
    ) {
        guard case .mounted(id) = mount else { return }
        if (tap == nil && onVideoTap != nil) || (touch == nil && onVideoTouch != nil) {
            cancelTouch()
        }
        onVideoTap = tap
        onVideoTouch = touch
        let enabled = tap != nil || touch != nil
        if videoContact.isEnabled != enabled { videoContact.isEnabled = enabled }
    }

    func dismantleRepresentable(_ id: UUID) {
        // The session can reuse this surface when SwiftUI replaces its coordinator.
        guard case .mounted(id) = mount else { return }
        setInputHandlers(tap: nil, touch: nil, for: id)
        mount = .dismantled
        resetRenderTarget()
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        if let window, window !== newWindow, mount != .dismantled {
            resetRenderTarget()
        }
        super.willMove(toWindow: newWindow)
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        renderNextImage()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if let target, layout(target) { pendingFrame = latestFrame }
        renderNextImage()
    }

    public override var isHidden: Bool {
        didSet {
            if isHidden {
                cancelTouch()
            } else {
                renderNextImage()
            }
        }
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === videoContact, let rect = touchableVideoRect else { return false }
        return rect.contains(touch.location(in: self))
    }

    @objc private func videoContactChanged(_ recognizer: UILongPressGestureRecognizer) {
        let point = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            guard let rect = touchableVideoRect,
                  let position = VideoPresentationGeometry.normalizedLocation(point, in: rect) else { return }
            contact = TouchContact(start: point, startPosition: position, lastPosition: position)
            showTouchIndicator(at: point)
            onVideoTouch?(.began, position)
        case .changed:
            guard var contact else { return }
            showTouchIndicator(at: point)
            guard let rect = touchableVideoRect,
                  contact.hasDragged || hypot(point.x - contact.start.x, point.y - contact.start.y) >= 4 else { return }
            contact.hasDragged = true
            contact.lastPosition = clampedPosition(point, in: rect)
            self.contact = contact
            onVideoTouch?(.moved, contact.lastPosition)
        case .ended:
            defer { cancelTouch() }
            guard let contact, let rect = touchableVideoRect else { return }
            self.contact = nil
            let dragged = contact.hasDragged || hypot(point.x - contact.start.x, point.y - contact.start.y) >= 4
            if let onVideoTouch {
                onVideoTouch(.ended, dragged ? clampedPosition(point, in: rect) : contact.startPosition)
            } else if !dragged {
                onVideoTap?(contact.startPosition)
            }
        case .cancelled, .failed:
            cancelTouch()
        default:
            break
        }
    }

    private func configure() {
        isOpaque = false
        videoContact.delegate = self
        videoContact.minimumPressDuration = 0
        videoContact.allowableMovement = .greatestFiniteMagnitude
        videoContact.isEnabled = false
        addGestureRecognizer(videoContact)
        touchIndicator.alpha = 0
        touchIndicator.isUserInteractionEnabled = false
        touchIndicator.accessibilityElementsHidden = true
        touchIndicator.backgroundColor = UIColor.white.withAlphaComponent(0.44)
        touchIndicator.layer.cornerRadius = touchIndicator.bounds.width / 2
        touchIndicator.layer.borderWidth = 1
        touchIndicator.layer.borderColor = UIColor.white.withAlphaComponent(0.82).cgColor
        touchIndicator.layer.shadowColor = UIColor.black.cgColor
        touchIndicator.layer.shadowOpacity = 0.35
        touchIndicator.layer.shadowRadius = 3
        touchIndicator.layer.shadowOffset = CGSize(width: 0, height: 1)
        touchIndicator.layer.zPosition = 1
        addSubview(touchIndicator)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(visibilityChanged(_:)),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(visibilityChanged(_:)),
                           name: UIWindow.didBecomeVisibleNotification, object: nil)
    }

    private var canPresent: Bool {
        guard mount != .dismantled, let window, !bounds.isEmpty,
              convert(bounds, to: window).intersects(window.bounds) else { return false }
        let isActive = window.windowScene.map { $0.activationState == .foregroundActive }
            ?? (UIApplication.shared.applicationState == .active)
        guard isActive else { return false }
        var ancestor: UIView? = self
        while let view = ancestor {
            if view.isHidden || view.alpha <= 0 { return false }
            ancestor = view.superview
        }
        return true
    }

    private func clearImage() {
        latestFrame = nil
        resetRenderTarget()
    }

    private func resetRenderTarget() {
        // The cover can remount on rotation while the Mac's screen stays static.
        cancelTouch()
        pendingFrame = latestFrame
        presentationRetry?.cancel()
        presentationRetry = nil
        latestSubmission = nil
        inFlightPresentation = nil
        target?.detach()
        target = nil
    }

    @discardableResult
    private func layout(_ target: RenderTarget) -> Bool {
        let frame = VideoPresentationGeometry.fit(target.size, in: bounds)
        guard target.layer.frame != frame else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        target.layer.frame = frame
        CATransaction.commit()
        return true
    }

    private var touchableVideoRect: CGRect? {
        guard onVideoTap != nil || onVideoTouch != nil, session?.hasPresented == true, canPresent,
              let target, target.hasPresented else { return nil }
        return target.layer.frame
    }

    private func clampedPosition(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        let clamped = CGPoint(x: min(max(point.x, rect.minX), rect.maxX),
                              y: min(max(point.y, rect.minY), rect.maxY))
        return CGPoint(x: (clamped.x - rect.minX) / rect.width, y: (clamped.y - rect.minY) / rect.height)
    }

    private func cancelTouch() {
        if let contact {
            self.contact = nil
            onVideoTouch?(.cancelled, contact.lastPosition)
        }
        hideTouchIndicator()
    }

    private func showTouchIndicator(at point: CGPoint) {
        touchIndicator.center = point
        touchIndicator.alpha = 1
    }

    private func hideTouchIndicator() {
        touchIndicator.alpha = 0
    }

    @objc private func visibilityChanged(_ notification: Notification) {
        renderNextImage()
    }

    private func renderNextImage() {
        guard inFlightPresentation == nil, let session, let frame = pendingFrame, canPresent, let renderer else { return }
        pendingFrame = nil
        let image = frame.image
        let timestamp = frame.timestamp

        let renderTarget: RenderTarget
        if let target, target.size == image.extent.size {
            renderTarget = target
        } else {
            target?.detach()
            renderTarget = RenderTarget(size: image.extent.size, renderer: renderer)
            layout(renderTarget)
            layer.addSublayer(renderTarget.layer)
            target = renderTarget
        }

        let targetID = renderTarget.id
        let presentation = Presentation()
        latestSubmission = presentation
        inFlightPresentation = presentation
        renderer.render(image, to: renderTarget) { [weak self] didRender in
            Task { @MainActor in
                guard let self, self.inFlightPresentation === presentation else { return }
                self.inFlightPresentation = nil
                presentation.didRender = didRender
                self.acknowledge(presentation, targetID: targetID, sessionID: session.id, timestamp: timestamp)
                if self.pendingFrame == nil, !presentation.didConfirm {
                    // A desktop can stay still after a click. Retry even when it has no next frame.
                    #if targetEnvironment(simulator)
                    if !didRender { self.schedulePresentationRetry() }
                    #else
                    self.schedulePresentationRetry()
                    #endif
                }
                self.renderNextImage()
            }
        } presented: { [weak self] uptimeNanoseconds in
            Task { @MainActor in
                guard let self, self.target?.id == targetID else { return }
                presentation.presentedUptimeNanoseconds = uptimeNanoseconds
                self.acknowledge(presentation, targetID: targetID, sessionID: session.id, timestamp: timestamp)
            }
        }
    }

    private func schedulePresentationRetry() {
        guard presentationRetry == nil else { return }
        presentationRetry = Task { [weak self] in
            // nextDrawable can time out, and the compositor can skip a successful GPU render.
            // Allow time for its independent presentation callback before retrying the newest image.
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self else { return }
            self.presentationRetry = nil
            guard self.inFlightPresentation == nil, self.latestSubmission?.didConfirm != true else { return }
            self.pendingFrame = self.latestFrame
            self.renderNextImage()
        }
    }

    private func acknowledge(_ presentation: Presentation, targetID: UUID, sessionID: UUID, timestamp: CMTime?) {
        guard presentation.didRender, !presentation.didConfirm,
              let uptime = presentation.presentedUptimeNanoseconds,
              let target, target.id == targetID, let session, session.id == sessionID, canPresent else { return }
        presentation.didConfirm = true
        if latestSubmission === presentation {
            presentationRetry?.cancel()
            presentationRetry = nil
        }
        target.hasPresented = true
        if let timestamp, timestamp.isNumeric, session.anchor.map({ timestamp > $0.pts }) ?? true {
            self.session?.anchor = VideoPresentationAnchor(pts: timestamp, uptime: Double(uptime) / 1_000_000_000)
        }
        session.diagnostics?.record(.presented, timestamp: timestamp, atUptimeNanoseconds: uptime)
        guard !session.hasPresented else { return }
        self.session?.hasPresented = true
        onFirstPresentation?(sessionID)
    }

    // The renderer only calls nextDrawable on the layer. Geometry and hierarchy stay on the main actor.
    private final class RenderTarget: @unchecked Sendable {
        let id = UUID()
        let size: CGSize
        private let metalLayer: CAMetalLayer
        private let active = OSAllocatedUnfairLock(initialState: true)

        @MainActor var layer: CAMetalLayer { metalLayer }
        @MainActor var hasPresented = false

        @MainActor init(size: CGSize, renderer: Renderer) {
            let layer = CAMetalLayer()
            layer.device = renderer.commandQueue.device
            layer.pixelFormat = .bgra8Unorm
            layer.colorspace = renderer.colorSpace
            layer.framebufferOnly = false
            layer.drawableSize = size
            // The compositor can still hold earlier drawables after rendering completes.
            layer.maximumDrawableCount = 3
            layer.backgroundColor = UIColor.black.cgColor
            self.size = size
            metalLayer = layer
        }

        func nextDrawable() -> (any CAMetalDrawable)? {
            guard active.withLock({ $0 }) else { return nil }
            return metalLayer.nextDrawable()
        }

        func commit(_ command: any MTLCommandBuffer) -> Bool {
            // The lock serializes a synchronous commit with detaching the render target.
            active.withLockUnchecked { isActive in
                guard isActive else { return false }
                command.commit()
                return true
            }
        }

        @MainActor func detach() {
            active.withLock { $0 = false }
            layer.removeFromSuperlayer()
        }
    }

    private final class Renderer: Sendable {
        private static let signposter = OSSignposter(subsystem: "com.macd.video", category: "Presentation")
        let commandQueue: any MTLCommandQueue
        let colorSpace: CGColorSpace
        private let context: CIContext
        private let renderQueue = DispatchQueue(label: "MacDVideo.Presentation", qos: .userInteractive)

        init?() {
            guard let commandQueue = MTLCreateSystemDefaultDevice()?.makeCommandQueue(),
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            self.commandQueue = commandQueue
            self.colorSpace = colorSpace
            context = CIContext(mtlCommandQueue: commandQueue, options: [.cacheIntermediates: false])
        }

        func render(_ image: CIImage, to target: RenderTarget,
                    completed: @escaping @Sendable (Bool) -> Void,
                    presented: @escaping @Sendable (UInt64) -> Void) {
            renderQueue.async {
                autoreleasepool {
                    let interval = Self.signposter.beginInterval("Acquire Drawable")
                    let drawable = target.nextDrawable()
                    Self.signposter.endInterval("Acquire Drawable", interval)
                    guard let drawable, let command = self.commandQueue.makeCommandBuffer() else {
                        completed(false)
                        return
                    }
                    let destination = CIRenderDestination(mtlTexture: drawable.texture, commandBuffer: command)
                    destination.isFlipped = true
                    destination.colorSpace = self.colorSpace
                    guard (try? self.context.startTask(toRender: image, to: destination)) != nil else {
                        completed(false)
                        return
                    }
                    #if !targetEnvironment(simulator)
                    drawable.addPresentedHandler { drawable in
                        let time = drawable.presentedTime
                        if time > 0, let nanoseconds = UInt64(exactly: (time * 1_000_000_000).rounded()) {
                            presented(nanoseconds)
                        }
                    }
                    #endif
                    command.addCompletedHandler { command in
                        // Keep the decoder's source buffer leased until the GPU has read it.
                        withExtendedLifetime(image) { completed(command.status == .completed) }
                    }
                    command.present(drawable)
                    if !target.commit(command) { completed(false) }
                }
            }
        }
    }
}
#endif
