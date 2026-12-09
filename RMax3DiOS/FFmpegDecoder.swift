import AVFoundation
import CoreVideo

/// Liest und dekodiert auf einem eigenen Thread. Bilder landen als BGRA-Pixelbuffer in
/// `shared.frames`, Ton wird direkt auf dem AVAudioPlayerNode eingeplant.
final class FFmpegDecoder: @unchecked Sendable {
    let shared = FFmpegShared()
    let duration: Double
    let displaySize: CGSize
    let audioFormat: AVAudioFormat?
    var audioNode: AVAudioPlayerNode?

    private static let maxFrames = 8          // dekodierte Bilder im Voraus
    private static let maxAudioAhead = 1.5    // Sekunden Ton im Voraus

    private var fmt: UnsafeMutablePointer<AVFormatContext>?
    private var videoCtx: UnsafeMutablePointer<AVCodecContext>?
    private var audioCtx: UnsafeMutablePointer<AVCodecContext>?
    private let videoIndex: Int32
    private let audioIndex: Int32
    private let videoTimeBase: Double
    private let audioTimeBase: Double
    private let frameDuration: Double
    private let startOffset: Double
    private var sws: OpaquePointer?
    private var swr: OpaquePointer?
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var lastVideoPTS: Double = 0
    // Nach einem Sprung: Bild und Ton vor dieser Zeit verwerfen (der Sprung landet am Keyframe davor).
    private var dropVideoBefore: Double?
    private var dropAudioBefore: Double?

    init(path: String) throws {
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&ctx, path, nil, nil) == 0, let ctx else {
            throw FFmpegError.open("Datei lässt sich nicht öffnen")
        }
        fmt = ctx
        guard avformat_find_stream_info(ctx, nil) >= 0 else {
            avformat_close_input(&fmt)
            throw FFmpegError.open("Datei enthält keine lesbaren Spuren")
        }

        let v = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard v >= 0, let vctx = Self.openCodec(ctx, index: v) else {
            avformat_close_input(&fmt)
            throw FFmpegError.open("Kein abspielbares Video in der Datei (Codec nicht unterstützt)")
        }
        videoIndex = v
        videoCtx = vctx
        let vstream = ctx.pointee.streams[Int(v)]!.pointee
        videoTimeBase = av_q2d(vstream.time_base)
        let rate = av_q2d(vstream.avg_frame_rate)
        frameDuration = rate > 1 ? 1 / rate : 1.0 / 25

        // Pixel-Seitenverhältnis berücksichtigen (z. B. anamorphe DVD-Rips).
        let sar = vctx.pointee.sample_aspect_ratio
        let w = Double(vctx.pointee.width), h = Double(vctx.pointee.height)
        let factor = sar.num > 0 && sar.den > 0 ? Double(sar.num) / Double(sar.den) : 1
        displaySize = CGSize(width: (w * factor / 2).rounded() * 2, height: h)

