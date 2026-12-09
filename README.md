# RMax2SBS3DViewer

Mac-App, die Spiele und andere Fenster in 3D auf eine XR-Brille wie die Rokid Max 2 bringt. Die App nimmt ein Fenster auf, schätzt für jedes Bild die Tiefe mit Core ML und rechnet daraus ein Side-by-Side-Bild (SBS). Stellt man die Brille auf 3D, sieht man das Spiel räumlich, auch wenn es selbst gar kein 3D kann.

## So funktioniert es

1. Die Brille als zweiten Monitor an den Mac anschließen.
2. In der App das Fenster wählen, das aufgenommen werden soll, und als Ausgabe den Monitor der Brille.
3. Auf „Start“ klicken und die Brille in den 3D-Modus schalten.

Im Bedienfeld lassen sich die Augen tauschen, die Tiefenkarte zur Kontrolle einblenden und zwischen Full- und Half-SBS wechseln, je nachdem, ob die Brille die Hälften streckt. Mit ⌃⌥3 blendet man das Bedienfeld ein und aus.

## Voraussetzungen

macOS 14 oder neuer und eine Brille, die SBS-3D anzeigen kann. Beim ersten Start fragt macOS nach der Erlaubnis zur Bildschirmaufnahme. Ohne sie bekommt die App kein Bild.

## Beta testen

Die aktuelle Beta gibt es über TestFlight: https://testflight.apple.com/join/MjykrdfM

Dafür braucht man die TestFlight-App auf dem Mac.

## Selbst bauen

Das Tiefenmodell liegt nicht im Repository. Es ist Apples Core-ML-Fassung von Depth Anything V2 Small (etwa 50 MB) und wird von Hugging Face geladen:

```bash
scripts/download_model.sh
open RokidSBS3DViewer.xcodeproj
```

Danach in Xcode das eigene Team zum Signieren eintragen und bauen. `scripts/export.sh dmg` erzeugt eine signierte DMG, `scripts/export.sh appstore` ein Paket für App Store Connect.

Die iPhone-App RMax3DiOS hat ein eigenes Projekt, `RMax3DiOS.xcodeproj`. Ihr Code liegt in `RMax3DiOS/`, der Code der Mac-App in `RokidSBS3DViewer/`. Was beide nutzen (Tiefenschätzung, SBS-Renderer, Datenschutzangaben), steht in `Shared/`, das Modell in `Models/`.

Die iPhone-App braucht zusätzlich FFmpeg. Damit spielt sie MKV, AVI und andere Formate ab, die iOS selbst nicht kann. FFmpeg liegt ebenfalls nicht im Repository. Das Skript lädt die Quellen von ffmpeg.org und baut sie für iPhone und Simulator:

```bash
scripts/download_model.sh
scripts/build_ffmpeg.sh
open RMax3DiOS.xcodeproj
```

Das dauert ein paar Minuten. Die Bibliotheken landen in `Vendor/FFmpeg`. Gebaut werden nur die LGPL-Teile und nur die Demuxer und Decoder, die der Player braucht. Eine andere Version wählt man mit `FFMPEG_VERSION=9.0.3 scripts/build_ffmpeg.sh`. Fehlt dieser Schritt, bricht der iOS-Build ab, weil er die FFmpeg-Header nicht findet.

## Datenschutz

Die Tiefenschätzung läuft komplett auf dem Mac. Die App schickt keine Bilder ins Netz und sammelt keine Daten.

## Lizenz

MIT, siehe [LICENSE](LICENSE). Für das Tiefenmodell gilt die Lizenz, die Apple auf der Hugging-Face-Seite des Modells angibt. FFmpeg steht unter der LGPL 2.1 (oder neuer) und wird statisch in die iPhone-App gelinkt.

Rokid und Rokid Max sind Marken ihrer jeweiligen Inhaber. RMax2SBS3DViewer ist keine offizielle App von Rokid.
