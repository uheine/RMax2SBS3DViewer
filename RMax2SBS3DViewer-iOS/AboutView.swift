import SwiftUI

/// Info-Bildschirm mit Version und den Lizenzhinweisen für FFmpeg (LGPL 2.1).
struct AboutView: View {
    @Environment(\.dismiss) private var dismiss

    private static let repo = URL(string: "https://github.com/uheine/RMax2SBS3DViewer")!
    private static let ffmpeg = URL(string: "https://ffmpeg.org")!

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    private var ffmpegVersion: String { String(cString: av_version_info()) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Version", value: appVersion)
                }

                Section {
                    Text("""
                    MKV, AVI und andere Formate, die iOS nicht selbst abspielt, dekodiert die App mit \
                    FFmpeg \(ffmpegVersion). FFmpeg ist freie Software unter der GNU Lesser General \
                    Public License (LGPL) Version 2.1 oder neuer.
                    """)
                    Text("""
                    Verwendet wird der unveränderte Quellcode von ffmpeg.org. Er ist ohne GPL-Teile gebaut \
                    und fest in die App gelinkt. Wer FFmpeg austauschen will, findet den Quellcode der App \
                    und das Skript, das FFmpeg baut, auf GitHub und kann die App damit mit einer eigenen \
                    FFmpeg-Version neu bauen.
                    """)
                    Link("FFmpeg-Quellcode (ffmpeg.org)", destination: Self.ffmpeg)
                    Link("Quellcode der App (GitHub)", destination: Self.repo)
                    NavigationLink("Lizenztext der LGPL 2.1") { LicenseTextView() }
                } header: {
                    Text("FFmpeg")
                } footer: {
                    Text("FFmpeg ist eine Marke von Fabrice Bellard, dem Gründer des FFmpeg-Projekts.")
                }
            }
            .navigationTitle("Über die App")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
        }
    }
}

/// Vollständiger Text der LGPL 2.1, so wie er mit FFmpeg ausgeliefert wird.
private struct LicenseTextView: View {
    private var text: String {
        guard let url = Bundle.main.url(forResource: "LGPL-2.1", withExtension: "txt"),
              let content = try? String(contentsOf: url, encoding: .utf8)
        else { return "Lizenztext fehlt im App-Paket." }
        return content
    }

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding()
        }
        .navigationTitle("LGPL 2.1")
        .navigationBarTitleDisplayMode(.inline)
    }
}
