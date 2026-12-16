import UIKit
import Capacitor
import OvisWireGuard

@UIApplicationMain
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        NotificationCenter.default.post(name: .capacitorDidRegisterForRemoteNotifications, object: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NotificationCenter.default.post(name: .capacitorDidFailToRegisterForRemoteNotifications, object: error)
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // before any SSH dial: the app's own WireGuard peer, when one is set up (WireGuardView)
        WireGuard.install()
        #if DEBUG
        // `-wireguardScreen [paste|check|cycle|/a/file.conf]` opens the WireGuard screen over the app at launch (and pastes the
        // clipboard's config, checks the first PC it reaches, or takes that file), to drive it in the simulator
        if let index = CommandLine.arguments.firstIndex(of: "-wireguardScreen") {
            let then = index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : ""
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                let root = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }.first
                let screen = WireGuardController()
                root?.present(screen, animated: true)
                try? await Task.sleep(nanoseconds: 800_000_000)
                if then == "paste" { screen.rootView.model.paste() }
                if then == "cycle" {  // through it, turned off (direct: no answer), on again (through it)
                    for on in [true, false, true] {
                        WireGuard.enabled = on
                        print("wireguard \(on ? "on" : "off"):", await WireGuard.probe(host: "10.9.0.1", port: 22))
                    }
                }
                if then.hasPrefix("/"), let text = try? String(contentsOfFile: then, encoding: .utf8) { screen.rootView.model.take(text) }
                if then == "check" { if let pc = screen.rootView.model.reached.first { screen.rootView.model.check(pc) } else { print("wireguard probe:", await WireGuard.probe(host: "10.9.0.1", port: 22)) } }
            }
        }
        #endif
        // here, not in a plugin: a launch the watch wakes may never load the WebView
        WatchBridge.shared.start()
        return true
    }

    func applicationWillResignActive(_ application: UIApplication) {
        // Sent when the application is about to move from active to inactive state. This can occur for certain types of temporary interruptions (such as an incoming phone call or SMS message) or when the user quits the application and it begins the transition to the background state.
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        // If your application supports background execution, this method is called instead of applicationWillTerminate: when the user quits.
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        // Called as part of the transition from the background to the active state; here you can undo many of the changes made on entering the background.
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
    }

    func applicationWillTerminate(_ application: UIApplication) {
        // Called when the application is about to terminate.
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default Configuration",
                                          sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }
}
