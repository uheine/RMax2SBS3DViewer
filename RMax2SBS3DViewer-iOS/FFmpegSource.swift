import AVFoundation
import CoreVideo
import QuartzCore

/// Wiedergabe über FFmpeg für alles, was AVFoundation nicht kann (MKV, AVI, DivX, AC3, DTS …).
/// Ein Thread liest und dekodiert, der Ton läuft über AVAudioEngine und gibt den Takt vor.
@MainActor
final class FFmpegSource: VideoSource {
    let duration: Double
    let displaySize: CGSize
    var onEnd: (() -> Void)?

    private let decoder: FFmpegDecoder
    private let shared: FFmpegShared
    private let engine = AVAudioEngine()
    private let audioNode = AVAudioPlayerNode()
    private var playing = false
    private var ended = false

    // Takt ohne Ton: Startwert + vergangene Zeit seit hostStart.
    private var clockBase: Double = 0
    private var hostStart: CFTimeInterval?

    /// Öffnet die Datei (blockiert kurz, daher im Hintergrund aufrufen lassen).
    static func open(url: URL) async throws -> FFmpegSource {
        let decoder = try await Task.detached(priority: .userInitiated) {
            try FFmpegDecoder(path: url.path)
        }.value
        return FFmpegSource(decoder: decoder)
    }

    private init(decoder: FFmpegDecoder) {
        self.decoder = decoder
        shared = decoder.shared
        duration = decoder.duration
        displaySize = decoder.displaySize
        if let format = decoder.audioFormat {
            engine.attach(audioNode)
            engine.connect(audioNode, to: engine.mainMixerNode, format: format)
            engine.prepare()
            try? engine.start()
            decoder.audioNode = audioNode
        }
        decoder.start()
    }

    var position: Double { min(max(clock(), 0), duration > 0 ? duration : .greatestFiniteMagnitude) }

    private func clock() -> Double {
        if decoder.audioFormat != nil {
            shared.cond.lock()
            let start = shared.audioStartPTS
            let target = shared.pendingSeek
            shared.cond.unlock()
            if let target { return target }
            guard let start,
                  let nodeTime = audioNode.lastRenderTime,
                  let playerTime = audioNode.playerTime(forNodeTime: nodeTime)
            else { return clockBase }
            return start + Double(playerTime.sampleTime) / playerTime.sampleRate
        }
        guard let hostStart else { return clockBase }
        return clockBase + CACurrentMediaTime() - hostStart
    }

    func play() {
        guard !playing else { return }
        playing = true
        if decoder.audioFormat != nil {
            if !engine.isRunning { try? engine.start() }
            shared.cond.lock()
            shared.wantsPlay = true
            // Nach einem Sprung startet der Dekoder den Ton selbst, sobald das erste Stück bereitliegt.
            if !shared.audioNeedsStart { audioNode.play() }
            shared.cond.unlock()
        } else {
            hostStart = CACurrentMediaTime()
        }
    }

    func pause() {
        guard playing else { return }
        clockBase = clock()
        playing = false
        hostStart = nil
        shared.cond.lock()
        shared.wantsPlay = false
        shared.cond.unlock()
        audioNode.pause()
    }

    func seek(to seconds: Double) {
        let target = max(0, min(seconds, duration))
        ended = false
        clockBase = target
        if hostStart != nil { hostStart = CACurrentMediaTime() }
        audioNode.stop()
        shared.cond.lock()
        shared.seekTarget = target
        shared.pendingSeek = target
        shared.frames.removeAll()
        shared.showNextImmediately = true
        shared.cond.broadcast()
        shared.cond.unlock()
    }

    func nextFrame() -> CVPixelBuffer? {
        let now = clock()
        shared.cond.lock()
        defer { shared.cond.unlock() }
        var out: CVPixelBuffer?
        if shared.showNextImmediately, shared.pendingSeek == nil, let first = shared.frames.first {
            // Nach einem Sprung das erste Bild sofort zeigen, auch in der Pause.
            out = first.buffer
            shared.frames.removeFirst()
            shared.showNextImmediately = false
        }
        if playing {
            while let first = shared.frames.first, first.pts <= now {
                out = first.buffer
                shared.frames.removeFirst()
            }
        }
        if out != nil { shared.cond.broadcast() }
        let finished = shared.eof && shared.frames.isEmpty && shared.scheduledAudio <= 0.01
        if finished, playing, !ended {
            ended = true
            DispatchQueue.main.async { [weak self] in self?.onEnd?() }
        }
        return out
    }

    func close() {
        shared.cond.lock()
        shared.stop = true
        shared.cond.broadcast()
        shared.cond.unlock()
        audioNode.stop()
        engine.stop()
    }
}

/// Zustand, den Dekodier-Thread und Hauptthread gemeinsam nutzen. Zugriff nur unter `cond`.
final class FFmpegShared: @unchecked Sendable {
    let cond = NSCondition()
    var frames: [(pts: Double, buffer: CVPixelBuffer)] = []
    var scheduledAudio: Double = 0      // Sekunden Ton, die noch nicht abgespielt sind
    var audioStartPTS: Double?          // Zeit des ersten Samples seit Start oder Sprung
    var seekTarget: Double?             // vom Dekoder noch nicht ausgeführter Sprung
    var pendingSeek: Double?            // Sprung, für den noch kein Bild oder Ton da ist
    var generation = 0                  // steigt bei jedem Sprung; alte Ton-Rückmeldungen zählen nicht
    var wantsPlay = false
    var audioNeedsStart = true
    var showNextImmediately = true
    var eof = false
    var stop = false
}

enum FFmpegError: LocalizedError {
    case open(String)
    var errorDescription: String? {
        switch self { case .open(let msg): return msg }
    }
}
