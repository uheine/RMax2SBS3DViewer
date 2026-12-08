import MetalKit
import UIKit

/// Szene für die Brille: ein bildschirmfüllendes MTKView mit dem SBS-Bild.
final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var renderer: StereoRenderer?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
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
