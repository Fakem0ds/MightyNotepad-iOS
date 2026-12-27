import UIKit

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: windowScene)
        w.backgroundColor = UIColor(red: 0.98, green: 0.95, blue: 0.87, alpha: 1)
        w.rootViewController = WebViewController()
        w.makeKeyAndVisible()
        window = w
    }

    func sceneWillResignActive(_ scene: UIScene) {
        (window?.rootViewController as? WebViewController)?.updatePrivateOverlay()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        if let vc = window?.rootViewController as? WebViewController {
            vc.updatePrivateOverlay()
            vc.updateThemeFromPage()
        }
    }
}
