import Foundation
import FirebaseAuth
import GoogleSignIn
import AuthenticationServices
import CryptoKit

final class AuthService: ObservableObject {
    static let shared = AuthService()

    @Published var isSignedIn: Bool = false
    @Published var currentUserEmail: String? = nil
    /// True after the first Firebase auth state callback fires (persisted user restored or confirmed absent)
    @Published var authStateLoaded: Bool = false
    @Published var isGuestMode: Bool = UserDefaults.standard.bool(forKey: "isGuestMode") {
        didSet { UserDefaults.standard.set(isGuestMode, forKey: "isGuestMode") }
    }
    /// Set to true when a guest signs in/up, so TabContainerView can offer a data-transfer dialog.
    @Published var pendingGuestTransfer: Bool = false

    private var authStateHandle: AuthStateDidChangeListenerHandle?

    private init() {
        authStateHandle = Auth.auth().addStateDidChangeListener { [weak self] _, user in
            DispatchQueue.main.async {
                self?.isSignedIn = user != nil
                self?.currentUserEmail = user?.email
                self?.authStateLoaded = true
                if user != nil { self?.isGuestMode = false }
            }
        }
    }

    deinit {
        if let handle = authStateHandle {
            Auth.auth().removeStateDidChangeListener(handle)
        }
    }

    var currentUserID: String? {
        Auth.auth().currentUser?.uid
    }

    /// The auth listener fires during `operation`, so the flag has to be up before it starts.
    private func offeringGuestTransfer(_ operation: () async throws -> Void) async throws {
        if isGuestMode { pendingGuestTransfer = true }
        do {
            try await operation()
        } catch {
            pendingGuestTransfer = false
            throw error
        }
    }

    func signIn(email: String, password: String) async throws {
        try await offeringGuestTransfer {
            try await Auth.auth().signIn(withEmail: email, password: password)
        }
    }

    func signUp(email: String, password: String) async throws {
        try await offeringGuestTransfer {
            try await Auth.auth().createUser(withEmail: email, password: password)
        }
    }

    func sendPasswordReset(email: String) async throws {
        try await Auth.auth().sendPasswordReset(withEmail: email)
    }

    func signInWithGoogle(presenting viewController: UIViewController) async throws {
        try await offeringGuestTransfer {
            try await Auth.auth().signIn(with: try await self.googleCredential(presenting: viewController))
        }
    }

    private func googleCredential(presenting viewController: UIViewController) async throws -> AuthCredential {
        let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: viewController)
        guard let idToken = result.user.idToken?.tokenString else {
            throw AuthServiceError.missingGoogleToken
        }
        return GoogleAuthProvider.credential(
            withIDToken: idToken,
            accessToken: result.user.accessToken.tokenString
        )
    }

    // MARK: - Sign in with Apple

    // Stored so the delegate isn't deallocated mid-flow
    private var appleSignInCoordinator: AppleSignInCoordinator?

    func signInWithApple(presenting anchor: ASPresentationAnchor) async throws {
        try await offeringGuestTransfer {
            try await Auth.auth().signIn(with: try await self.appleAuthorization(presenting: anchor).credential)
        }
    }

    private func appleAuthorization(presenting anchor: ASPresentationAnchor) async throws -> AppleAuthorization {
        let coordinator = AppleSignInCoordinator()
        appleSignInCoordinator = coordinator
        defer { appleSignInCoordinator = nil }
        return try await coordinator.signIn(anchor: anchor)
    }

    func signOut() {
        GIDSignIn.sharedInstance.signOut()
        isGuestMode = false
        pendingGuestTransfer = false
        do {
            try Auth.auth().signOut()
        } catch {
            // Firebase signOut failed (e.g. Keychain unavailable during lockout).
            // Manually clear published state so the lockout protection is not
            // bypassed — the app treats the user as signed out regardless.
            DispatchQueue.main.async {
                self.isSignedIn = false
                self.currentUserEmail = nil
            }
        }
    }

    func continueAsGuest() {
        isGuestMode = true
    }

    func exitGuestMode() {
        isGuestMode = false
    }

    var needsPasswordToDeleteAccount: Bool {
        Auth.auth().currentUser?.providerData.first?.providerID == EmailAuthProvider.id
    }

    /// Firebase only deletes accounts right after a sign-in, so this confirms who is asking first.
    /// Apple also requires the app's access to be revoked.
    @MainActor
    func deleteAccount(password: String, window: UIWindow) async throws {
        guard let user = Auth.auth().currentUser else {
            throw AuthServiceError.notSignedIn
        }
        switch user.providerData.first?.providerID {
        case "apple.com":
            let authorization = try await appleAuthorization(presenting: window)
            try await user.reauthenticate(with: authorization.credential)
            if let code = authorization.code {
                try await Auth.auth().revokeToken(withAuthorizationCode: code)
            }
        case "google.com":
            guard let controller = window.topViewController else { throw AuthServiceError.notSignedIn }
            try await user.reauthenticate(with: try await googleCredential(presenting: controller))
        default:
            let credential = EmailAuthProvider.credential(withEmail: user.email ?? "", password: password)
            try await user.reauthenticate(with: credential)
        }
        if await deleteServerRecords(of: user) {
            // The server removed the account as well; only the local session is left.
            try Auth.auth().signOut()
            return
        }
        do {
            try await user.delete()
        } catch let error as NSError where error.domain == AuthErrorDomain
            && [AuthErrorCode.userNotFound.rawValue, AuthErrorCode.userTokenExpired.rawValue].contains(error.code) {
            try Auth.auth().signOut()
        }
    }

    /// The conversion server keeps a monthly counter and the consent for outside services per account.
    /// Returns true when it confirms that those and the account itself are gone.
    private func deleteServerRecords(of user: User) async -> Bool {
        do {
            let token = try await user.getIDToken(forcingRefresh: true)
            var request = URLRequest(url: try ConversionConfig.load().baseURL.appendingPathComponent("user"))
            request.httpMethod = "DELETE"
            request.timeoutInterval = 30
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status != 200 { AppLogger.general.error("Server records not fully deleted: HTTP \(status)") }
            return status == 200
        } catch {
            AppLogger.general.error("Server records not deleted: \(error.localizedDescription)")
            return false
        }
    }

    func getIDToken() async throws -> String {
        guard let user = Auth.auth().currentUser else {
            throw AuthServiceError.notSignedIn
        }
        return try await user.getIDToken(forcingRefresh: false)
    }

    /// Forces a token refresh from Firebase, then calls completion.
    /// Use before retrying a request that failed with 401 (token may have expired).
    func forceTokenRefresh(completion: @escaping () -> Void) {
        guard let user = Auth.auth().currentUser else {
            completion()
            return
        }
        user.getIDTokenForcingRefresh(true) { _, _ in
            completion()
        }
    }

    /// Synchronous token fetch for use on background threads.
    func currentIDTokenSync() -> String {
        var result = ""
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            guard let user = Auth.auth().currentUser else {
                semaphore.signal()
                return
            }
            user.getIDTokenForcingRefresh(false) { token, _ in
                result = token ?? ""
                semaphore.signal()
            }
        }
        _ = semaphore.wait(timeout: .now() + 10)
        return result
    }
}

