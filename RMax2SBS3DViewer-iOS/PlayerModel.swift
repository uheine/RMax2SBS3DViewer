import AVFoundation
import QuartzCore
import SwiftUI
import UIKit

/// Spielt ein Video ab, reicht jedes Bild an Tiefenschätzung und Renderer weiter
/// und hält die Einstellungen aus dem Bedienfeld.
@MainActor
final class PlayerModel: ObservableObject {
    static let shared = PlayerModel()

    // UI-Zustand
    @Published var videoTitle: String?
    @Published var isPlaying = false
    @Published var duration: Double = 0
    @Published var position: Double = 0
    @Published var isScrubbing = false
    @Published var status = "Video wählen"
    @Published var modelStatus = ""
    @Published var stats = ""
    @Published var glasses: String?             // Beschreibung des externen Bildschirms

    @Published var strength: Double = 0.025 { didSet { push() } }
    @Published var convergence: Double = 0.4 { didSet { push() } }
    @Published var smoothing: Double = 0.6 { didSet { push() } }
    @Published var swapEyes = false { didSet { push() } }
    @Published var showDepth = false { didSet { push() } }
    @Published var stretchedEyes = true { didSet { push() } }
    @Published var zoom: Double = UserDefaults.standard.object(forKey: "zoom") as? Double ?? 1 { didSet { push() } }
    @Published var offsetX: Double = UserDefaults.standard.double(forKey: "offsetX") { didSet { push() } }
    @Published var offsetY: Double = UserDefaults.standard.double(forKey: "offsetY") { didSet { push() } }

    // Pipeline
    let settings = Locked(StereoSettings())
    let counters = Locked(Counters())
    let frames = FrameStore()
    let depth: DepthEstimator

    private let player = AVPlayer()
    private var videoOutput: AVPlayerItemVideoOutput?
    private var displayLink: CADisplayLink?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var scopedURL: URL?
    private var statsTimer: Timer?
    private var lastCounters = Counters()

    private init() {
        depth = DepthEstimator(settings: settings, counters: counters)
        push()
        let depth = self.depth
        Task.detached(priority: .userInitiated) {
            let msg = depth.loadModel()
            await MainActor.run { PlayerModel.shared.modelStatus = msg }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 4), queue: .main
        ) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, !self.isScrubbing else { return }
                self.position = t.seconds.isFinite ? t.seconds : 0
            }
        }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStats() }
        }
    }

    func resetLayout() {
        zoom = 1
        offsetX = 0
        offsetY = 0
    }

    private func push() {
        settings.set(StereoSettings(
            strength: Float(strength), convergence: Float(convergence), smoothing: Float(smoothing),
            swapEyes: swapEyes, showDepth: showDepth, stretchedEyes: stretchedEyes,
            zoom: Float(zoom), offsetX: Float(offsetX), offsetY: Float(offsetY)))
        let d = UserDefaults.standard
        d.set(zoom, forKey: "zoom")
        d.set(offsetX, forKey: "offsetX")
        d.set(offsetY, forKey: "offsetY")
    }

    // MARK: Video laden

    /// `securityScoped`: URL aus dem Dateien-Dialog, Zugriff muss bis zum nächsten Video offen bleiben.
    func open(url: URL, title: String, securityScoped: Bool) async {
        stop()
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        if securityScoped, url.startAccessingSecurityScopedResource() { scopedURL = url }

        let asset = AVURLAsset(url: url)
        do {
            guard try await !asset.loadTracks(withMediaType: .video).isEmpty else {
                status = "Die Datei enthält kein Video"
                return
            }
            let seconds = try await asset.load(.duration).seconds
            duration = seconds.isFinite ? seconds : 0
        } catch {
            status = "Video nicht lesbar: \(error.localizedDescription)"
            return
        }

        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        let item = AVPlayerItem(asset: asset)
        item.add(output)
        videoOutput = output
        frames.clear()
        player.replaceCurrentItem(with: item)

        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
        }

        videoTitle = title
        position = 0
        startDisplayLink()
        play()
    }

    // MARK: Wiedergabe

    func play() {
        guard player.currentItem != nil else { return }
        if duration > 0, position >= duration - 0.1 { seek(to: 0) }
        player.play()
        isPlaying = true
        UIApplication.shared.isIdleTimerDisabled = true
        status = glasses == nil ? "Läuft – Brille anschließen" : "Läuft – an der Brille den 3D-Modus einschalten"
    }

    func pause() {
        player.pause()
        isPlaying = false
        UIApplication.shared.isIdleTimerDisabled = false
        status = "Pause"
    }

    func togglePlay() { isPlaying ? pause() : play() }

    func seek(to seconds: Double) {
        let t = CMTime(seconds: max(0, min(seconds, duration)), preferredTimescale: 600)
        player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
        position = t.seconds
    }

    func skip(_ delta: Double) { seek(to: position + delta) }

    private func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        displayLink?.invalidate()
        displayLink = nil
        videoOutput = nil
        isPlaying = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: Bilder abholen

    private func startDisplayLink() {
        displayLink?.invalidate()
        let link = CADisplayLink(target: DisplayLinkTarget { [weak self] in self?.pullFrame() },
                                 selector: #selector(DisplayLinkTarget.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    /// Holt das zur aktuellen Zeit passende Videobild und gibt es an Tiefe und Renderer.
    private func pullFrame() {
        guard let output = videoOutput else { return }
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: time),
              let pb = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        frames.put(pb)
        depth.submit(pb)
    }

    // MARK: Brille

    func externalDisplayConnected(_ screen: UIScreen) {
        let size = screen.currentMode?.size ?? screen.nativeBounds.size
        let modes = Set(screen.availableModes.map { "\(Int($0.size.width))×\(Int($0.size.height))" })
            .sorted().joined(separator: ", ")
        glasses = "\(Int(size.width))×\(Int(size.height)) @ \(screen.maximumFramesPerSecond) Hz (Modi: \(modes))"
        if isPlaying { status = "Läuft – an der Brille den 3D-Modus einschalten" }
    }

    func externalDisplayDisconnected() {
        glasses = nil
        if isPlaying { status = "Läuft – Brille anschließen" }
    }

    private func updateStats() {
        var c = counters.get()
        c.captured = frames.frameCount
        let vid = c.captured - lastCounters.captured
        let dep = c.depthRuns - lastCounters.depthRuns
        let ren = c.rendered - lastCounters.rendered
        lastCounters = c
        guard isPlaying else { stats = ""; return }
        let depthPart = depth.isReady ? "Tiefe \(dep) fps (\(String(format: "%.0f", c.depthMs)) ms)" : "Tiefe: Ersatz"
        let heat: String
        switch ProcessInfo.processInfo.thermalState {
        case .serious: heat = " · heiß"
        case .critical: heat = " · kritisch heiß"
        default: heat = ""
        }
        stats = "Video \(vid) fps · \(depthPart) · Ausgabe \(ren) fps\(heat)"
    }
}

/// CADisplayLink hält sein Ziel stark; dieses kleine Objekt verhindert den Zyklus mit dem Modell.
private final class DisplayLinkTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func tick() { action() }
}
