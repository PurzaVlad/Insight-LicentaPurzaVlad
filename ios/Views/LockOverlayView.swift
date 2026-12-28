import SwiftUI

struct LockOverlayView: View {
    @ObservedObject var lockManager: LockManager
    var onSignOut: (() -> Void)? = nil
    @FocusState private var isPasscodeFocused: Bool

    var body: some View {
        ZStack {
            Rectangle()
                // Not glass: this has to hide the documents behind it.
                .fill(.thickMaterial)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundColor(.primary)

                Text("Unlock Insight")
                    .font(.headline)

                if !lockManager.unlockErrorMessage.isEmpty {
                    Text(lockManager.unlockErrorMessage)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                if lockManager.showingPasscodeEntry {
                    SecureField("Enter 6-digit passcode", text: $lockManager.passcodeEntry)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .multilineTextAlignment(.center)
                        .focused($isPasscodeFocused)
                        .onAppear { isPasscodeFocused = true }
                        .onChange(of: lockManager.passcodeEntry) { newValue in
                            let filtered = String(newValue.filter { $0.isNumber }.prefix(6))
                            if filtered != newValue {
                                lockManager.passcodeEntry = filtered
                            }
                            if lockManager.passcodeEntry.count == 6 {
                                lockManager.validatePasscode()
                            }
                        }
                        .frame(maxWidth: 220)
                }

                HStack(spacing: 12) {
                    if lockManager.useFaceID {
                        Button(lockManager.isUnlocking ? "Checking..." : "Use Face ID") {
                            lockManager.attemptFaceIDUnlock()
                        }
                        .primaryActionStyle()
                        .disabled(lockManager.isUnlocking)
                    }

                    if KeychainService.passcodeExists() {
                        Button(lockManager.showingPasscodeEntry ? "Hide Passcode" : "Use Passcode") {
                            lockManager.showingPasscodeEntry.toggle()
                            lockManager.unlockErrorMessage = ""
                            lockManager.passcodeEntry = ""
                        }
                        .secondaryActionStyle()
                    }
                }

                if let signOut = onSignOut {
                    Button("Use a different account") {
                        signOut()
                    }
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .padding(.top, 8)
                }
            }
            .padding(24)
        }
    }
}
