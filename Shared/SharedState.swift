import CoreVideo
import Foundation

/// Parameter, die das UI setzt und der Render-Thread liest.
struct StereoSettings {
    var strength: Float = 0.025      // maximale Verschiebung als Anteil der Bildbreite
    var convergence: Float = 0.4     // Tiefe (0 = fern, 1 = nah), die auf Bildschirmebene liegt
    var smoothing: Float = 0.6       // zeitliche Glättung der Tiefenkarte (0 = aus)
    var swapEyes = false
    var showDepth = false
    var stretchedEyes = true         // Brille streckt jede Hälfte auf volle Breite
    var zoom: Float = 1              // Bildgröße relativ zur Augenhälfte
    var offsetX: Float = 0           // Verschiebung nach rechts (Anteil der Augenbreite)
    var offsetY: Float = 0           // Verschiebung nach oben (Anteil der Augenhöhe)
    var sourceLayout = SourceLayout.mono
}

/// Aufbau des Quellbilds. Ist es schon Side-by-Side, werden die Hälften nur durchgereicht.
enum SourceLayout: Int {
    case mono = 0                    // normales 2D-Bild: Tiefe schätzen, zwei Ansichten rechnen
    case fullSBS = 1                 // links | rechts, jede Hälfte in voller Breite (z. B. 3840×1080)
    case halfSBS = 2                 // links | rechts, jede Hälfte auf halbe Breite gestaucht
}

/// Thread-sicherer Behälter für einen Wert.
final class Locked<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()

    init(_ value: T) { self.value = value }

    func get() -> T {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock(); value = newValue; lock.unlock()
    }

    func update(_ body: (inout T) -> Void) {
        lock.lock(); body(&value); lock.unlock()
    }
}

/// Neuestes Bild aus der Aufnahme.
final class FrameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private(set) var frameCount = 0

    func put(_ pb: CVPixelBuffer) {
        lock.lock(); buffer = pb; frameCount += 1; lock.unlock()
    }

    func latest() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }

    func clear() {
        lock.lock(); buffer = nil; lock.unlock()
    }
}

/// Normalisierte Tiefenkarte (0 = fern, 1 = nah).
struct DepthMap {
    let width: Int
    let height: Int
    let values: [Float]
    let version: Int
}

/// Laufzeit-Zähler für die Statusanzeige.
struct Counters {
    var captured = 0
    var depthRuns = 0
    var depthMs: Double = 0
    var rendered = 0
}
