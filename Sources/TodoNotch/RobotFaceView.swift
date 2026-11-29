import AppKit
import ImageIO
import QuartzCore
import SwiftUI
import TodoNotchCore

private struct RobotUseLiveGIFLayerKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var robotUseLiveGIFLayer: Bool {
        get { self[RobotUseLiveGIFLayerKey.self] }
        set { self[RobotUseLiveGIFLayerKey.self] = newValue }
    }
}

struct DecodedGIF: Sendable {
    struct Frame: Sendable {
        let image: CGImage
        let duration: TimeInterval
    }

    let frames: [Frame]
    let totalDuration: TimeInterval
    let cumulativeEndTimes: [TimeInterval]

    init?(url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        var decoded: [Frame] = []
        decoded.reserveCapacity(count)
        var ends: [TimeInterval] = []
        ends.reserveCapacity(count)
        var total: TimeInterval = 0

        for index in 0..<count {
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            let delay = Self.frameDuration(from: source, at: index)
            total += delay
            decoded.append(Frame(image: cgImage, duration: delay))
            ends.append(total)
        }

        guard !decoded.isEmpty else { return nil }
        self.frames = decoded
        self.totalDuration = max(total, 0.02)
        self.cumulativeEndTimes = ends
    }

    func frameIndex(at elapsed: TimeInterval) -> Int {
        guard frames.count > 1, totalDuration > 0 else { return 0 }
        var normalized = elapsed.truncatingRemainder(dividingBy: totalDuration)
        if normalized < 0 { normalized += totalDuration }
        for (idx, end) in cumulativeEndTimes.enumerated() where normalized < end {
            return idx
        }
        return frames.count - 1
    }

    func makeKeyframeAnimation(currentTime: CFTimeInterval = CACurrentMediaTime()) -> CAKeyframeAnimation {
        let anim = CAKeyframeAnimation(keyPath: "contents")
        var values: [CGImage] = frames.map(\.image)
        values.append(frames[0].image)

        var keyTimes: [NSNumber] = [0.0]
        keyTimes.reserveCapacity(frames.count + 1)
        for end in cumulativeEndTimes.dropLast() {
            keyTimes.append(NSNumber(value: end / totalDuration))
        }
        keyTimes.append(1.0)

        anim.values = values
        anim.keyTimes = keyTimes
        anim.calculationMode = .discrete
        anim.duration = totalDuration
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        // Sync playback phase across notch pill, external pill, and popup header.
        anim.timeOffset = currentTime.truncatingRemainder(dividingBy: totalDuration)
        return anim
    }

    private static func frameDuration(from source: CGImageSource, at index: Int) -> TimeInterval {
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gifProps = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let raw = (gifProps?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            ?? (gifProps?[kCGImagePropertyGIFDelayTime] as? Double)
            ?? 0.08
        return raw < 0.02 ? 0.08 : raw
    }
}

@MainActor
enum RobotGIFStore {
    private static var cache: [RobotMood: DecodedGIF] = [:]

    static func gif(for mood: RobotMood) -> DecodedGIF? {
        if let cached = cache[mood] { return cached }
        guard let url = resourceURL(for: mood), let decoded = DecodedGIF(url: url) else {
            return nil
        }
        cache[mood] = decoded
        return decoded
    }

    private static func resourceURL(for mood: RobotMood) -> URL? {
        let name = mood.rawValue
        if let url = Bundle.main.url(forResource: name, withExtension: "gif", subdirectory: "RobotGIFs") {
            return url
        }
        if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("TodoNotch_TodoNotch.bundle/RobotGIFs/\(name).gif"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        return Bundle.module.url(forResource: name, withExtension: "gif", subdirectory: "RobotGIFs")
    }
}

struct RobotFaceView: View {
    enum Placement {
        case header, notch, external

        var faceSize: CGSize {
            switch self {
            case .header: CGSize(width: 28, height: 19.5)
            case .notch: CGSize(width: 24, height: 16.34)
            case .external: CGSize(width: 22, height: 14.62)
            }
        }

        var height: CGFloat {
            switch self {
            case .header: 22
            case .notch: 19
            case .external: 17
            }
        }
    }

