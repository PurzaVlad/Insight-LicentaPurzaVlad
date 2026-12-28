import SwiftUI

/// Where the on-device AI model stands. The JS side owns the model and reports here.
final class ModelStatus: ObservableObject {
    static let shared = ModelStatus()

    enum Phase: Equatable {
        case off
        /// On mobile data or Low Data Mode, nothing this large starts by itself.
        case waitingForWiFi
        case downloading(Double)
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var phase: Phase = .off

    private init() {}

    /// Main thread only.
    func update(_ newPhase: Phase) {
        phase = newPhase
        // iOS suspends the download when the screen locks.
        if case .downloading = newPhase {
            UIApplication.shared.isIdleTimerDisabled = true
        } else {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /// Records consent and starts, or retries, the download.
    func requestDownload() {
        UserDefaults.standard.set(true, forKey: "modelDownloadConsented")
        UserDefaults.standard.removeObject(forKey: "modelDownloadDeclined")
        update(.loading)
        EdgeAI.shared?.sendEvent(withName: "ModelConsentGranted", body: [:])
    }

    /// Deletes the model file. Memory is given back when the app is next closed.
    func removeModel() {
        for key in ["modelDownloadConsented", "modelDownloadDeclined", "modelReady", "modelInstalled"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        do {
            let documents = try FileManager.default.url(
                for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false
            )
            let files = try FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)
            for file in files where file.lastPathComponent.contains(".gguf") {
                try FileManager.default.removeItem(at: file)
            }
        } catch {
            AppLogger.ai.error("Failed to delete the model: \(error.localizedDescription)")
        }
        update(.off)
    }
}

/// Says why AI answers aren't available yet and offers the way forward. Empty once the model is ready.
struct ModelStatusBanner: View {
    @ObservedObject private var status = ModelStatus.shared

    var body: some View {
        switch status.phase {
        case .ready:
            EmptyView()
        case .off:
            row(icon: "brain", text: "AI features need a one-time download (about 1.2 GB).", action: "Download")
        case .waitingForWiFi:
            row(icon: "wifi", text: "The AI model (about 1.2 GB) will download when you open Insight on Wi-Fi.", action: "Download Now")
        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 8) {
                Text("Downloading AI model… \(Int(progress * 100))%")
                    .font(.subheadline)
                    .monospacedDigit()
                ProgressView(value: progress)
                    .tint(Color("Primary"))
                Text("Keep Insight open until it finishes.")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            .accessibilityElement(children: .combine)
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("Starting the AI model…").font(.subheadline)
            }
        case .failed(let message):
            row(icon: "exclamationmark.triangle", text: message, action: "Try Again")
        }
    }

    private func row(icon: String, text: String, action: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(Color("Primary"))
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action) { status.requestDownload() }
                .font(.subheadline.weight(.semibold))
                .tint(Color("Primary"))
        }
    }
}
