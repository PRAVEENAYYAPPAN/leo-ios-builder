import SwiftUI
import UserNotifications

class LeoAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Main Voice/Tasks/Vault UI stays Portrait; LiveLaptopMirrorSheet unlocks Landscape dynamically!
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        return LeoAppDelegate.orientationLock
    }

    static func setMirrorLandscapeAllowed(_ allowed: Bool, target: UIInterfaceOrientationMask? = nil) {
        DispatchQueue.main.async {
            orientationLock = allowed ? .allButUpsideDown : .portrait
            guard let windowScene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first else {
                return
            }
            for win in windowScene.windows {
                if #available(iOS 16.0, *) {
                    win.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                }
            }
            if #available(iOS 16.0, *) {
                let desired: UIInterfaceOrientationMask = target ?? (allowed ? .allButUpsideDown : .portrait)
                if !allowed || target != nil {
                    let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: desired)
                    windowScene.requestGeometryUpdate(prefs) { _ in }
                }
            } else {
                let val = (target == .landscapeRight || target == .landscape)
                    ? UIInterfaceOrientation.landscapeRight.rawValue
                    : UIInterfaceOrientation.portrait.rawValue
                if !allowed || target != nil {
                    UIDevice.current.setValue(val, forKey: "orientation")
                    UIViewController.attemptRotationToDeviceOrientation()
                }
            }
        }
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let doneAction = UNNotificationAction(identifier: "LEO_DONE", title: "Done, Sir", options: [])
        let snoozeAction = UNNotificationAction(identifier: "LEO_SNOOZE", title: "Snooze 5 min", options: [])
        let alarmCat = UNNotificationCategory(
            identifier: "LEO_ALARM",
            actions: [doneAction, snoozeAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([alarmCat])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        return true
    }

    // Show notification banner + sound even while app is open
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    // Handle tapping a background "Tap to Open/Play" banner notification
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if let primary = info["openUrl"] as? String, !primary.isEmpty, let url = URL(string: primary) {
            let fallback = info["fallbackUrl"] as? String ?? ""
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:]) { ok in
                    if !ok, !fallback.isEmpty, let fb = URL(string: fallback) {
                        UIApplication.shared.open(fb)
                    }
                }
            }
        }
        completionHandler()
    }
}

@main
struct LeoApp: App {
    @UIApplicationDelegateAdaptor(LeoAppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

// v14.2-leotrace build trigger
