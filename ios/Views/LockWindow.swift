import SwiftUI

/// Shows the lock screen in a window of its own. A view inside the app's window would sit
/// underneath open sheets and document previews and leave them readable.
final class LockWindow {
    private var window: UIWindow?

    func show(lockManager: LockManager, onSignOut: @escaping () -> Void) {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        // A keyboard left open would otherwise stay above the lock screen.
        scene.windows.forEach { $0.endEditing(true) }

        let controller = UIHostingController(
            rootView: LockOverlayView(lockManager: lockManager, onSignOut: onSignOut).tint(Color("Primary"))
        )
        controller.view.backgroundColor = .clear
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.overrideUserInterfaceStyle = scene.windows.first?.overrideUserInterfaceStyle ?? .unspecified
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
    }

    func hide() {
        guard let window else { return }
        let scene = window.windowScene
        window.isHidden = true
        self.window = nil
        scene?.windows.first { !$0.isHidden }?.makeKey()
    }
}