enum AuthServiceError: LocalizedError {
    case notSignedIn
    case missingGoogleToken
    case missingAppleToken
    case appleSignInCancelled

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "No user is currently signed in."
        case .missingGoogleToken: return "Google sign-in failed: missing token."
        case .missingAppleToken: return "Apple sign-in failed: missing token."
        case .appleSignInCancelled: return "Apple sign-in was cancelled."
        }
    }
}

extension UIWindow {
    /// The controller on top of any sheets, which is the only one that can present.
    var topViewController: UIViewController? {
        var top = rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

// MARK: - Apple Sign-In coordinator

private struct AppleAuthorization {
    let credential: OAuthCredential
    /// Needed to revoke access when the account is deleted.
    let code: String?
}

private final class AppleSignInCoordinator: NSObject,
    ASAuthorizationControllerDelegate,
    ASAuthorizationControllerPresentationContextProviding
{
    private var continuation: CheckedContinuation<AppleAuthorization, Error>?
    private var currentNonce: String?
    private weak var anchor: ASPresentationAnchor?

    func signIn(anchor: ASPresentationAnchor) async throws -> AppleAuthorization {
        self.anchor = anchor
        let nonce = randomNonceString()
        currentNonce = nonce

        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = [.fullName, .email]
        request.nonce = sha256(nonce)

        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        controller.performRequests()

        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    // MARK: ASAuthorizationControllerDelegate

    func authorizationController(controller: ASAuthorizationController,
                                 didCompleteWithAuthorization authorization: ASAuthorization) {
        guard let appleIDCredential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let identityToken = appleIDCredential.identityToken,
              let tokenString = String(data: identityToken, encoding: .utf8),
              let nonce = currentNonce else {
            continuation?.resume(throwing: AuthServiceError.missingAppleToken)
            continuation = nil
            return
        }
        let credential = OAuthProvider.appleCredential(
            withIDToken: tokenString,
            rawNonce: nonce,
            fullName: appleIDCredential.fullName
        )
        let code = appleIDCredential.authorizationCode.flatMap { String(data: $0, encoding: .utf8) }
        continuation?.resume(returning: AppleAuthorization(credential: credential, code: code))
        continuation = nil
    }

    func authorizationController(controller: ASAuthorizationController,
                                 didCompleteWithError error: Error) {
        let asError = error as? ASAuthorizationError
        if asError?.code == .canceled {
            continuation?.resume(throwing: AuthServiceError.appleSignInCancelled)
        } else {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    // MARK: ASAuthorizationControllerPresentationContextProviding

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        anchor ?? UIWindow()
    }

    // MARK: Nonce helpers

    private func randomNonceString(length: Int = 32) -> String {
        var result = ""
        var remaining = length
        let charset = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        while remaining > 0 {
            var bytes = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            bytes.forEach { byte in
                if remaining == 0 { return }
                if byte < charset.count {
                    result.append(charset[Int(byte)])
                    remaining -= 1
                }
            }
        }
        return result
    }

    private func sha256(_ input: String) -> String {
        let data = Data(input.utf8)
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }
}