    let presentation: RobotPresentation
    let placement: Placement

    @Environment(\.robotUseLiveGIFLayer) private var useLiveGIFLayer

    private var accentColor: Color {
        let rgb = presentation.mood.accentRGB
        return Color(
            red: Double(rgb >> 16) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255
        )
    }

    var body: some View {
        let size = placement.faceSize
        let outline = RoundedRectangle(cornerRadius: size.height * 0.24, style: .continuous)

        ZStack {
            outline
                .fill(accentColor.opacity(0.11))

            if let gif = RobotGIFStore.gif(for: presentation.mood) {
                if useLiveGIFLayer {
                    LiveGIFLayerView(
                        mood: presentation.mood,
                        gif: gif,
                        animate: presentation.animateIdle
                    )
                    .frame(width: size.width, height: size.height)
                    .clipShape(outline)
                } else {
                    Image(decorative: gif.frames[0].image, scale: 1.0)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .clipShape(outline)
                }
            } else {
                HStack(spacing: 4) {
                    Circle().fill(accentColor).frame(width: 4, height: 4)
                    Circle().fill(accentColor).frame(width: 4, height: 4)
                }
            }

            outline
                .strokeBorder(accentColor, lineWidth: max(1.1, size.height * 0.073))
        }
        .animation(presentation.animateIdle ? .easeInOut(duration: 0.24) : nil, value: presentation.mood)
        .frame(width: size.width, height: size.height)
        .frame(width: size.width + 2, height: placement.height)
        .overlay(alignment: .topTrailing) {
            if presentation.showMutedBadge {
                Image(systemName: "moon.fill")
                    .font(.system(size: size.height * 0.31, weight: .bold))
                    .foregroundStyle(Color(white: 0.92))
                    .frame(width: 9, height: 9)
                    .background(Color(white: 0.09), in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.20), lineWidth: 0.75))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct LiveGIFLayerView: NSViewRepresentable {
    let mood: RobotMood
    let gif: DecodedGIF
    let animate: Bool

    func makeNSView(context: Context) -> AnimatedGIFNSView {
        let view = AnimatedGIFNSView()
        view.update(mood: mood, gif: gif, animate: animate)
        return view
    }

    func updateNSView(_ nsView: AnimatedGIFNSView, context: Context) {
        nsView.update(mood: mood, gif: gif, animate: animate)
    }
}

@MainActor
private final class AnimatedGIFNSView: NSView {
    private static let animationKey = "robotGIF"
    private var currentMood: RobotMood?
    private var currentGIF: DecodedGIF?
    private var shouldAnimate = false
    nonisolated(unsafe) private var occlusionObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observer = occlusionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func makeBackingLayer() -> CALayer {
        let layer = CALayer()
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.magnificationFilter = .linear
        layer.minificationFilter = .trilinear
        return layer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = occlusionObserver {
            NotificationCenter.default.removeObserver(observer)
            occlusionObserver = nil
        }
        if let window {
            layer?.contentsScale = window.backingScaleFactor
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncPlayback(transition: false)
                }
            }
        }
        syncPlayback(transition: false)
    }

    func update(mood: RobotMood, gif: DecodedGIF, animate: Bool) {
        let moodChanged = currentMood != nil && currentMood != mood
        let animateChanged = shouldAnimate != animate
        guard moodChanged || animateChanged || currentGIF == nil else { return }
        currentMood = mood
        currentGIF = gif
        shouldAnimate = animate
        syncPlayback(transition: moodChanged && animate)
    }

    private func syncPlayback(transition: Bool) {
        guard let layer, let gif = currentGIF else { return }
        layer.contents = gif.frames[0].image

        if transition {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.22
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(fade, forKey: "robotMoodFade")
        }

        let isVisible = window?.occlusionState.contains(.visible) ?? false
        if shouldAnimate && isVisible && gif.frames.count > 1 {
            if transition || layer.animation(forKey: Self.animationKey) == nil {
                layer.removeAnimation(forKey: Self.animationKey)
                layer.add(gif.makeKeyframeAnimation(), forKey: Self.animationKey)
            }
        } else {
            layer.removeAnimation(forKey: Self.animationKey)
        }
    }
}
