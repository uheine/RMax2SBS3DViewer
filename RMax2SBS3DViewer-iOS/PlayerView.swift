import MetalKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PlayerView: View {
    @ObservedObject var model: PlayerModel
    @State private var photoItem: PhotosPickerItem?
    @State private var showFiles = false
    @State private var loading = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PreviewView(model: model)
                        .aspectRatio(32 / 9, contentMode: .fit)
                        .listRowInsets(EdgeInsets())
                    if let title = model.videoTitle {
                        Text(title).font(.headline).lineLimit(1)
                        transport
                    }
                    HStack {
                        PhotosPicker(selection: $photoItem, matching: .videos) {
                            Label("Fotos", systemImage: "photo.on.rectangle")
                        }
                        Spacer()
                        Button { showFiles = true } label: {
                            Label("Dateien", systemImage: "folder")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(loading)
                }

                Section("3D") {
                    slider("Stärke", value: $model.strength, range: 0...0.06, format: "%.3f")
                    slider("Konvergenz", value: $model.convergence, range: 0...1, format: "%.2f")
                    slider("Glättung", value: $model.smoothing, range: 0...0.95, format: "%.2f")
                    Toggle("Augen tauschen", isOn: $model.swapEyes)
                    Toggle("Tiefenkarte anzeigen", isOn: $model.showDepth)
                    Toggle("Brille streckt Hälften", isOn: $model.stretchedEyes)
                }

                Section("Bild") {
                    slider("Größe", value: $model.zoom, range: 0.3...1.5, format: "%.0f%%", factor: 100)
                    slider("Horizontal", value: $model.offsetX, range: -0.5...0.5, format: "%+.2f")
                    slider("Vertikal", value: $model.offsetY, range: -0.5...0.5, format: "%+.2f")
                    Button("Zurücksetzen") { model.resetLayout() }
                }

                Section("Status") {
                    Text(model.status)
                    Label(model.glasses ?? "Keine Brille angeschlossen",
                          systemImage: model.glasses == nil ? "eyeglasses.slash" : "eyeglasses")
                        .font(.caption)
                    Text(model.modelStatus).font(.caption).foregroundStyle(.secondary)
                    if !model.stats.isEmpty {
                        Text(model.stats).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("SBS 3D")
            .navigationBarTitleDisplayMode(.inline)
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task { await loadPhoto(item) }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie]) { result in
            guard case .success(let url) = result else { return }
            Task { await model.open(url: url, title: url.lastPathComponent, securityScoped: true) }
        }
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

    private func loadPhoto(_ item: PhotosPickerItem) async {
        loading = true
        defer { loading = false; photoItem = nil }
        model.status = "Video wird geladen …"
        do {
            guard let movie = try await item.loadTransferable(type: Movie.self) else {
                model.status = "Video konnte nicht geladen werden"
                return
            }
            await model.open(url: movie.url, title: "Video aus Fotos", securityScoped: false)
        } catch {
            model.status = "Video konnte nicht geladen werden: \(error.localizedDescription)"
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
