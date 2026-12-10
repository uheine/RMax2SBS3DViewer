import MetalKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PlayerView: View {
    @ObservedObject var model: PlayerModel
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var showAbout = false

    @AppStorage("show3D") private var show3D = false
    @AppStorage("showLayout") private var showLayout = false
    @AppStorage("showStatus") private var showStatus = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Oben fest: Vorschau, Wiedergabe, Auswahl, Steuerfläche. Darunter scrollen die Einstellungen.
                VStack(spacing: 10) {
                    PreviewView(model: model)
                        .aspectRatio(32 / 9, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    if let title = model.videoTitle {
                        Text(title).font(.headline).lineLimit(1)
                        transport
                    }
                    HStack {
                        PhotosPicker(selection: $photoItems, matching: .videos) {
                            Label("Fotos", systemImage: "photo.on.rectangle")
                        }
                        Spacer()
                        Button { showFiles = true } label: {
                            Label("Dateien", systemImage: "folder")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isLoading)
                    if model.videoTitle != nil {
                        ControlPad(model: model)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 6)
                // Vorrang vor der Form, sonst drückt sie die Vorschau auf Briefmarkengröße.
                .layoutPriority(1)

                Form {
                    Section {
                        if show3D {
                            Picker("Quelle", selection: $model.sourceLayout) {
                                Text("2D").tag(SourceLayout.mono)
                                Text("SBS").tag(SourceLayout.fullSBS)
                                Text("Half-SBS").tag(SourceLayout.halfSBS)
                            }
                            .pickerStyle(.segmented)
                            // Nur für 2D-Quellen: Tiefe schätzen und daraus zwei Ansichten rechnen.
                            Group {
                                slider("Stärke", value: $model.strength, range: 0...0.06, format: "%.3f")
                                slider("Konvergenz", value: $model.convergence, range: 0...1, format: "%.2f")
                                slider("Glättung", value: $model.smoothing, range: 0...0.95, format: "%.2f")
                                Toggle("Tiefenkarte anzeigen", isOn: $model.showDepth)
                            }
                            .disabled(model.sourceLayout != .mono)
                            Toggle("Augen tauschen", isOn: $model.swapEyes)
                            Toggle("Brille streckt Hälften", isOn: $model.stretchedEyes)
                        }
                    } header: { header("3D", isOpen: $show3D) }

                    Section {
                        if showLayout {
                            slider("Größe", value: $model.zoom, range: 0.3...1.5, format: "%.0f%%", factor: 100)
                            slider("Horizontal", value: $model.offsetX, range: -0.5...0.5, format: "%+.2f")
                            slider("Vertikal", value: $model.offsetY, range: -0.5...0.5, format: "%+.2f")
                            Button("Zurücksetzen") { model.resetLayout() }
                        }
                    } header: { header("Bild", isOpen: $showLayout) }

                    Section {
                        if showStatus {
                            Text(model.status)
                            Label(model.glasses ?? "Keine Brille angeschlossen",
                                  systemImage: model.glasses == nil ? "eyeglasses.slash" : "eyeglasses")
                                .font(.caption)
                            Text(model.displayDiagnosis).font(.caption).foregroundStyle(.secondary)
                            Text(model.modelStatus).font(.caption).foregroundStyle(.secondary)
                            if !model.stats.isEmpty {
                                Text(model.stats).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    } header: { header("Status", isOpen: $showStatus) }
                }
            }
            .background(ExternalDisplayRegistrar().frame(width: 0, height: 0).allowsHitTesting(false))
            .navigationTitle("SBS 3D")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAbout = true } label: { Image(systemName: "info.circle") }
                        .accessibilityLabel("Über die App")
                }
            }
            .sheet(isPresented: $showAbout) { AboutView() }
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await model.play(entries: items.map { .photo($0) }) }
            photoItems = []
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .item],
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            // Nach Namen sortiert, damit Folgen in der richtigen Reihenfolge laufen.
            let sorted = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            Task { await model.play(entries: sorted.map { .file($0) }) }
        }
    }

    /// Abschnittskopf zum Auf- und Zuklappen.
    private func header(_ title: String, isOpen: Binding<Bool>) -> some View {
        Button {
            withAnimation(.snappy) { isOpen.wrappedValue.toggle() }
        } label: {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: "chevron.right")
                    .rotationEffect(.degrees(isOpen.wrappedValue ? 90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var transport: some View {
        VStack(spacing: 4) {
            Slider(value: $model.position, in: 0...max(model.duration, 0.1)) { editing in
                model.isScrubbing = editing
                if !editing { model.seek(to: model.position) }
            }
            HStack {
                Text(timeString(model.position))
                Spacer()
                Button { model.skip(-10) } label: { Image(systemName: "gobackward.10") }
                Button { model.togglePlay() } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.title2)
                }
                .padding(.horizontal, 24)
                Button { model.skip(10) } label: { Image(systemName: "goforward.10") }
                Spacer()
                Text(timeString(model.duration))
            }
            .buttonStyle(.borderless)
            .font(.caption.monospacedDigit())
        }
    }

    private func timeString(_ s: Double) -> String {
        let t = Int(s.isFinite ? s : 0)
        return t >= 3600
            ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
            : String(format: "%d:%02d", t / 60, t % 60)
    }

    private func slider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, format: String,
                        factor: Double = 1) -> some View {
        HStack {
            Text(label).frame(width: 96, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: format, value.wrappedValue * factor))
                .font(.caption.monospacedDigit())
                .frame(width: 44, alignment: .trailing)
        }
    }
}