        let a = av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, v, nil, 0)
        if a >= 0, let actx = Self.openCodec(ctx, index: a), actx.pointee.sample_rate > 0 {
            audioIndex = a
            audioCtx = actx
            audioTimeBase = av_q2d(ctx.pointee.streams[Int(a)]!.pointee.time_base)
            audioFormat = AVAudioFormat(standardFormatWithSampleRate: Double(actx.pointee.sample_rate), channels: 2)
            swr = rmx_make_resampler(actx, actx.pointee.sample_rate)
        } else {
            audioIndex = -1
            audioTimeBase = 0
            audioFormat = nil
        }

        let start = ctx.pointee.start_time
        startOffset = start != rmx_nopts() ? Double(start) / Double(AV_TIME_BASE) : 0
        let dur = ctx.pointee.duration
        duration = dur > 0 ? Double(dur) / Double(AV_TIME_BASE) : 0
    }

    private static func openCodec(_ ctx: UnsafeMutablePointer<AVFormatContext>, index: Int32)
        -> UnsafeMutablePointer<AVCodecContext>? {
        let stream = ctx.pointee.streams[Int(index)]!.pointee
        guard let codec = avcodec_find_decoder(stream.codecpar.pointee.codec_id),
              let cctx = avcodec_alloc_context3(codec) else { return nil }
        guard avcodec_parameters_to_context(cctx, stream.codecpar) >= 0 else {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = cctx
            avcodec_free_context(&tmp)
            return nil
        }
        cctx.pointee.pkt_timebase = stream.time_base
        cctx.pointee.thread_count = 0            // automatisch: alle Kerne
        guard avcodec_open2(cctx, codec, nil) >= 0 else {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = cctx
            avcodec_free_context(&tmp)
            return nil
        }
        return cctx
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "FFmpeg"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    // MARK: Dekodier-Schleife

    private func run() {
        let packet = av_packet_alloc()
        let frame = av_frame_alloc()
        defer {
            var p = packet; av_packet_free(&p)
            var f = frame; av_frame_free(&f)
            cleanup()
        }
        guard let packet, let frame else { return }

        while true {
            shared.cond.lock()
            while !shared.stop, shared.seekTarget == nil,
                  shared.eof || shared.frames.count >= Self.maxFrames
                    || (audioCtx != nil && shared.scheduledAudio > Self.maxAudioAhead) {
                shared.cond.wait()
            }
            if shared.stop { shared.cond.unlock(); return }
            if let target = shared.seekTarget {
                shared.seekTarget = nil
                shared.generation += 1
                shared.frames.removeAll()
                shared.scheduledAudio = 0
                shared.audioStartPTS = nil
                shared.audioNeedsStart = true
                shared.eof = false
                shared.cond.unlock()
                audioNode?.stop()         // noch eingeplante Stücke von vor dem Sprung verwerfen
                performSeek(to: target)
                continue
            }
            shared.cond.unlock()

            if av_read_frame(fmt, packet) < 0 {
                // Dateiende: Dekoder leeren, dann auf Sprung oder Ende warten.
                if let videoCtx { decode(videoCtx, packet: nil, frame: frame, video: true) }
                if let audioCtx { decode(audioCtx, packet: nil, frame: frame, video: false) }
                shared.cond.lock()
                shared.eof = true
                shared.pendingSeek = nil
                shared.cond.unlock()
                continue
            }
            if packet.pointee.stream_index == videoIndex, let videoCtx {
                decode(videoCtx, packet: packet, frame: frame, video: true)
            } else if packet.pointee.stream_index == audioIndex, let audioCtx {
                decode(audioCtx, packet: packet, frame: frame, video: false)
            }
            av_packet_unref(packet)
        }
    }

    private func decode(_ ctx: UnsafeMutablePointer<AVCodecContext>, packet: UnsafeMutablePointer<AVPacket>?,
                        frame: UnsafeMutablePointer<AVFrame>, video: Bool) {
        guard avcodec_send_packet(ctx, packet) >= 0 || packet == nil else { return }
        while avcodec_receive_frame(ctx, frame) >= 0 {
            if video { handleVideo(frame) } else { handleAudio(frame) }
            av_frame_unref(frame)
        }
    }

    private func performSeek(to target: Double) {
        let ts = Int64((target + startOffset) * Double(AV_TIME_BASE))
        av_seek_frame(fmt, -1, ts, AVSEEK_FLAG_BACKWARD)
        if let videoCtx { avcodec_flush_buffers(videoCtx) }
        if let audioCtx {
            avcodec_flush_buffers(audioCtx)
            // Resampler neu anlegen, damit kein Rest vom alten Stück nachklingt.
            swr_free(&swr)
            swr = rmx_make_resampler(audioCtx, audioCtx.pointee.sample_rate)
        }
        dropVideoBefore = target
        dropAudioBefore = audioCtx != nil ? target : nil
    }

    private func seconds(_ frame: UnsafeMutablePointer<AVFrame>, timeBase: Double) -> Double? {
        var pts = frame.pointee.best_effort_timestamp
        if pts == rmx_nopts() { pts = frame.pointee.pts }
        guard pts != rmx_nopts() else { return nil }
        return Double(pts) * timeBase - startOffset
    }

    // MARK: Bild

    private func handleVideo(_ frame: UnsafeMutablePointer<AVFrame>) {
        let pts = seconds(frame, timeBase: videoTimeBase) ?? (lastVideoPTS + frameDuration)
        lastVideoPTS = pts
        if let drop = dropVideoBefore, pts < drop - frameDuration / 2 { return }
        guard let pb = convert(frame) else { return }

        shared.cond.lock()
        shared.frames.append((pts, pb))
        if audioCtx == nil, shared.pendingSeek != nil { shared.pendingSeek = nil }
        shared.cond.unlock()
        dropVideoBefore = nil
    }

    private func convert(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let srcW = frame.pointee.width, srcH = frame.pointee.height
        guard srcW > 0, srcH > 0 else { return nil }
        let dstW = Int32(displaySize.width), dstH = srcH
        if poolSize != (Int(dstW), Int(dstH)) {
            pool = Self.makePool(width: Int(dstW), height: Int(dstH))
            poolSize = (Int(dstW), Int(dstH))
        }
        sws = OpaquePointer(sws_getCachedContext(
            UnsafeMutablePointer(sws), srcW, srcH, AVPixelFormat(rawValue: frame.pointee.format),
            dstW, dstH, AV_PIX_FMT_BGRA, Int32(SWS_BILINEAR.rawValue), nil, nil, nil))
        guard let sws, let pool else { return nil }

        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let base = CVPixelBufferGetBaseAddress(out) else { return nil }
        let stride = Int32(CVPixelBufferGetBytesPerRow(out))
        let ok = rmx_scale_to_bgra(UnsafeMutablePointer(sws), frame,
                                   base.assumingMemoryBound(to: UInt8.self), stride) > 0
        return ok ? out : nil
    }

    private static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 12] as CFDictionary,
                                attrs as CFDictionary, &pool)
        return pool
    }

    // MARK: Ton

    private func handleAudio(_ frame: UnsafeMutablePointer<AVFrame>) {
        guard let swr, let format = audioFormat, let node = audioNode else { return }
        let pts = seconds(frame, timeBase: audioTimeBase)
        if let drop = dropAudioBefore, let pts, pts + Double(frame.pointee.nb_samples) / format.sampleRate < drop {
            return
        }
        let capacity = AVAudioFrameCount(frame.pointee.nb_samples + 256)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity),
              let channels = buffer.floatChannelData else { return }
        let n = rmx_resample(swr, frame, channels[0], channels[1], Int32(capacity))
        guard n > 0 else { return }
        buffer.frameLength = AVAudioFrameCount(n)
        let length = Double(n) / format.sampleRate

        shared.cond.lock()
        if shared.audioStartPTS == nil {
            shared.audioStartPTS = pts ?? dropAudioBefore ?? 0
            shared.pendingSeek = nil
        }
        shared.scheduledAudio += length
        let generation = shared.generation
        shared.cond.unlock()
        dropAudioBefore = nil

        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [shared] _ in
            shared.cond.lock()
            if shared.generation == generation { shared.scheduledAudio -= length }
            shared.cond.broadcast()
            shared.cond.unlock()
        }
        shared.cond.lock()
        // Erst jetzt starten, damit die Abspielzeit des Knotens beim ersten Sample bei null beginnt.
        if shared.audioNeedsStart {
            shared.audioNeedsStart = false
            if shared.wantsPlay { node.play() }
        }
        shared.cond.unlock()
    }

    // MARK: Aufräumen

    private func cleanup() {
        if sws != nil { sws_freeContext(UnsafeMutablePointer(sws)); sws = nil }
        swr_free(&swr)
        avcodec_free_context(&videoCtx)
        avcodec_free_context(&audioCtx)
        avformat_close_input(&fmt)
    }
}
