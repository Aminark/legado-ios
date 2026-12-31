import CoreImage.CIFilterBuiltins
import MetalKit
import UIKit

enum ReaderPageTurnStyle: Int {
    case cover, slide, curl
}

extension CADisplayLink {
    func preferHighFrameRate() {
        preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    }
}

/// Tracks consecutive tap-initiated page turns so casual reading keeps the full
/// relaxed animation while rapid tapping smoothly accelerates to match cadence.
struct ReaderRapidTurnPacer {
    static let burstWindow: TimeInterval = 0.30
    static let maximumMultiplier = 2.0
    private static let multipliers: [Double] = [1.0, 1.25, 1.5, 1.7, 1.85, maximumMultiplier]

    private var lastRequestTime: CFTimeInterval?
    private var lastDirection: Int?
    private(set) var streak = 0

    mutating func recordTurn(_ direction: Int, at now: CFTimeInterval) -> Double {
        if direction == lastDirection, let last = lastRequestTime, now >= last, now - last <= Self.burstWindow {
            streak = min(streak + 1, Self.multipliers.count - 1)
        } else {
            streak = 0
        }
        lastRequestTime = now
        lastDirection = direction
        return Self.multipliers[streak]
    }

    func currentMultiplier(at now: CFTimeInterval) -> Double {
        guard let last = lastRequestTime, now >= last, now - last <= Self.burstWindow else {
            return 1.0
        }
        return Self.multipliers[min(streak, Self.multipliers.count - 1)]
    }

    mutating func reset() {
        lastRequestTime = nil
        lastDirection = nil
        streak = 0
    }
}

/// The moving leaf is always the earlier page. Turning back plays the same
/// geometry in reverse, so the shadow and the print stay on the same sheet.
final class ReaderPageTurnView: UIView {
    let direction: Int
    let targetImage: UIImage
    private let style: ReaderPageTurnStyle
    private let leaf: UIImageView
    private let underneath: UIImageView
    private let edge = CAGradientLayer()
    private let curl: ReaderPaperCurl?
    private let grabHeight: CGFloat
    private var touchHeight: CGFloat
    private(set) var progress: CGFloat = 0
    private var link: CADisplayLink?
    private var animator: UIViewPropertyAnimator?
    private var startTime: CFTimeInterval = 0
    private var startProgress: CGFloat = 0
    private var endProgress: CGFloat = 0
    private(set) var duration: TimeInterval = 0
    private var completion: (() -> Void)?

    var isAnimatingCommit: Bool { (link != nil || animator != nil) && endProgress == 1 }