/// Video aus der Fotomediathek, als Kopie in einem temporären Ordner.
struct Movie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Import", isDirectory: true)
            // Nur das zuletzt gewählte Video aufheben.
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = dir.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: target)
            return Movie(url: target)
        }
    }
}

/// Vorschau des SBS-Bilds auf dem iPhone.
struct PreviewView: UIViewRepresentable {
    let model: PlayerModel

    final class Coordinator { var renderer: StereoRenderer? }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.backgroundColor = .black
        view.preferredFramesPerSecond = 30
        if let r = StereoRenderer(view: view, frames: model.frames, depth: model.depth,
                                  settings: model.settings, counters: Locked(Counters())) {
            view.delegate = r
            context.coordinator.renderer = r
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {}
}

/// Große Fläche zum Steuern ohne Hinsehen: Tippen = Pause/Play, waagerecht wischen = spulen,
/// zweimal tippen = nächstes Video, dreimal tippen = an den Anfang bzw. vorheriges Video,
/// halten = Liste zur Auswahl.
/// Kurzes Wischen springt 10 s, ein Wisch über die ganze Breite 3 Minuten.
struct ControlPad: View {
    @ObservedObject var model: PlayerModel
    @State private var dragWidth: CGFloat?
    @State private var showList = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(Color(.tertiarySystemFill))
                if let dx = dragWidth {
                    let delta = Self.seconds(for: dx, width: geo.size.width)
                    VStack(spacing: 4) {
                        Image(systemName: delta < 0 ? "backward.fill" : "forward.fill").font(.title)
                        Text(String(format: "%+.0f s", delta)).font(.title2.monospacedDigit().bold())
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.largeTitle)
                        Text("Tippen: Pause/Play · Wischen: Spulen · Halten: Liste\n2× Tippen: Nächstes · 3× Tippen: Anfang/Vorheriges")
                            .multilineTextAlignment(.center)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.5) {
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                showList = true
            }
            .onTapGesture(count: 3) {
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                Task { await model.previousVideo() }
            }
            .onTapGesture(count: 2) {
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                Task { await model.nextVideo() }
            }
            .onTapGesture {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                model.togglePlay()
            }
            .gesture(
                DragGesture(minimumDistance: 15)
                    .onChanged { dragWidth = $0.translation.width }
                    .onEnded { value in
                        dragWidth = nil
                        let delta = Self.seconds(for: value.translation.width, width: geo.size.width)
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        model.skip(delta)
                    }
            )
        }
        .frame(height: 230)
        .sheet(isPresented: $showList) {
            PlaylistSheet(model: model)
                .presentationDetents([.medium, .large])
        }
    }

    /// Wischweite in Sekunden: mindestens 10 s, in 5-s-Schritten bis 180 s bei voller Breite.
    static func seconds(for dx: CGFloat, width: CGFloat) -> Double {
        let raw = Double(dx / max(width, 1)) * 180
        let stepped = (raw / 5).rounded() * 5
        let magnitude = max(10, abs(stepped))
        return dx < 0 ? -magnitude : magnitude
    }
}

/// Wiedergabeliste zum direkten Anspringen eines Videos.
struct PlaylistSheet: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if model.playlistTitles.isEmpty {
                    ContentUnavailableView("Keine Liste", systemImage: "list.bullet",
                                           description: Text("In Fotos oder Dateien mehrere Videos auswählen."))
                } else {
                    ScrollViewReader { proxy in
                        List(Array(model.playlistTitles.enumerated()), id: \.offset) { index, title in
                            Button {
                                Task { await model.select(index: index) }
                                dismiss()
                            } label: {
                                HStack {
                                    Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                    Text(title).lineLimit(2)
                                    Spacer()
                                    if index == model.playlistIndex {
                                        Image(systemName: "play.fill").foregroundStyle(.tint)
                                    }
                                }
                            }
                            .foregroundStyle(.primary)
                            .id(index)
                        }
                        .onAppear { proxy.scrollTo(model.playlistIndex, anchor: .center) }
                    }
                }
            }
            .navigationTitle("Wiedergabeliste")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
        }
    }
}
