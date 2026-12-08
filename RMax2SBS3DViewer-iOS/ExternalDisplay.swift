import MetalKit
import SwiftUI
import UIKit

/// Merkt sich, was iOS beim Anschließen eines Bildschirms gemeldet hat (für die Statusanzeige).
@MainActor
enum DisplayLog {
    private(set) static var entries: [String] = []
    private static var observers: [NSObjectProtocol] = []

    static func note(_ text: String) {
        let short = text.replacingOccurrences(of: "UIWindowSceneSessionRole", with: "")
        entries = Array((entries + [short]).suffix(4))
    }

    /// Szenen-Ereignisse mitschreiben, auch die, für die kein eigener Delegate zuständig ist.
    static func start() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) { n in
            let role = (n.object as? UIScene)?.session.role.rawValue ?? "?"
            MainActor.assumeIsolated { note("Szene \(role)") }
        })
        observers.append(nc.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { n in
            let role = (n.object as? UIScene)?.session.role.rawValue ?? "?"
            MainActor.assumeIsolated { note("Szene getrennt \(role)") }
        })
    }
}

/// Szene für die Brille: ein bildschirmfüllendes MTKView mit dem SBS-Bild.
final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var renderer: StereoRenderer?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        MainActor.assumeIsolated { DisplayLog.note("Szene verbunden \(session.role.rawValue)") }
        guard let windowScene = scene as? UIWindowScene else { return }
        MainActor.assumeIsolated {
            let model = PlayerModel.shared
            let screen = windowScene.screen
            // Größten angebotenen Modus nehmen (im 3D-Modus der Brille idealerweise 3840×1080).
            if let best = screen.availableModes.max(by: { $0.size.width * $0.size.height < $1.size.width * $1.size.height }),
               screen.currentMode != best {
                screen.currentMode = best
            }

            let window = UIWindow(windowScene: windowScene)
            let view = MTKView(frame: window.bounds)
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.backgroundColor = .black
            view.preferredFramesPerSecond = screen.maximumFramesPerSecond
            // Auf externen Bildschirmen 1 Bildpunkt = 1 Pixel des Modus.
            view.contentScaleFactor = screen.scale
            if let r = StereoRenderer(view: view, frames: model.frames, depth: model.depth,
                                      settings: model.settings, counters: model.counters) {
                view.delegate = r
                renderer = r
            }
            let vc = UIViewController()
            vc.view = view
            window.rootViewController = vc
            window.isHidden = false
            self.window = window
            model.externalDisplayConnected(screen)
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        MainActor.assumeIsolated {
            window = nil
            renderer = nil
            PlayerModel.shared.externalDisplayDisconnected()
        }
    }
}

/// Ab iOS 27 bekommt eine App die Szene für einen externen Bildschirm nur noch, wenn ein
/// View-Controller sie als „Scene Accessory“ anmeldet; sonst spiegelt iOS nur den iPhone-Bildschirm.
/// Bis iOS 26 reicht der Eintrag in der Info.plist.
struct ExternalDisplayRegistrar: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> RegistrarViewController { RegistrarViewController() }
    func updateUIViewController(_ vc: RegistrarViewController, context: Context) {}

    final class RegistrarViewController: UIViewController {
        private var registration: AnyObject?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
            if #available(iOS 27.0, *) {
                let config = UISceneConfiguration(name: "External", sessionRole: .windowExternalDisplayNonInteractive)
                config.delegateClass = ExternalSceneDelegate.self
                registration = registerSceneAccessory(.externalNonInteractive(sceneConfiguration: config))
                DisplayLog.note("Zubehör angemeldet")
            }
        }
    }
}
