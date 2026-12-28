import SwiftUI

struct ModelConsentView: View {
    @AppStorage("hasSeenModelConsent") private var hasSeenModelConsent = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color(.systemGroupedBackground).ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer()

                VStack(spacing: 28) {
                    ZStack {
                        Circle()
                            .fill(Color("Primary").opacity(0.12))
                            .frame(width: 100, height: 100)
                        Image(systemName: "brain")
                            .font(.system(size: 44, weight: .medium))
                            .foregroundStyle(Color("Primary"))
                    }

                    VStack(spacing: 10) {
                        Text("On-Device AI")
                            .font(.title2)
                            .fontWeight(.bold)

                        Text("Insight analyzes your documents directly on your device — nothing is sent to the cloud. An AI model (about 1.2 GB) will be downloaded once and stored locally.")
                            .font(.body)
                            .foregroundStyle(Color.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }

                    HStack(spacing: 14) {
                        Image(systemName: "internaldrive")
                            .foregroundStyle(Color("Primary"))
                            .font(.system(size: 15, weight: .medium))
                        VStack(alignment: .leading, spacing: 6) {
                            Text("About 1.2 GB will be downloaded to your device")
                                .font(.subheadline)
                            Text("Wi-Fi recommended for first-time setup.")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 13)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color(.secondarySystemGroupedBackground))
                    )
                    .padding(.horizontal, 32)
                }

                Spacer()

                VStack(spacing: 14) {
                    Button {
                        grantConsent()
                    } label: {
                        Text("Download & Continue")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .primaryActionStyle()
                    .tint(Color("Primary"))
                    .controlSize(.large)
                    .padding(.horizontal)

                    Button {
                        declineConsent()
                    } label: {
                        Text("Not Now")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.bottom, 48)
                }
            }
        }
    }

    private func grantConsent() {
        ModelStatus.shared.requestDownload()
        withAnimation(.easeInOut(duration: 0.25)) {
            hasSeenModelConsent = true
        }
    }

    private func declineConsent() {
        UserDefaults.standard.set(true, forKey: "modelDownloadDeclined")
        NotificationCenter.default.post(name: NSNotification.Name("ModelDownloadDeclined"), object: nil)
        withAnimation(.easeInOut(duration: 0.25)) {
            hasSeenModelConsent = true
        }
    }
}

#Preview {
    ModelConsentView()
        .onAppear {
            UserDefaults.standard.removeObject(forKey: "hasSeenModelConsent")
        }
}
