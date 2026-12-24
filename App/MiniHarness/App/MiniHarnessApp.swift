import MiniAgentCore
import MiniRuntimeSPI
import MiniTerminalUI
import SwiftUI
import UIKit

@main
@MainActor
final class MiniHarnessAppDelegate: UIResponder, UIApplicationDelegate {
    private(set) var appContainer: AppContainer?
    private(set) var startupError: String?
    private(set) var isRunningTests: Bool = false

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        isRunningTests = runningTests

        if runningTests {
            appContainer = nil
            startupError = nil
        } else {
            do {
                let container = try AppContainer()
                appContainer = container
                startupError = nil
            } catch {
                appContainer = nil
                startupError = error.localizedDescription
            }
        }
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(
            name: "Default Configuration",
            sessionRole: connectingSceneSession.role
        )
        config.delegateClass = MiniHarnessSceneDelegate.self
        return config
    }

    func applicationWillTerminate(_ application: UIApplication) {
        guard let container = appContainer else { return }
        Task {
            await container.platformCoordinator.handleAppWillTerminate()
            await container.shutdown()
        }
    }
}

@MainActor
final class MiniHarnessSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var enteredBackground = false
    private var needsActivationResume = false

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let appDelegate = UIApplication.shared.delegate as? MiniHarnessAppDelegate

        let window = UIWindow(windowScene: windowScene)
        if let container = appDelegate?.appContainer {
            #if DEBUG
            let debugPort: UInt16? = 17654
            #else
            let debugPort: UInt16? = nil
            #endif
            window.rootViewController = RootTabBarController(
                container: container,
                autoBootstrapOnAppear: true,
                debugRPCPort: debugPort
            )
        } else if appDelegate?.isRunningTests == true {
            window.rootViewController = UIHostingController(
                rootView: ContentUnavailableView(
                    "Test Host Active",
                    systemImage: "checkmark.seal",
                    description: Text("MiniHarness production services are bypassed while XCTest is active.")
                )
            )
        } else {
            let message = appDelegate?.startupError ?? "Unable to initialize MiniHarness storage and services."
            window.rootViewController = UIHostingController(
                rootView: ContentUnavailableView(
                    "Initialization Failed",
                    systemImage: "exclamationmark.triangle",
                    description: Text(message)
                )
            )
        }

        self.window = window
        window.makeKeyAndVisible()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        enteredBackground = true
        needsActivationResume = false
        guard let coordinator = (UIApplication.shared.delegate as? MiniHarnessAppDelegate)?
            .appContainer?.platformCoordinator else {
            return
        }
        Task {
            await coordinator.handleSceneDidEnterBackground()
        }
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        guard enteredBackground else { return }
        enteredBackground = false
        needsActivationResume = true
        guard let container = (UIApplication.shared.delegate as? MiniHarnessAppDelegate)?.appContainer else {
            return
        }
        let coordinator = container.platformCoordinator
        // Synchronously refresh iSH kernel Footprint Mode timestamp before any UI or terminal input
        // can wake a guest thread after a >2s background suspension.
        coordinator.refreshKernelMemoryStatusSynchronously()
        Task {
            await coordinator.handleSceneWillEnterForeground(deferRuntimeResumeUntilActivation: true)
        }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard needsActivationResume else { return }
        needsActivationResume = false
        guard let container = (UIApplication.shared.delegate as? MiniHarnessAppDelegate)?.appContainer else {
            return
        }
        let coordinator = container.platformCoordinator
        let mcpManager = container.mcpManager
        Task {
            await coordinator.handleSceneDidBecomeActive()
            await mcpManager.handleDidEnterForeground()
        }
    }
}
