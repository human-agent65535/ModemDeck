import UIKit
import UserNotifications

@main
class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    var window: UIWindow?
    let credentialStore = ModemDeckCredentialStore()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        #if DEBUG
        installModemDeckUATCredentialFromEnvironment(in: credentialStore)
        if ProcessInfo.processInfo.environment["MODEMDECK_UAT_DIAGNOSTICS_RESET"] == "1" {
            ModemDeckDiagnostics.shared.setUploadEnabled(false)
        }
        #endif
        ModemDeckPushCoordinator.shared.configure(store: credentialStore)
        ModemDeckDiagnostics.shared.record(.app, "launched")
        return true
    }

    /// Phones stay portrait, but iPhone Duo's unfolded display runs the app wide. Declaring
    /// landscape there lets a launch made while unfolded start in the wide layout.
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return .all }
        guard let bounds = window?.windowScene?.screen.bounds else { return .portrait }
        return min(bounds.width, bounds.height) >= ModemDeckLayout.landscapePhoneMinimumShortSide
            ? .allButUpsideDown : .portrait
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        ModemDeckPushCoordinator.shared.didRegisterForRemoteNotifications(deviceToken: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        ModemDeckPushCoordinator.shared.didFailToRegisterForRemoteNotifications(error: error)
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        ModemDeckPushCoordinator.handleRemoteNotification(userInfo)
        completionHandler(.noData)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // The system decoded the payload for this call, and nothing changes it on the way to the main queue.
        nonisolated(unsafe) let userInfo = notification.request.content.userInfo
        nonisolated(unsafe) let completionHandler = completionHandler
        ModemDeckPushCoordinator.handleRemoteNotification(userInfo)
        Task { @MainActor in
            var seen = false
            if let route = ModemDeckPushCoordinator.shared.notificationRoute(from: userInfo) {
                seen = await ModemDeckConversationInFront.receives(route)
            }
            // No banner over a message that is there to be read. The phone may lie on the table, so it is still heard.
            completionHandler(seen ? [.sound] : [.banner, .list, .sound, .badge])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        ModemDeckPushCoordinator.handleNotificationResponse(
            response.notification.request.content.userInfo
        )
        completionHandler()
    }

    func applicationWillResignActive(_ application: UIApplication) {
        // Sent when the application is about to move from active to inactive state. This can occur for certain types of temporary interruptions (such as an incoming phone call or SMS message) or when the user quits the application and it begins the transition to the background state.
        // Use this method to pause ongoing tasks, disable timers, and invalidate graphics rendering callbacks. Games should use this method to pause the game.
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        // Use this method to release shared resources, save user data, invalidate timers, and store enough application state information to restore your application to its current state in case it is terminated later.
        // If your application supports background execution, this method is called instead of applicationWillTerminate: when the user quits.
    }

    func applicationWillEnterForeground(_ application: UIApplication) {
        // Called as part of the transition from the background to the active state; here you can undo many of the changes made on entering the background.
    }

    func applicationWillTerminate(_ application: UIApplication) {
        // Called when the application is about to terminate. Save data if appropriate. See also applicationDidEnterBackground:.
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
