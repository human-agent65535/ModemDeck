import UIKit
import SwiftUI

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var sessionController: ModemDeckSessionController?
    private var privacyShield: UIView?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let credentialStore = (UIApplication.shared.delegate as? AppDelegate)?.credentialStore ??
            ModemDeckCredentialStore()
        let controller = ModemDeckSessionController(credentialStore: credentialStore)
        sessionController = controller

        let window = UIWindow(windowScene: windowScene)
        window.tintColor = UIColor(Color.modemDeckTint)
        window.rootViewController = UIHostingController(
            rootView: ModemDeckRootView(controller: controller)
        )
        self.window = window
        window.makeKeyAndVisible()

        // A launch from Phone Recents or a contact card arrives here, not in scene(_:continue:).
        connectionOptions.userActivities.forEach(handleSystemRequest)

        if let response = connectionOptions.notificationResponse {
            ModemDeckPushCoordinator.handleNotificationResponse(
                response.notification.request.content.userInfo
            )
        }
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        handleSystemRequest(userActivity)
    }

    /// A call or message the system asked this app to start for a number.
    private func handleSystemRequest(_ activity: NSUserActivity) {
        if let number = ModemDeckPushCoordinator.dialNumber(from: activity) {
            sessionController?.requestDial(number: number)
        } else if let number = ModemDeckPushCoordinator.messageRecipient(from: activity) {
            sessionController?.requestMessage(number: number)
        }
    }

    func sceneWillResignActive(_ scene: UIScene) {
        guard let window, privacyShield == nil else { return }
        let shield = UIView(frame: window.bounds)
        shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shield.backgroundColor = .systemBackground

        let image = UIImageView(image: UIImage(systemName: "antenna.radiowaves.left.and.right"))
        image.translatesAutoresizingMaskIntoConstraints = false
        image.tintColor = window.tintColor
        image.contentMode = .scaleAspectFit
        shield.addSubview(image)
        NSLayoutConstraint.activate([
            image.centerXAnchor.constraint(equalTo: shield.centerXAnchor),
            image.centerYAnchor.constraint(equalTo: shield.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 52),
            image.heightAnchor.constraint(equalToConstant: 52)
        ])

        window.addSubview(shield)
        privacyShield = shield
    }

    #if DEBUG
    private var left = false

    func sceneDidEnterBackground(_ scene: UIScene) { left = true }

    /// A UI test cannot tap a notification, so coming back to the app stands for tapping one of this conversation.
    func sceneWillEnterForeground(_ scene: UIScene) {
        let environment = ProcessInfo.processInfo.environment
        guard left, environment["MODEMDECK_UAT_MODE"] == "1",
              let thread = environment["MODEMDECK_UAT_NOTIFICATION_THREAD"] else { return }
        ModemDeckPushCoordinator.handleNotificationResponse(["modemdeck_message": ["thread_key": thread]])
    }
    #endif

    func sceneDidBecomeActive(_ scene: UIScene) {
        privacyShield?.removeFromSuperview()
        privacyShield = nil
        // Under the scene lifecycle UIKit calls this, not the app delegate's didBecomeActive.
        ModemDeckPushCoordinator.shared.applicationDidBecomeActive()
    }
}
