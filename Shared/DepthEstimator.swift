import Accelerate
import CoreML
import Foundation
import Vision

/// Schätzt aus dem aufgenommenen Bild eine Tiefenkarte (Depth Anything V2 als CoreML-Modell).
/// Läuft auf einer eigenen Queue; ist sie beschäftigt, werden neue Bilder verworfen.
final class DepthEstimator: @unchecked Sendable {
    private let queue = DispatchQueue(label: "depth", qos: .userInteractive)
    private let busy = Locked(false)
    private var request: VNCoreMLRequest?

    let output = Locked<DepthMap?>(nil)
    let counters: Locked<Counters>
    let settings: Locked<StereoSettings>

    private var previous: [Float] = []
    private var runMin: Float = 0
    private var runMax: Float = 1
    private var version = 0

    private(set) var modelName: String?
    var isReady: Bool { request != nil }

    init(settings: Locked<StereoSettings>, counters: Locked<Counters>) {
        self.settings = settings
        self.counters = counters
    }

    // MARK: Modell laden

    /// Sucht das Modell an den üblichen Orten. Gibt eine Statusmeldung zurück.
    func loadModel() -> String {
        guard request == nil else { return "Modell geladen: \(modelName ?? "?")" }
        for url in Self.candidateURLs() {
            do {
                let compiled = try Self.compiledURL(for: url)
                let config = MLModelConfiguration()
                // Neural Engine bevorzugen, damit die GPU dem Spiel bleibt.
                config.computeUnits = .cpuAndNeuralEngine
                let model = try MLModel(contentsOf: compiled, configuration: config)
                let vnModel = try VNCoreMLModel(for: model)
                let req = VNCoreMLRequest(model: vnModel)
                req.imageCropAndScaleOption = .scaleFill
                request = req
                modelName = url.lastPathComponent
                return "Modell geladen: \(url.lastPathComponent)"
            } catch {
                NSLog("RokidSBS3DViewer: Modell %@ nicht ladbar: %@", url.path, error.localizedDescription)
            }
        }
        return "Kein Tiefenmodell gefunden – Ersatz-Tiefe (unten = nah) aktiv"
    }

    static func appSupportDir() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("RokidSBS3DViewer", isDirectory: true)
    }

    private static func candidateURLs() -> [URL] {
        var dirs: [URL] = []
        if let env = ProcessInfo.processInfo.environment["ROKID3D_MODEL"] {
            return [URL(fileURLWithPath: env)]
        }
        if let res = Bundle.main.resourceURL { dirs.append(res) }
        dirs.append(appSupportDir())
        dirs.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Models"))

        let fm = FileManager.default
        var found: [URL] = []
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            found += items
                .filter { ["mlmodelc", "mlpackage"].contains($0.pathExtension) && $0.lastPathComponent.contains("Depth") }
                .sorted { $0.pathExtension == "mlmodelc" && $1.pathExtension != "mlmodelc" }
        }
        return found
    }

    /// .mlpackage einmalig kompilieren und im Application-Support-Ordner zwischenspeichern.
    private static func compiledURL(for url: URL) throws -> URL {
        if url.pathExtension == "mlmodelc" { return url }
        let fm = FileManager.default
        let cacheDir = appSupportDir().appendingPathComponent("Compiled", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let target = cacheDir.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".mlmodelc")
        if fm.fileExists(atPath: target.path) { return target }
        let tmp = try MLModel.compileModel(at: url)
        try? fm.removeItem(at: target)
        try fm.moveItem(at: tmp, to: target)
        return target
    }

    // MARK: Schätzung

    func submit(_ pb: CVPixelBuffer) {
        guard let request else { return }
        var accepted = false
        busy.update { if !$0 { $0 = true; accepted = true } }
        guard accepted else { return }

        queue.async { [weak self] in
            guard let self else { return }
            defer { self.busy.set(false) }
            let t0 = CFAbsoluteTimeGetCurrent()
            let handler = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
            do {
                try handler.perform([request])
            } catch {
                NSLog("RokidSBS3DViewer: Tiefenschätzung fehlgeschlagen: %@", error.localizedDescription)
                return
            }
            guard let raw = Self.extract(request.results) else { return }
            self.publish(raw.values, width: raw.width, height: raw.height)
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            self.counters.update { $0.depthRuns += 1; $0.depthMs = $0.depthMs * 0.8 + ms * 0.2 }
        }
    }

    /// Normalisieren (Min/Max geglättet) und zeitlich glätten.
    private func publish(_ raw: [Float], width: Int, height: Int) {
        var values = raw
        let lo = vDSP.minimum(values)
        let hi = vDSP.maximum(values)
        let s = settings.get().smoothing
        if previous.count != values.count {
            runMin = lo; runMax = hi
        } else {
            runMin = runMin * s + lo * (1 - s)
            runMax = runMax * s + hi * (1 - s)
        }
        let range = max(runMax - runMin, 1e-6)
        values = vDSP.add(-runMin, values)
        values = vDSP.multiply(1 / range, values)
        values = vDSP.clip(values, to: 0...1)

        if previous.count == values.count, s > 0 {
            // previous + (values - previous) * (1 - s)
            values = vDSP.linearInterpolate(previous, values, using: 1 - s)
        }
        previous = values
        version += 1
        output.set(DepthMap(width: width, height: height, values: values, version: version))
    }

    private static func extract(_ results: [VNObservation]?) -> (values: [Float], width: Int, height: Int)? {
        if let obs = results?.first as? VNPixelBufferObservation {
            return read(pixelBuffer: obs.pixelBuffer)
        }
        if let obs = results?.first as? VNCoreMLFeatureValueObservation,
           let arr = obs.featureValue.multiArrayValue {
            return read(multiArray: arr)
        }
        return nil
    }

    private static func read(pixelBuffer pb: CVPixelBuffer) -> (values: [Float], width: Int, height: Int)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        var out = [Float](repeating: 0, count: w * h)

        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_OneComponent16Half:
            out.withUnsafeMutableBytes { dst in
                var src = vImage_Buffer(data: base, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: rowBytes)
                var dstBuf = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
                vImageConvert_Planar16FtoPlanarF(&src, &dstBuf, 0)
            }
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0..<h {
                let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
                for x in 0..<w { out[y * w + x] = row[x] }
            }
        case kCVPixelFormatType_OneComponent8:
            for y in 0..<h {
                let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w { out[y * w + x] = Float(row[x]) / 255 }
            }
        default:
            NSLog("RokidSBS3DViewer: unbekanntes Tiefenformat %u", CVPixelBufferGetPixelFormatType(pb))
            return nil
        }
        return (out, w, h)
    }

    private static func read(multiArray arr: MLMultiArray) -> (values: [Float], width: Int, height: Int)? {
        let shape = arr.shape.map(\.intValue)
        guard shape.count >= 2 else { return nil }
        let h = shape[shape.count - 2]
        let w = shape[shape.count - 1]
        let n = w * h
        var out = [Float](repeating: 0, count: n)
        if arr.dataType == .float32 {
            arr.withUnsafeBufferPointer(ofType: Float.self) { src in
                for i in 0..<n { out[i] = src[i] }
            }
        } else {
            for i in 0..<n { out[i] = arr[i].floatValue }
        }
        return (out, w, h)
    }
}
