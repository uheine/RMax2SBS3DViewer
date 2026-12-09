import AVFoundation
import CoreVideo
import QuartzCore

/// Eine abspielbare Videoquelle. PlayerModel fragt bei jedem Bildschirm-Refresh nach einem neuen Bild.
@MainActor
protocol VideoSource: AnyObject {
    var duration: Double { get }
    /// Aktuelle Abspielposition in Sekunden.
    var position: Double { get }
    /// Bildgröße nach Drehung und Pixel-Seitenverhältnis.
    var displaySize: CGSize { get }
    /// Wird aufgerufen, wenn das Video zu Ende ist.
    var onEnd: (() -> Void)? { get set }

    func play()
    func pause()
    func seek(to seconds: Double)
    /// Liefert ein neues Bild, wenn eines fällig ist, sonst nil.
    func nextFrame() -> CVPixelBuffer?
    func close()
}

/// Was AVFoundation selbst kann (MP4, MOV, M4V mit H.264/HEVC): Wiedergabe über AVPlayer.
@MainActor
final class AVFoundationSource: VideoSource {
    let duration: Double
    let displaySize: CGSize
    var onEnd: (() -> Void)?
    var position: Double {
        let t = player.currentTime().seconds
        return t.isFinite ? t : 0
    }

    private let player = AVPlayer()
    private let output: AVPlayerItemVideoOutput
    private var endObserver: NSObjectProtocol?

    /// Gibt nil zurück, wenn AVFoundation die Datei nicht abspielen kann.
    static func open(url: URL) async -> AVFoundationSource? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              (try? await asset.load(.isPlayable)) == true,
              let seconds = try? await asset.load(.duration).seconds,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform)
        else { return nil }
        let shown = size.applying(transform)
        return AVFoundationSource(asset: asset, duration: seconds.isFinite ? seconds : 0,
                                  displaySize: CGSize(width: abs(shown.width), height: abs(shown.height)))
    }

    private init(asset: AVURLAsset, duration: Double, displaySize: CGSize) {
        self.duration = duration
        self.displaySize = displaySize
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        let item = AVPlayerItem(asset: asset)
        item.add(output)
        player.replaceCurrentItem(with: item)
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onEnd?() }
        }
    }

    func play() { player.play() }
    func pause() { player.pause() }

    func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func nextFrame() -> CVPixelBuffer? {
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: time) else { return nil }
        return output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
    }

    func close() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }
}
