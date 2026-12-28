import SwiftUI

struct OnboardingContainerView: View {
    @EnvironmentObject private var authService: AuthService
    @EnvironmentObject private var lockManager: LockManager

    @AppStorage("hasSeenWelcome") private var hasSeenWelcome = false
    @AppStorage("hasSeenModelConsent") private var hasSeenModelConsent = false
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

    @AppStorage(AgeSignal.under13Key) private var isUnder13 = false

    var body: some View {
        ZStack {
            if !hasSeenWelcome {
                WelcomeView()
            } else if !hasSeenModelConsent {
                ModelConsentView()
            } else if !authService.isSignedIn && !authService.isGuestMode {
                if isUnder13 {
                    GuestOnlyView()
                        .environmentObject(authService)
                } else {
                    LoginView()
                        .environmentObject(authService)
                }
            } else if !authService.isGuestMode {
                BiometricSetupView {
                    if let uid = authService.currentUserID {
                        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding_\(uid)")
                    }
                    hasCompletedOnboarding = true
                }
                .environmentObject(lockManager)
                .environmentObject(authService)
            }
        }
        .tint(Color("Primary"))
    }
}

/// Under 13 there is no account, so no email or name is collected. Everything on the device still works.
private struct GuestOnlyView: View {
    @EnvironmentObject private var authService: AuthService

    var body: some View {
        VStack(spacing: 16) {
            Text("Use Insight without an account")
                .font(.title2.bold())
            Text("Accounts are for people aged 13 and over. Your documents stay on this device.")
                .foregroundStyle(.secondary)
            Button {
                authService.continueAsGuest()
            } label: {
                Text("Continue as Guest")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 8)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }
}

#Preview("Welcome step") {
    OnboardingContainerView()
        .environmentObject(AuthService.shared)
        .environmentObject(LockManager())
        .onAppear {
            UserDefaults.standard.removeObject(forKey: "hasSeenWelcome")
            UserDefaults.standard.removeObject(forKey: "hasCompletedOnboarding")
        }
}

#Preview("Login step") {
    OnboardingContainerView()
        .environmentObject(AuthService.shared)
        .environmentObject(LockManager())
        .onAppear {
            UserDefaults.standard.set(true, forKey: "hasSeenWelcome")
            UserDefaults.standard.removeObject(forKey: "hasCompletedOnboarding")
        }
}

#Preview("Biometric step") {
    OnboardingContainerView()
        .environmentObject(AuthService.shared)
        .environmentObject(LockManager())
        .onAppear {
            UserDefaults.standard.set(true, forKey: "hasSeenWelcome")
        }
}
