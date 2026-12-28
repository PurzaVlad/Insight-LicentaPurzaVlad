import SwiftUI
import UIKit
import LocalAuthentication

class LockManager: ObservableObject {
    @Published var isLocked = false {
        didSet {
            guard isLocked != oldValue else { return }
            if isLocked {
                lockWindow.show(lockManager: self) { [weak self] in self?.onSignOut?() }
            } else {
                lockWindow.hide()
            }
        }
    }
    @Published var isUnlocking = false
    @Published var showingPasscodeEntry = false
    @Published var passcodeEntry = ""
    @Published var unlockErrorMessage = ""
    @AppStorage("useFaceID") var useFaceID = false

    /// What "Use a different account" on the lock screen does.
    var onSignOut: (() -> Void)?
    /// False while the launch screen or the first-run flow is up: they do their own locking.
    var locksOnReturn: () -> Bool = { false }

    // Not wall-clock time: changing the date in Settings must not skip the lock.
    private var backgroundedAt: ContinuousClock.Instant?
    private let lockWindow = LockWindow()
    private var observers: [NSObjectProtocol] = []
    private var userID: String = ""

    init() {
        // App notifications instead of SwiftUI's scenePhase, which does not reach the main screen
        // while a document or a sheet covers it.
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.backgroundedAt = .now
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.coverAfterAbsence()
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.promptsWhenActive else { return }
                self.promptsWhenActive = false
                self.promptForUnlock()
            }
        ]
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private static let lockDelay: Duration = .seconds(300)
    private var promptsWhenActive = false

    /// Covers the app before it is visible again. Face ID can only be asked for once it is active.
    private func coverAfterAbsence() {
        guard !isLocked, locksOnReturn(), requiresUnlock,
              let backgroundedAt, backgroundedAt.duration(to: .now) >= Self.lockDelay else { return }
        isLocked = true
        promptsWhenActive = true
    }

    func configure(userID: String) {
        self.userID = userID
        KeychainService.currentUserID = userID
    }

    // MARK: - Passcode Brute-Force Protection
    private static let maxPasscodeAttempts = 5
    private static let failedAttemptsKey = "passcodeFailedAttempts"

    private var failedAttempts: Int {
        get { UserDefaults.standard.integer(forKey: LockManager.failedAttemptsKey) }
        set { UserDefaults.standard.set(newValue, forKey: LockManager.failedAttemptsKey) }
    }

    /// Guests have no account to sign in to again, so they wait instead of being signed out.
    private var isGuest: Bool { userID.isEmpty }
    private static let guestLockoutKey = "passcodeLockedUntil"
    private static let guestLockoutSeconds: TimeInterval = 300

    private func recordFailedAttempt() {
        failedAttempts += 1
        guard failedAttempts >= LockManager.maxPasscodeAttempts else { return }
        if isGuest {
            UserDefaults.standard.set(Date().addingTimeInterval(Self.guestLockoutSeconds), forKey: Self.guestLockoutKey)
            failedAttempts = 0
        } else {
            lockoutUser()
        }
    }

    private var remainingLockout: TimeInterval {
        guard isGuest, let end = UserDefaults.standard.object(forKey: Self.guestLockoutKey) as? Date else { return 0 }
        // Setting the clock back must not extend the wait, only a full one can remain.
        return min(Self.guestLockoutSeconds, max(0, end.timeIntervalSinceNow))
    }

    private func resetFailedAttempts() {
        failedAttempts = 0
    }

    /// Called after too many wrong passcodes: wipes the passcode and signs the user out.
    /// The user must re-authenticate via Firebase to regain access.
    private func lockoutUser() {
        _ = KeychainService.deletePasscode()
        UserDefaults.standard.set(false, forKey: "useFaceID")
        AuthService.shared.signOut()
        isLocked = false
        showingPasscodeEntry = false
        passcodeEntry = ""
        unlockErrorMessage = "Too many incorrect attempts. The app has been locked and you must sign in again."
        failedAttempts = 0
    }

    var requiresUnlock: Bool {
        useFaceID || KeychainService.passcodeExists()
    }

    /// Covers the app without asking for anything yet. Used while the launch screen is still up.
    func coverIfNeeded() {
        if requiresUnlock { isLocked = true }
    }

    /// Asks for Face ID or the passcode on a screen that is already covered.
    func promptForUnlock() {
        guard isLocked else { return }
        unlockErrorMessage = ""
        passcodeEntry = ""
        showingPasscodeEntry = !useFaceID && KeychainService.passcodeExists()
        if useFaceID { attemptFaceIDUnlock() }
    }

    /// Locks now, unless there is no passcode or Face ID to open it with again.
    func lockNow() {
        guard requiresUnlock else {
            isLocked = false
            return
        }
        // Only ask when going from unlocked to locked (prevents double Face ID).
        guard !isLocked else { return }
        isLocked = true
        promptForUnlock()
    }

    func attemptFaceIDUnlock() {
        guard useFaceID, !isUnlocking else { return }
        isUnlocking = true
        unlockErrorMessage = ""

        let context = LAContext()
        context.localizedCancelTitle = "Cancel"

        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error),
              context.biometryType == .faceID else {
            isUnlocking = false
            unlockErrorMessage = error?.localizedDescription ?? "Face ID is not available."
            showingPasscodeEntry = KeychainService.passcodeExists()
            return
        }

        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "Unlock Insight.") { success, authError in
            DispatchQueue.main.async {
                self.isUnlocking = false
                if success {
                    self.backgroundedAt = nil
                    self.isLocked = false
                    self.unlockErrorMessage = ""
                    self.passcodeEntry = ""
                } else {
                    self.unlockErrorMessage = authError?.localizedDescription ?? "Face ID failed. Try again or use passcode."
                    self.showingPasscodeEntry = KeychainService.passcodeExists()
                }
            }
        }
    }

    func validatePasscode() {
        guard KeychainService.passcodeExists() else {
            unlockErrorMessage = "No passcode set."
            passcodeEntry = ""
            return
        }
        let wait = remainingLockout
        guard wait <= 0 else {
            unlockErrorMessage = "Too many attempts. Try again in \(Int(ceil(wait / 60))) min."
            passcodeEntry = ""
            return
        }
        if KeychainService.verifyPasscode(passcodeEntry) {
            resetFailedAttempts()
            backgroundedAt = nil
            isLocked = false
            unlockErrorMessage = ""
            passcodeEntry = ""
        } else {
            recordFailedAttempt()
            let remaining = LockManager.maxPasscodeAttempts - failedAttempts
            if remainingLockout > 0 {
                unlockErrorMessage = "Too many attempts. Try again in 5 min."
            } else if isLocked, remaining > 0 {
                unlockErrorMessage = "Incorrect passcode. \(remaining) attempt\(remaining == 1 ? "" : "s") remaining."
            }
            passcodeEntry = ""
        }
    }
}