    init(frame: CGRect, style: ReaderPageTurnStyle, direction: Int, current: UIImage, target: UIImage,
         paper: UIColor, touchHeight: CGFloat) {
        self.style = style
        self.direction = direction
        targetImage = target
        grabHeight = touchHeight
        self.touchHeight = touchHeight
        let front = direction > 0 ? current : target
        let base = direction > 0 ? target : current
        leaf = UIImageView(image: front)
        underneath = UIImageView(image: base)
        curl = style == .curl ? ReaderPaperCurl(front: front, base: base, paper: paper) : nil
        super.init(frame: frame)
        isOpaque = true
        clipsToBounds = true
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        underneath.isOpaque = true
        underneath.frame = bounds
        leaf.isOpaque = true
        leaf.frame = bounds
        leaf.clipsToBounds = false
        addSubview(underneath)
        addSubview(leaf)
        if style == .cover {
            edge.colors = [UIColor.black.withAlphaComponent(0.24).cgColor, UIColor.clear.cgColor]
            edge.startPoint = CGPoint(x: 0, y: 0.5)
            edge.endPoint = CGPoint(x: 1, y: 0.5)
            edge.frame = CGRect(x: bounds.width, y: 0, width: min(24, bounds.width * 0.045), height: bounds.height)
            leaf.layer.addSublayer(edge)
        }
        if let curl {
            curl.frame = bounds
            curl.isHidden = true
            addSubview(curl)
        }
        update(progress: 0)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(progress: CGFloat, touchHeight: CGFloat? = nil) {
        if let animator {
            self.animator = nil
            animator.stopAnimation(true)
        }
        self.progress = min(1, max(0, progress))
        if let touchHeight { self.touchHeight = touchHeight }
        applyVisualState(progress: self.progress)
    }

    private func applyVisualState(progress: CGFloat) {
        let clamped = min(1, max(0, progress))
        let fraction = direction > 0 ? clamped : 1 - clamped
        if let curl, fraction > 0, fraction < 1 {
            // Pulling a lower corner upward (or an upper corner downward)
            // increases the inclination. A horizontal drag near the middle stays straight.
            let inclination = (2 * grabHeight - 1) + (grabHeight - touchHeight) * 2.5
            curl.display(fraction: fraction, inclination: inclination)
            curl.isHidden = false
            return
        }
        curl?.isHidden = true
        leaf.transform = CGAffineTransform(translationX: -bounds.width * fraction, y: 0)
        if style == .slide {
            underneath.transform = CGAffineTransform(translationX: bounds.width * (1 - fraction), y: 0)
        }
    }

    static func settleDuration(
        style: ReaderPageTurnStyle,
        remaining: CGFloat,
        boundsWidth: CGFloat,
        velocity: CGFloat,
        speedMultiplier: Double = 1
    ) -> TimeInterval {
        let baseDuration = style == .curl ? 0.45 : 0.30
        let speed = min(ReaderRapidTurnPacer.maximumMultiplier, max(1, speedMultiplier))
        let relativeVelocity = abs(velocity) / max(boundsWidth, 1)
        let minimumDuration = speed > 1 ? 0.12 : 0.14
        let scaledBase = baseDuration / speed
        let excessVelocity = max(0, Double(relativeVelocity) - 1.2)
        let velocityFactor = 1 + excessVelocity * 0.30
        return max(minimumDuration, scaledBase * Double(remaining) / velocityFactor)
    }

    func settle(to end: CGFloat, velocity: CGFloat, speedMultiplier: Double = 1, completion: @escaping () -> Void) {
        cancelAnimation()
        let remaining = abs(end - progress)
        guard remaining > 0.001 else {
            update(progress: end)
            completion()
            return
        }
        self.completion = completion
        startProgress = progress
        endProgress = end
        startTime = CACurrentMediaTime()
        duration = Self.settleDuration(
            style: style,
            remaining: remaining,
            boundsWidth: bounds.width,
            velocity: velocity,
            speedMultiplier: speedMultiplier
        )
        // Hand simple translation styles to Render Server so TextKit tile draws on the main thread cannot drop frames.
        if style != .curl, window != nil, bounds.width > 0 {
            startPropertyAnimator(to: end, duration: duration)
            return
        }
        let link = CADisplayLink(target: self, selector: #selector(advance(_:)))
        link.preferHighFrameRate()
        self.link = link
        link.add(to: .main, forMode: .common)
    }

    private func startPropertyAnimator(to end: CGFloat, duration: TimeInterval) {
        let timing = UICubicTimingParameters(
            controlPoint1: CGPoint(x: 0.25, y: 0.40),
            controlPoint2: CGPoint(x: 0.45, y: 0.94)
        )
        let anim = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
        anim.isUserInteractionEnabled = false
        anim.addAnimations { [weak self] in
            self?.applyVisualState(progress: end)
        }
        anim.addCompletion { [weak self] position in
            guard let self, position == .end else { return }
            self.progress = end
            let finished = self.completion
            self.cancelAnimation()
            finished?()
        }
        animator = anim
        anim.startAnimation()
    }

    /// Shortens the remaining time of an in-flight forward/backward commit
    /// animation from its exact current progress without a visual jump.
    func accelerate(speedMultiplier: Double) {
        guard speedMultiplier > 1, link != nil, endProgress == 1 else { return }
        let current = progress
        let remaining = max(0, endProgress - current)
        guard remaining > 0.001 else { return }
        let now = CACurrentMediaTime()
        let remainingCurrentTime = max(0, duration - max(0, now - startTime))
        let accelerated = Self.settleDuration(
            style: style,
            remaining: remaining,
            boundsWidth: bounds.width,
            velocity: 0,
            speedMultiplier: speedMultiplier
        )
        guard accelerated < remainingCurrentTime else { return }
        startProgress = current
        startTime = now
        duration = accelerated
    }

    @objc private func advance(_ link: CADisplayLink) {
        let t = min(1, max(0, (link.targetTimestamp - startTime) / duration))
        let eased = 1 - pow(1 - t, 1.65)
        update(progress: startProgress + (endProgress - startProgress) * CGFloat(eased))
        if t >= 1 {
            let finished = completion
            cancelAnimation()
            finished?()
        }
    }

    func cancelAnimation() {
        link?.invalidate()
        link = nil
        animator?.stopAnimation(true)
        animator = nil
        curl?.releaseSurface()
        completion = nil
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        if newSuperview == nil { cancelAnimation() }
    }
}

/// Core Image bends the front and reverse textures around a cylinder and
/// projects its shadow onto the underlying page. Render straight into the
/// display texture so dragging does not read pixels back from the GPU.
private final class ReaderPaperCurl: UIView, MTKViewDelegate {
    private static let device = MTLCreateSystemDefaultDevice()
    private static let queue = device?.makeCommandQueue()
    private static let context = device.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: true]) } ?? CIContext()
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static var sharedSurface: MTKView?
    private static weak var surfaceOwner: ReaderPaperCurl?
    private static var surfaceInFlightFrames = 0
    private let filter = CIFilter.pageCurlWithShadowTransition()
    private let extent: CGRect
    private let surface: MTKView?
    private var hasPendingFrame = false

    private static func acquireSurface(size: CGSize, drawableSize: CGSize, paper: UIColor) -> MTKView? {
        guard let device, queue != nil else { return nil }
        let surface: MTKView
        if let existing = sharedSurface, existing.superview == nil {
            surface = existing
        } else {
            surface = MTKView(frame: CGRect(origin: .zero, size: size), device: device)
            if sharedSurface == nil { sharedSurface = surface }
        }
        surface.isOpaque = true
        surface.backgroundColor = paper
        surface.framebufferOnly = false
        surface.isPaused = true
        surface.enableSetNeedsDisplay = false
        surface.autoResizeDrawable = false
        surface.drawableSize = drawableSize
        surface.isUserInteractionEnabled = false
        // Hide reused MTKView until this turn commits its first fresh drawable to avoid stale-frame flicker.
        surface.isHidden = true
        (surface.layer as? CAMetalLayer)?.presentsWithTransaction = false
        return surface
    }

    private static func surfaceDidCompleteFrame() {
        surfaceInFlightFrames = max(0, surfaceInFlightFrames - 1)
        guard let owner = surfaceOwner,
              owner.hasPendingFrame,
              owner.window != nil,
              let surface = owner.surface,
              surface.superview === owner else { return }
        owner.hasPendingFrame = false
        surface.draw()
    }

    init?(front: UIImage, base: UIImage, paper: UIColor) {
        guard let frontCG = front.cgImage, let baseCG = base.cgImage else { return nil }
        let rawFront = CIImage(cgImage: frontCG)
        let rawBase = CIImage(cgImage: baseCG)
        let rawExtent = rawFront.extent
        let maxCurlPixels: CGFloat = 2_200_000
        let pixelCount = max(rawExtent.width * rawExtent.height, 1)
        let downscale = pixelCount > maxCurlPixels ? sqrt(maxCurlPixels / pixelCount) : 1
        let image: CIImage
        let targetImage: CIImage
        if downscale < 0.99 {
            let transform = CGAffineTransform(scaleX: downscale, y: downscale)
            let scaledExtent = CGRect(
                x: 0,
                y: 0,
                width: max(1, floor(rawExtent.width * downscale)),
                height: max(1, floor(rawExtent.height * downscale))
            )
            extent = scaledExtent
            image = rawFront.transformed(by: transform).cropped(to: scaledExtent)
            targetImage = rawBase.transformed(by: transform).cropped(to: scaledExtent)
        } else {
            extent = rawExtent
            image = rawFront
            targetImage = rawBase
        }
        surface = Self.acquireSurface(size: front.size, drawableSize: extent.size, paper: paper)
        super.init(frame: CGRect(origin: .zero, size: front.size))
        isOpaque = true
        // Cache static inputs in GPU intermediates so per-frame curl avoids repeating scaling and backside blending.
        let cachedFront = image.insertingIntermediate(cache: true)
        let cachedBase = targetImage.insertingIntermediate(cache: true)
        filter.inputImage = cachedFront
        filter.targetImage = cachedBase
        let tint = CIImage(color: CIColor(color: paper.withAlphaComponent(0.82)))
        let reverse = tint.cropped(to: extent).composited(over: cachedFront)
        let reflectedLight = CIImage(color: CIColor(red: 1, green: 0.98, blue: 0.94, alpha: 0.085))
        filter.backsideImage = reflectedLight.cropped(to: extent).composited(over: reverse).insertingIntermediate(cache: true)
        let rect = CIVector(cgRect: extent)
        filter.setValue(rect, forKey: "inputExtent")
        filter.setValue(rect, forKey: "inputShadowExtent")
        filter.shadowAmount = 0.68
        filter.shadowSize = 0.42
        if let surface {
            Self.surfaceOwner = self
            surface.frame = bounds
            surface.delegate = self
            addSubview(surface)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func display(fraction: CGFloat, inclination: CGFloat) {
        let tilt = min(0.75, atan(extent.width / extent.height))
        filter.angle = .pi - Float(tilt * min(1, max(-1, inclination)))
        filter.radius = Float(extent.width * (0.05 + 0.055 * sin(.pi * fraction)))
        filter.time = Float(fraction)
        if let surface {
            if Self.surfaceInFlightFrames < 2 {
                hasPendingFrame = false
                surface.draw()
            } else {
                hasPendingFrame = true
            }
        } else if let frame = filter.outputImage {
            layer.contents = Self.context.createCGImage(frame, from: extent)
        }
    }

    func releaseSurface() {
        hasPendingFrame = false
        guard let surface, surface.superview === self else { return }
        surface.delegate = nil
        surface.removeFromSuperview()
        if Self.surfaceOwner === self {
            Self.surfaceOwner = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        surface?.frame = bounds
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { releaseSurface() }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let frame = filter.outputImage,
              let buffer = Self.queue?.makeCommandBuffer(),
              let drawable = view.currentDrawable else { return }
        Self.surfaceInFlightFrames += 1
        // Mark @Sendable explicitly so Swift 6 does not inject a MainActor queue assertion on Metal's callback thread.
        buffer.addCompletedHandler { @Sendable _ in
            Task { @MainActor in
                Self.surfaceDidCompleteFrame()
            }
        }
        Self.context.render(frame, to: drawable.texture, commandBuffer: buffer, bounds: extent, colorSpace: Self.colorSpace)
        buffer.present(drawable)
        buffer.commit()
        if view.isHidden { view.isHidden = false }
    }
}
