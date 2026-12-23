import UIKit
import React
import React_RCTAppDelegate
import ReactAppDependencyProvider

// The app uses the UIScene life cycle. An app built with the iOS 27 SDK that does not is refused at
// launch on iOS 27 ("UIScene life cycle is required for apps built with this SDK"): the process is
// killed about two seconds in, before React Native draws anything. So the app delegate only builds
// the React Native factory, and the scene delegate below owns the window, starts React Native in
// it, and carries the privacy overlay. The scene is declared in Info.plist under
// UIApplicationSceneManifest; the app has one window and does not support multiple scenes.
@main
class AppDelegate: UIResponder, UIApplicationDelegate {
  // Kept in step with the scene's window. React Native modules and pods still ask the app delegate
  // for `window`, and an app delegate without one sends them to nil.
  var window: UIWindow?

  var reactNativeDelegate: ReactNativeDelegate?
  var reactNativeFactory: RCTReactNativeFactory?

  // Handed to React Native when the scene connects, which is after this method returns.
  var launchOptions: [UIApplication.LaunchOptionsKey: Any]?

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    let delegate = ReactNativeDelegate()
    let factory = RCTReactNativeFactory(delegate: delegate)
    delegate.dependencyProvider = RCTAppDependencyProvider()

    reactNativeDelegate = delegate
    reactNativeFactory = factory
    self.launchOptions = launchOptions

    return true
  }
}

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  private var privacyOverlay: UIView?

  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard let windowScene = scene as? UIWindowScene else {
      return
    }
    guard let appDelegate = UIApplication.shared.delegate as? AppDelegate,
      let factory = appDelegate.reactNativeFactory
    else {
      // The factory is built in didFinishLaunching, which always runs before a scene connects. A
      // missing factory means the launch itself is broken, and a blank window would hide that.
      fatalError("HopDemo: the React Native factory was not built before the scene connected")
    }

    let window = UIWindow(windowScene: windowScene)
    self.window = window
    appDelegate.window = window

    factory.startReactNative(
      withModuleName: "HopDemo",
      in: window,
      launchOptions: appDelegate.launchOptions
    )
  }

  // With scenes, UIKit sends these to the scene delegate and stops calling the app delegate's
  // applicationWillResignActive, applicationDidEnterBackground and applicationDidBecomeActive. Left
  // on the app delegate, the overlay would never appear and the app switcher would show messages.
  func sceneWillResignActive(_ scene: UIScene) {
    showPrivacyOverlay()
  }

  func sceneDidEnterBackground(_ scene: UIScene) {
    showPrivacyOverlay()
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    hidePrivacyOverlay()
  }

  private func showPrivacyOverlay() {
    guard let window = window, privacyOverlay == nil else { return }
    let overlay = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
    overlay.frame = window.bounds
    overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    window.addSubview(overlay)
    privacyOverlay = overlay
  }

  private func hidePrivacyOverlay() {
    privacyOverlay?.removeFromSuperview()
    privacyOverlay = nil
  }
}

class ReactNativeDelegate: RCTDefaultReactNativeFactoryDelegate {
  override func sourceURL(for bridge: RCTBridge) -> URL? {
    self.bundleURL()
  }

  override func bundleURL() -> URL? {
#if DEBUG
    RCTBundleURLProvider.sharedSettings().jsBundleURL(forBundleRoot: "index")
#else
    Bundle.main.url(forResource: "main", withExtension: "jsbundle")
#endif
  }
}
