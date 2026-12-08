import AVFoundation
import PhotosUI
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
    @Published private(set) var isLoading = false
    @Published var isPlaying = false
    @Published var duration: Double = 0
    @Published var position: Double = 0
    @Published var isScrubbing = false
    @Published var status = "Video wählen"
    @Published var modelStatus = ""
    @Published var stats = ""
    @Published var glasses: String?             // Beschreibung des externen Bildschirms
    @Published var displayDiagnosis = ""        // was iOS an Bildschirmen und Szenen meldet

    @Published var strength: Double = 0.025 { didSet { push() } }
    @Published var convergence: Double = 0.4 { didSet { push() } }
    @Published var smoothing: Double = 0.6 { didSet { push() } }
    @Published var swapEyes = false { didSet { push() } }
    @Published var showDepth = false { didSet { push() } }
    @Published var stretchedEyes = true { didSet { push() } }
    @Published var sourceLayout = SourceLayout.mono { didSet { push() } }
    @Published var zoom: Double = UserDefaults.standard.object(forKey: "zoom") as? Double ?? 1 { didSet { push() } }
    @Published var offsetX: Double = UserDefaults.standard.double(forKey: "offsetX") { didSet { push() } }
    @Published var offsetY: Double = UserDefaults.standard.double(forKey: "offsetY") { didSet { push() } }

    // Pipeline
    let settings = Locked(StereoSettings())
    let counters = Locked(Counters())
    let frames = FrameStore()
    let depth: DepthEstimator

    private var source: VideoSource?
    private var displayLink: CADisplayLink?
    private var scopedURL: URL?
    private var statsTimer: Timer?
    private var lastCounters = Counters()
    private var lastPositionUpdate: CFTimeInterval = 0

    private init() {
        depth = DepthEstimator(settings: settings, counters: counters)
        DisplayLog.start()
        push()
        let depth = self.depth
        Task.detached(priority: .userInitiated) {
            let msg = depth.loadModel()
            await MainActor.run { PlayerModel.shared.modelStatus = msg }
        }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateStats()
                self?.updateDisplayDiagnosis()
            }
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
            zoom: Float(zoom), offsetX: Float(offsetX), offsetY: Float(offsetY),
            sourceLayout: sourceLayout))
        let d = UserDefaults.standard
        d.set(zoom, forKey: "zoom")
        d.set(offsetX, forKey: "offsetX")
        d.set(offsetY, forKey: "offsetY")
    }

    // MARK: Wiedergabeliste

    /// Ein Eintrag der Liste: Datei aus „Dateien“ oder Video aus der Fotomediathek.
    enum PlaylistEntry {
        case file(URL)
        case photo(PhotosPickerItem)
    }

    private var playlist: [PlaylistEntry] = []
    @Published private(set) var playlistIndex = 0
    /// Namen der Listeneinträge für die Auswahl.
    @Published private(set) var playlistTitles: [String] = []

    /// Neue Liste übernehmen und das erste Video starten.
    func play(entries: [PlaylistEntry]) async {
        guard !entries.isEmpty else { return }
        playlist = entries
        playlistIndex = 0
        var photoNumber = 0
        playlistTitles = entries.map {
            switch $0 {
            case .file(let url): return url.lastPathComponent
            case .photo:
                photoNumber += 1
                return "Video \(photoNumber) aus Fotos"
            }
        }
        await openCurrent()
    }

    /// Wie bei einem CD-Spieler: läuft das Video schon länger als 3 s, zurück an den Anfang,
    /// sonst zum vorherigen Video der Liste (vom ersten aus zum letzten).
    func previousVideo() async {
        guard !isLoading else { return }
        if position > 3 || playlist.count < 2 {
            seek(to: 0)
            return
        }
        playlistIndex = (playlistIndex - 1 + playlist.count) % playlist.count
        await openCurrent()
    }

    /// Am Ende eines Videos das nächste der Liste starten; nach dem letzten anhalten.
    private func videoEnded() {
        guard playlistIndex + 1 < playlist.count else {
            pause()
            status = playlist.count > 1 ? "Liste zu Ende" : "Video zu Ende"
            return
        }
        Task { await nextVideo() }
    }

    /// Bestimmtes Video der Liste starten.
    func select(index: Int) async {
        guard playlist.indices.contains(index), !isLoading else { return }
        playlistIndex = index
        await openCurrent()
    }

    /// Nächstes Video der Liste; nach dem letzten geht es wieder von vorn los.
    func nextVideo() async {
        guard playlist.count > 1, !isLoading else {
            status = "Kein weiteres Video – in Fotos oder Dateien mehrere auswählen"
            return
        }
        playlistIndex = (playlistIndex + 1) % playlist.count
        await openCurrent()
    }

    private func openCurrent() async {
        let counter = playlist.count > 1 ? " (\(playlistIndex + 1)/\(playlist.count))" : ""
        isLoading = true
        defer { isLoading = false }
        switch playlist[playlistIndex] {
        case .file(let url):
            await open(url: url, title: url.lastPathComponent + counter, securityScoped: true)
        case .photo(let item):
            status = "Video wird geladen …"
            do {
                guard let movie = try await item.loadTransferable(type: Movie.self) else {
                    status = "Video konnte nicht geladen werden"
                    return
                }
                await open(url: movie.url, title: "Video aus Fotos" + counter, securityScoped: false)
            } catch {
                status = "Video konnte nicht geladen werden: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Video laden

    /// `securityScoped`: URL aus dem Dateien-Dialog, Zugriff muss bis zum nächsten Video offen bleiben.
    /// Erst AVFoundation (sparsam, Hardware-Dekoder), sonst FFmpeg (MKV, AVI, DivX, AC3, DTS …).
    private func open(url: URL, title: String, securityScoped: Bool) async {
        stop()
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        if securityScoped, url.startAccessingSecurityScopedResource() { scopedURL = url }
        status = "Video wird geöffnet …"

        let newSource: VideoSource
        if let av = await AVFoundationSource.open(url: url) {
            newSource = av
        } else {
            do {
                newSource = try await FFmpegSource.open(url: url)
            } catch {
                status = "Video lässt sich nicht abspielen: \(error.localizedDescription)"
                return
            }
        }

        // Sehr breite Videos (etwa 3840×1080) sind fast immer schon Full-SBS.
        let size = newSource.displaySize
        sourceLayout = size.width / max(size.height, 1) >= 3 ? .fullSBS : .mono
        duration = newSource.duration
        newSource.onEnd = { [weak self] in self?.videoEnded() }
        source = newSource
        frames.clear()
        videoTitle = title
        position = 0
        startDisplayLink()
        play()
    }

    // MARK: Wiedergabe

    func play() {
        guard let source else { return }
        if duration > 0, position >= duration - 0.1 { seek(to: 0) }
        source.play()
        isPlaying = true
        UIApplication.shared.isIdleTimerDisabled = true
        status = glasses == nil ? "Läuft – Brille anschließen" : "Läuft – an der Brille den 3D-Modus einschalten"
    }

    func pause() {
        source?.pause()
        isPlaying = false
        UIApplication.shared.isIdleTimerDisabled = false
        status = "Pause"
    }

    func togglePlay() { isPlaying ? pause() : play() }

    func seek(to seconds: Double) {
        let t = max(0, min(seconds, duration))
        source?.seek(to: t)
        position = t
    }

    func skip(_ delta: Double) { seek(to: position + delta) }

    private func stop() {
        source?.close()
        source = nil
        displayLink?.invalidate()
        displayLink = nil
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
        guard let source else { return }
        let now = CACurrentMediaTime()
        if !isScrubbing, now - lastPositionUpdate > 0.25 {
            lastPositionUpdate = now
            position = source.position
        }
        guard let pb = source.nextFrame() else { return }
        frames.put(pb)
        // Bei einer SBS-Quelle ist die Tiefe schon im Bild; das spart Strom und Wärme.
        if sourceLayout == .mono { depth.submit(pb) }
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

    /// Zeigt, ob iOS überhaupt einen zweiten Bildschirm sieht und ob die Szene dafür entstanden ist.
    private func updateDisplayDiagnosis() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let external = scenes.filter { $0.session.role == .windowExternalDisplayNonInteractive }
        let screens = Set(scenes.map { ObjectIdentifier($0.screen) }).count
        var text = "iOS meldet \(scenes.count) Szene(n) auf \(screens) Bildschirm(en), davon extern: \(external.count)"
        if let s = external.first?.screen {
            let size = s.currentMode?.size ?? s.nativeBounds.size
            text += " (\(Int(size.width))×\(Int(size.height)))"
        }
        if !DisplayLog.entries.isEmpty { text += "\nEreignisse: " + DisplayLog.entries.joined(separator: " · ") }
        if displayDiagnosis != text { displayDiagnosis = text }
    }

    private func updateStats() {
        var c = counters.get()
        c.captured = frames.frameCount
        let vid = c.captured - lastCounters.captured
        let dep = c.depthRuns - lastCounters.depthRuns
        let ren = c.rendered - lastCounters.rendered
        lastCounters = c
        guard isPlaying else { stats = ""; return }
        let depthPart = sourceLayout != .mono ? "Tiefe: aus (SBS-Quelle)"
            : depth.isReady ? "Tiefe \(dep) fps (\(String(format: "%.0f", c.depthMs)) ms)" : "Tiefe: Ersatz"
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
