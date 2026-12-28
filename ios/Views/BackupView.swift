import SwiftUI
import UniformTypeIdentifiers

/// Saves the whole library as one file, and brings it back.
struct BackupView: View {
    @EnvironmentObject private var documentManager: DocumentManager

    private enum Work: String {
        case backingUp = "Creating backup…"
        case opening = "Opening backup…"
        case restoring = "Restoring documents…"
    }

    @State private var work: Work?
    @State private var progress = 0.0
    @State private var message: (title: String, text: String)?

    @State private var usesPassword = true
    @State private var password = ""
    @State private var passwordAgain = ""

    @State private var finishedBackup: URL?
    @State private var showingMover = false

    @State private var showingImporter = false
    /// A copy of the chosen file, kept while its password is asked for.
    @State private var chosenBackup: URL?
    @State private var showingPasswordPrompt = false
    @State private var restorePassword = ""

    var body: some View {
        List {
            Section {
                Toggle("Protect with a Password", isOn: $usesPassword)
                    .tint(Color("Primary"))
                if usesPassword {
                    SecureField("Password", text: $password)
                        .textContentType(.newPassword)
                    SecureField("Repeat password", text: $passwordAgain)
                        .textContentType(.newPassword)
                }
                Button("Back Up Now") { backUp() }
                    .disabled(!canBackUp)
            } header: {
                Text("Back Up")
            } footer: {
                Text(backUpNote)
            }

            Section {
                Button("Choose Backup File…") { showingImporter = true }
                    .disabled(work != nil || documentManager.vaultUnavailableMessage != nil)
            } header: {
                Text("Restore")
            } footer: {
                Text("Adds the documents and folders from a backup. Documents already in Insight stay as they are.")
            }

            if let work {
                Section {
                    ProgressView(value: progress) { Text(work.rawValue) }
                        .tint(Color("Primary"))
                } footer: {
                    Text("Keep Insight open until this is done.")
                }
            }
        }
        .navigationTitle("Back Up & Restore")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(work != nil)
        .interactiveDismissDisabled(work != nil)
        .fileMover(isPresented: $showingMover, file: finishedBackup) { result in
            switch result {
            case .success:
                documentManager.lastBackupDate = Date()
                password = ""
                passwordAgain = ""
                message = ("Backup Saved", "Keep it somewhere other than this iPhone, for example in iCloud Drive.")
            case .failure(let error):
                message = ("Backup Not Saved", error.localizedDescription)
            }
            discardFinishedBackup()
        } onCancellation: {
            discardFinishedBackup()
        }
        // Attached to its own view: two file dialogs on one view cancel each other out.
        .background {
            Color.clear.fileImporter(isPresented: $showingImporter, allowedContentTypes: [.zip]) { result in
                switch result {
                case .success(let url): openChosen(url)
                case .failure(let error): message = ("Couldn't Open Backup", error.localizedDescription)
                }
            }
        }
        .alert("Backup Password", isPresented: $showingPasswordPrompt) {
            SecureField("Password", text: $restorePassword)
            Button("Restore") {
                guard let zip = chosenBackup else { return }
                let password = restorePassword
                run(.opening, failureTitle: "Restore Failed") { try await restore(zip, password: password) }
            }
            Button("Cancel", role: .cancel) { discardChosenBackup() }
        } message: {
            Text("Enter the password this backup was made with.")
        }
        .alert(
            message?.title ?? "",
            isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message?.text ?? "")
        }
    }

    // MARK: - Back up

    private var canBackUp: Bool {
        work == nil && documentManager.vaultUnavailableMessage == nil && !documentManager.documents.isEmpty
            && (!usesPassword || (!password.isEmpty && password == passwordAgain))
    }

    private var backUpNote: String {
        var lines: [String] = []
        if usesPassword {
            lines.append(!passwordAgain.isEmpty && password != passwordAgain
                ? "The passwords don't match."
                : "Without this password the backup can't be opened, not even by us. Keep it somewhere safe.")
        } else {
            lines.append("Anyone who gets this file can read your documents.")
        }
        lines.append("Includes documents, folders, tags and summaries. Chats are not included.")
        let unreadable = documentManager.unreadableDocumentCount
        if unreadable > 0 {
            lines.append("\(unreadable) document\(unreadable == 1 ? "" : "s") can't be read right now and won't be included.")
        }
        if let date = documentManager.lastBackupDate {
            lines.append("Last backup: \(date.formatted(date: .abbreviated, time: .shortened)).")
        } else {
            lines.append("Last backup: never.")
        }
        return lines.joined(separator: "\n")
    }

    private func backUp() {
        let documents = documentManager.documents
        let folders = documentManager.folders
        let password = usesPassword ? password : nil
        run(.backingUp, failureTitle: "Backup Failed") {
            finishedBackup = try await Task.detached {
                try LibraryBackup.create(documents: documents, folders: folders, password: password, progress: report)
            }.value
            showingMover = true
        }
    }

    private func discardFinishedBackup() {
        if let finishedBackup { LibraryBackup.removeWorkDirectory(finishedBackup.deletingLastPathComponent()) }
        finishedBackup = nil
    }

    // MARK: - Restore

    private func openChosen(_ url: URL) {
        run(.opening, failureTitle: "Couldn't Open Backup") {
            let copy = try await Task.detached { try Self.localCopy(of: url) }.value
            chosenBackup = copy
            if LibraryBackup.needsPassword(copy) {
                restorePassword = ""
                showingPasswordPrompt = true
            } else {
                try await restore(copy, password: nil)
            }
        }
    }

    /// Access to a picked file ends with this call, and one in iCloud Drive may still have to download.
    nonisolated private static func localCopy(of url: URL) throws -> URL {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        let destination = try LibraryBackup.makeWorkDirectory().appendingPathComponent("chosen.zip")
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readable in
            do { try FileManager.default.copyItem(at: readable, to: destination) } catch { copyError = error }
        }
        if let error = coordinationError ?? copyError {
            LibraryBackup.removeWorkDirectory(destination.deletingLastPathComponent())
            throw error
        }
        return destination
    }

    @MainActor
    private func restore(_ zip: URL, password: String?) async throws {
        defer { discardChosenBackup() }
        let backup = try await Task.detached {
            try LibraryBackup.open(zip, password: password, progress: report)
        }.value
        defer { backup.close() }
        work = .restoring
        progress = 0
        let before = documentManager.documents.count
        do {
            let result = try await documentManager.restore(backup) { progress = $0 }
            message = (result.unreadable == 0 ? "Restore Complete" : "Restore Incomplete", Self.summary(result))
        } catch {
            let result = LibraryBackup.RestoreResult(added: documentManager.documents.count - before)
            message = ("Restore Stopped", "\(error.localizedDescription)\n\(Self.summary(result))")
        }
    }

    private static func summary(_ result: LibraryBackup.RestoreResult) -> String {
        func count(_ number: Int) -> String { "\(number) document\(number == 1 ? " was" : "s were")" }
        var text = "\(count(result.added)) added."
        if result.alreadyHere > 0 { text += "\n\(count(result.alreadyHere)) already in Insight." }
        if result.unreadable > 0 { text += "\n\(count(result.unreadable)) damaged in the backup and couldn't be restored." }
        return text
    }

    private func discardChosenBackup() {
        if let chosenBackup { LibraryBackup.removeWorkDirectory(chosenBackup.deletingLastPathComponent()) }
        chosenBackup = nil
    }

    // MARK: - Progress

    nonisolated private func report(_ value: Double) {
        DispatchQueue.main.async { progress = value }
    }

    private func run(_ kind: Work, failureTitle: String, _ body: @escaping @MainActor () async throws -> Void) {
        work = kind
        progress = 0
        // The documents can't be read any more once the screen locks.
        UIApplication.shared.isIdleTimerDisabled = true
        Task { @MainActor in
            do { try await body() } catch {
                AppLogger.documents.error("\(failureTitle): \(error.localizedDescription)")
                message = (failureTitle, error.localizedDescription)
            }
            work = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}
