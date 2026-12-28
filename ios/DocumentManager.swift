import Foundation
import UIKit
import OSLog

class DocumentManager: ObservableObject {
    // Constants
    static let summaryUnavailableMessage = "Not available as source file is still available."
    static let ocrUnavailableWhileSourceExistsMessage = "No OCR because source file is still available."
    private var maxOCRChars: Int { AppConstants.Limits.maxOCRChars }

    // Services (injected for testability)
    private let persistenceService: PersistenceService
    private let fileStorageService: FileStorageService
    private let fileProcessingService: FileProcessingService
    private let ocrService: OCRService
    private let aiService: AIService
    private let validationService: ValidationService

    // Published state
    @Published var documents: [Document] = []
    @Published var folders: [DocumentFolder] = []
    @Published var prefersGridLayout: Bool = false
    @Published private(set) var lastAccessedMap: [UUID: Date] = [:]
    @Published private(set) var vaultUnavailableMessage: String?
    @Published var pendingSuggestions: [FolderSuggestion] = []
    /// Something the user needs to know about saving or importing. Shown as an alert.
    @Published var storageErrorMessage: String?
    /// Changes with the signed-in user, so views can drop what they hold for the previous one.
    @Published private(set) var sessionId = UUID()

    // Private state
    static let guestUserID = "guest"
    private var isImportingSharedInbox = false
    private var tagRequestsInFlight: Set<UUID> = []
    private var keywordRequestsInFlight: Set<UUID> = []

    init(
        persistenceService: PersistenceService = .shared,
        fileStorageService: FileStorageService = .shared,
        fileProcessingService: FileProcessingService = .shared,
        ocrService: OCRService = .shared,
        aiService: AIService = .shared,
        validationService: ValidationService = .shared
    ) {
        self.persistenceService = persistenceService
        self.fileStorageService = fileStorageService
        self.fileProcessingService = fileProcessingService
        self.ocrService = ocrService
        self.aiService = aiService
        self.validationService = validationService

        // Data loading deferred to configureForUser(_:), called by TabContainerView on sign-in
    }

    func configureForUser(_ userID: String) {
        persistenceService.configure(userID: userID)
        fileStorageService.configure(userID: userID)
        fileStorageService.applyCurrentSecurityProfile()
        pendingSuggestions = []
        sessionId = UUID()
        loadDocuments()
        lastAccessedMap = loadLastAccessedMap()
        importSharedInboxIfNeeded()
        refreshOutdatedTextIfNeeded()
    }

    /// The keychain is unreadable while the phone is locked, so a failed load is worth another try.
    func retryLoadIfUnavailable() {
        guard vaultUnavailableMessage != nil else { return }
        configureForUser(persistenceService.userID)
    }

    func clearForSignOut() {
        // Purge the shared inbox so the next user who signs in on this device
        // does not inherit the previous user's pending shared files.
        if let inboxURL = sharedInboxURL(createIfMissing: false) {
            try? FileManager.default.removeItem(at: inboxURL)
        }
        documents = []
        folders = []
        prefersGridLayout = false
        lastAccessedMap = [:]
        vaultUnavailableMessage = nil
        pendingSuggestions = []
        sessionId = UUID()
        fileStorageService.clearAllCaches()
    }

    /// Moves the guest library into a signed-in account, next to whatever that account already holds.
    /// The guest copy is only removed once everything has been written to the account.
    func transferGuestData(toUserID newUID: String) {
        do {
            persistenceService.configure(userID: Self.guestUserID)
            let guest = try persistenceService.loadDocuments()
            let guestConversations = try persistenceService.loadConversations()
            try copyGuestFileBlobs(toUserID: newUID)

            persistenceService.configure(userID: newUID)
            let account = try persistenceService.loadDocuments()
            let accountIds = Set(account.documents.map(\.id))
            let accountFolderIds = Set(account.folders.map(\.id))
            try persistenceService.saveDocuments(
                account.documents + guest.documents.filter { !accountIds.contains($0.id) },
                folders: account.folders + guest.folders.filter { !accountFolderIds.contains($0.id) },
                prefersGridLayout: account.prefersGridLayout
            )
            if !guestConversations.isEmpty {
                let conversations = try persistenceService.loadConversations()
                let ids = Set(conversations.map(\.id))
                try persistenceService.saveConversations(
                    conversations + guestConversations.filter { !ids.contains($0.id) }
                )
            }
            removeGuestData(documentIds: guest.documents.map(\.id))
        } catch {
            AppLogger.documents.error("Guest transfer failed: \(error.localizedDescription)")
            storageErrorMessage = "Your guest documents couldn't be moved to this account. They are still available in guest mode."
        }
        configureForUser(newUID)
    }

    private func copyGuestFileBlobs(toUserID newUID: String) throws {
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let guestDir = base.appendingPathComponent("Insight/\(Self.guestUserID)/DocumentFiles", isDirectory: true)
        let newDir = base.appendingPathComponent("Insight/\(newUID)/DocumentFiles", isDirectory: true)
        guard fm.fileExists(atPath: guestDir.path) else { return }
        try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
        for item in try fm.contentsOfDirectory(at: guestDir, includingPropertiesForKeys: nil) {
            let destination = newDir.appendingPathComponent(item.lastPathComponent)
            if !fm.fileExists(atPath: destination.path) {
                try fm.copyItem(at: item, to: destination)
            }
        }
    }

    private func removeGuestData(documentIds: [UUID]) {
        persistenceService.configure(userID: Self.guestUserID)
        fileStorageService.configure(userID: Self.guestUserID)
        do {
            try persistenceService.saveIndex(documentIds: [], folders: [], prefersGridLayout: false)
            try persistenceService.saveConversations([])
            for id in documentIds {
                persistenceService.deleteDocumentFile(id: id)
                fileStorageService.deleteAllData(for: id)
            }
        } catch {
            AppLogger.documents.error("Failed to clear guest data after transfer: \(error.localizedDescription)")
        }
    }

    func importSharedInboxIfNeeded() {
        guard persistenceService.userID != "anonymous", vaultUnavailableMessage == nil else { return }
        guard !isImportingSharedInbox else { return }
        guard let inboxURL = sharedInboxURL(createIfMissing: true) else { return }

        isImportingSharedInbox = true
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }

            let fm = FileManager.default
            let urls: [URL]
            do {
                urls = try fm.contentsOfDirectory(
                    at: inboxURL,
                    includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                AppLogger.documents.error("Failed to list shared inbox: \(error.localizedDescription)")
                await MainActor.run { self.isImportingSharedInbox = false }
                return
            }

            let fileURLs = urls.filter { url in
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
                return values?.isDirectory != true
            }
            .sorted { a, b in
                let aDate = (try? a.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                let bDate = (try? b.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                return aDate < bDate
            }

            guard !fileURLs.isEmpty else {
                await MainActor.run { self.isImportingSharedInbox = false }
                return
            }

            var importedDocuments: [Document] = []
            var consumedURLs: [URL] = []
            var invalidURLs: [URL] = []
            var problems: [String] = []
            let userID = self.persistenceService.userID

            for url in fileURLs {
                // Validate file before processing
                do {
                    try ValidationService.shared.validateFile(url)
                } catch {
                    AppLogger.documents.warning("Skipping invalid file '\(url.lastPathComponent)': \(error.localizedDescription)")
                    invalidURLs.append(url)
                    problems.append("\(url.lastPathComponent): \(error.localizedDescription)")
                    continue
                }

                if let document = await self.processFile(at: url) {
                    importedDocuments.append(document)
                    consumedURLs.append(url)
                } else {
                    // Would fail again on every launch.
                    invalidURLs.append(url)
                    problems.append("\(url.lastPathComponent): the file could not be read")
                }
            }

            await MainActor.run {
                guard self.persistenceService.userID == userID else {
                    // Someone else signed in meanwhile; leave the files for the next pass.
                    self.isImportingSharedInbox = false
                    return
                }
                for (document, url) in zip(importedDocuments, consumedURLs) {
                    // Keep the shared file if it couldn't be stored.
                    guard self.addDocument(document) else { continue }
                    do { try fm.removeItem(at: url) } catch {
                        AppLogger.documents.warning("Failed to remove imported file \(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                // Also clean up invalid files
                for url in invalidURLs {
                    do { try fm.removeItem(at: url) } catch {
                        AppLogger.documents.warning("Failed to remove invalid file \(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                if !problems.isEmpty {
                    self.storageErrorMessage = "Some shared files couldn't be imported.\n" + problems.joined(separator: "\n")
                }
                self.isImportingSharedInbox = false
            }
        }
    }


    func updateLastAccessed(id: UUID) {
        lastAccessedMap[id] = Date()
        saveLastAccessedMap()
    }

    func lastAccessedDate(for id: UUID, fallback: Date) -> Date {
        lastAccessedMap[id] ?? fallback
    }

    private func loadLastAccessedMap() -> [UUID: Date] {
        do {
            return try persistenceService.loadLastAccessedMap()
        } catch {
            AppLogger.documents.error("Failed to load last accessed map: \(error.localizedDescription)")
            return [:]
        }
    }

    private func saveLastAccessedMap() {
        do {
            try persistenceService.saveLastAccessedMap(lastAccessedMap)
        } catch {
            AppLogger.documents.error("Failed to save last accessed map: \(error.localizedDescription)")
        }
    }

    func setPrefersGridLayout(_ value: Bool) {
        guard prefersGridLayout != value else { return }
        prefersGridLayout = value
        saveIndex()
    }

    enum FolderDeleteMode {
        case deleteAllItems
        case moveItemsToParent
    }

    private func sharedInboxURL(createIfMissing: Bool) -> URL? {
        return persistenceService.getSharedInboxURL(createIfMissing: createIfMissing)
    }

    // 1 = source is deleted/unavailable (or no source); 0 = source still exists.
    func sourceAvailabilityFlag(for document: Document) -> Int {
        if let sourceId = document.sourceDocumentId, getDocument(by: sourceId) != nil {
            return 0
        }
        return 1
    }

    func isConversationEligible(_ document: Document) -> Bool {
        sourceAvailabilityFlag(for: document) == 1
    }

    func conversationEligibleDocuments() -> [Document] {
        documents.filter { isConversationEligible($0) }
    }
    
    // MARK: - Document Management
    
    /// Returns false, and tells the user, if the document could not be stored.
    @discardableResult
    func addDocument(_ document: Document) -> Bool {
        guard vaultUnavailableMessage == nil else {
            storageErrorMessage = vaultUnavailableMessage
            return false
        }
        AppLogger.documents.info("Adding document '\(document.title)' (\(document.type.rawValue))")
        var updated = Self.withInferredMetadataIfNeeded(document)

        // Replace placeholder summary
        if updated.summary == Self.summaryUnavailableMessage {
            updated = updated.with(summary: "Processing summary...")
        }

        // Truncate content if needed
        if shouldAutoOCR(for: updated.type) && updated.content.count > maxOCRChars {
            let truncated = String(updated.content.prefix(maxOCRChars))
            updated = updated.with(content: truncated).with(ocrPages: buildPseudoOCRPages(from: truncated))
        }

        // Build pseudo-OCR pages if needed
        if updated.ocrPages == nil && shouldAutoOCR(for: updated.type) {
            if let pages = buildPseudoOCRPages(from: updated.content), !pages.isEmpty {
                updated = updated.with(ocrPages: pages)
            }
        }

        // Assign sort order if needed
        if updated.sortOrder == 0 {
            let targetFolder = updated.folderId
            let maxOrder = documents
                .filter { $0.folderId == targetFolder }
                .map { $0.sortOrder }
                .max() ?? -1
            updated = updated.with(sortOrder: maxOrder + 1)
        }

        // Save binary data to disk via FileStorageService
        do {
            try fileStorageService.saveFileData(
                imageData: updated.imageData,
                pdfData: updated.pdfData,
                originalFileData: updated.originalFileData,
                for: updated.id
            )
            try persistenceService.saveDocument(updated.withoutFileData())
        } catch {
            AppLogger.documents.error("Failed to save document: \(error.localizedDescription)")
            fileStorageService.deleteAllData(for: updated.id)
            persistenceService.deleteDocumentFile(id: updated.id)
            storageErrorMessage = "\"\(updated.title)\" couldn't be saved. Check that your iPhone has free storage and try again."
            return false
        }

        // Strip binary data from in-memory document (data lives on disk)
        updated = updated.withoutFileData()

        documents.append(updated)
        AppLogger.documents.info("Document array now has \(self.documents.count) items")
        saveIndex()
        AppLogger.documents.info("Document saved successfully")

        generateKeywords(for: updated)
        generateTags(for: updated)
        generateSummary(for: updated)
        return true
    }

    func deleteDocument(_ document: Document) {
        documents.removeAll { $0.id == document.id }
        fileStorageService.deleteAllArtifacts(for: document.id)
        persistenceService.deleteDocumentFile(id: document.id)
        RetrievalLogger.shared.removeEntries(referencing: document.id)
        saveIndex()
        // handleSourceDeletion may update derived docs — those save individually via saveDocumentOnly
        handleSourceDeletion(sourceId: document.id)
    }

    func updateSummary(for documentId: UUID, to newSummary: String) {
        guard let idx = documents.firstIndex(where: { $0.id == documentId }) else { return }
        let updated = documents[idx].with(summary: newSummary)
        documents[idx] = updated
        saveDocumentOnly(updated)
        if updated.tags.isEmpty {
            generateTags(for: updated)
        }
        if updated.keywordsResume.isEmpty {
            generateKeywords(for: updated)
        }
    }

    func updateContent(for documentId: UUID, to newContent: String) {
        guard let idx = documents.firstIndex(where: { $0.id == documentId }) else { return }
        documents[idx] = documents[idx].with(content: newContent)
        saveDocumentOnly(documents[idx])
    }

    func updateTags(for documentId: UUID, to newTags: [String]) {
        guard let idx = documents.firstIndex(where: { $0.id == documentId }) else { return }
        documents[idx] = documents[idx].with(tags: newTags)
        saveDocumentOnly(documents[idx])
    }

    func updateKeywords(for documentId: UUID, to keywords: String) {
        guard let idx = documents.firstIndex(where: { $0.id == documentId }) else { return }
        documents[idx] = documents[idx].with(keywordsResume: keywords)
        saveDocumentOnly(documents[idx])
    }

    func updateOCRPages(for documentId: UUID, to newPages: [OCRPage]?) {
        guard let idx = documents.firstIndex(where: { $0.id == documentId }) else { return }
        documents[idx] = documents[idx].with(ocrPages: newPages)
        let updated = documents[idx]
        let chunkPages = updated.ocrChunks.compactMap(\.pageNumber)
        let minChunkPage = chunkPages.min()
        let maxChunkPage = chunkPages.max()
        print(
            "OCR update for doc \(updated.id): " +
            "ocrPages.count=\(updated.ocrPages?.count ?? 0), " +
            "ocrChunks.count=\(updated.ocrChunks.count), " +
            "chunkPageRange=\(minChunkPage.map(String.init) ?? "nil")...\(maxChunkPage.map(String.init) ?? "nil")"
        )
        saveDocumentOnly(updated)
    }

    func updateSourceDocumentId(for documentId: UUID, to newSourceId: UUID?) {
        guard let idx = documents.firstIndex(where: { $0.id == documentId }) else { return }
        documents[idx] = documents[idx].with(sourceDocumentId: newSourceId)
        saveDocumentOnly(documents[idx])
    }

    func updateExpiration(for documentId: UUID, date: Date?, label: String?) {
        guard let idx = documents.firstIndex(where: { $0.id == documentId }) else { return }
        documents[idx] = documents[idx].with(expirationDate: date, expirationLabel: label)
        saveDocumentOnly(documents[idx])
    }

    func generateTags(for document: Document, force: Bool = false) {
        if !force && !document.tags.isEmpty { return }
        guard let edgeAI = EdgeAI.shared, tagRequestsInFlight.insert(document.id).inserted else { return }

        let prompt = aiService.buildTagPrompt(for: document)

        edgeAI.generate(prompt, resolver: { result in
            DispatchQueue.main.async {
                self.tagRequestsInFlight.remove(document.id)
                let raw = (result as? String ?? "")
                let finalTags = self.aiService.processTags(rawResponse: raw, document: document)
                self.updateTags(for: document.id, to: finalTags)
            }
        }, rejecter: { code, message, _ in
            AppLogger.ai.error("Tag generation failed - Code: \(code ?? "nil"), Message: \(message ?? "nil")")
            DispatchQueue.main.async { self.tagRequestsInFlight.remove(document.id) }
        })
    }

    func generateKeywords(for document: Document, force: Bool = false) {
        if !force && !document.keywordsResume.isEmpty && aiService.isValidKeyword(document.keywordsResume) { return }
        guard let edgeAI = EdgeAI.shared, keywordRequestsInFlight.insert(document.id).inserted else { return }

        let existingKeywords = Array(Set(
            documents
                .filter { $0.id != document.id && aiService.isValidKeyword($0.keywordsResume) }
                .map { $0.keywordsResume }
        )).sorted()

        let prompt = aiService.buildKeywordPrompt(for: document)

        edgeAI.generate(prompt, resolver: { result in
            DispatchQueue.main.async {
                self.keywordRequestsInFlight.remove(document.id)
                let raw = result as? String ?? ""
                var keyword = self.aiService.processKeyword(rawResponse: raw)
                AppLogger.ai.debug("Keyword raw='\(raw)' → processed='\(keyword)' for '\(document.title)'")
                if !keyword.isEmpty {
                    keyword = self.aiService.normalizeKeyword(keyword, against: existingKeywords)
                    self.updateKeywords(for: document.id, to: keyword)
                    self.suggestFolderForDocument(documentId: document.id, keyword: keyword)
                } else {
                    AppLogger.ai.warning("Keyword empty after processing for '\(document.title)' — raw was: '\(raw)'")
                }
            }
        }, rejecter: { code, message, _ in
            AppLogger.ai.error("Keyword generation failed - Code: \(code ?? "nil"), Message: \(message ?? "nil")")
            DispatchQueue.main.async { self.keywordRequestsInFlight.remove(document.id) }
        })
    }

    // MARK: - Folder Management

    func createFolder(name: String, parentId: UUID? = nil, description: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let maxOrder = folders
            .filter { $0.parentId == parentId }
            .map { $0.sortOrder }
            .max() ?? -1
        folders.append(DocumentFolder(name: trimmed, parentId: parentId, description: description, sortOrder: maxOrder + 1))
        saveIndex()
    }

    @discardableResult
    private func createFolderInternal(name: String, parentId: UUID?, description: String? = nil) -> DocumentFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxOrder = folders.filter { $0.parentId == parentId }.map { $0.sortOrder }.max() ?? -1
        let folder = DocumentFolder(name: trimmed, parentId: parentId, description: description, sortOrder: maxOrder + 1)
        folders.append(folder)
        return folder
    }

    func renameFolder(folderId: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = folders.firstIndex(where: { $0.id == folderId }) {
            let old = folders[idx]
            folders[idx] = DocumentFolder(id: old.id, name: trimmed, dateCreated: old.dateCreated, parentId: old.parentId, description: old.description, sortOrder: old.sortOrder)
            saveIndex()
        }
    }

    func deleteFolder(folderId: UUID, mode: FolderDeleteMode) {
        guard let folder = folders.first(where: { $0.id == folderId }) else { return }
        let parentId = folder.parentId

        switch mode {
        case .moveItemsToParent:
            // Move direct documents to parent.
            let docsToMove = documents(in: folderId)
            for d in docsToMove {
                moveDocument(documentId: d.id, toFolder: parentId)
            }

            // Move direct subfolders to parent.
            let children = folders(in: folderId)
            for child in children {
                moveFolder(folderId: child.id, toParent: parentId)
            }

            // Remove the folder itself.
            folders.removeAll { $0.id == folderId }
            normalizeFolderSortOrders(in: parentId)
            saveIndex()

        case .deleteAllItems:
            // Delete folder, all descendants, and all documents inside.
            let idsToDelete = descendantFolderIds(includingSelf: folderId)

            // Clean up file storage and persistent files for deleted documents
            for doc in documents where doc.folderId != nil && idsToDelete.contains(doc.folderId!) {
                fileStorageService.deleteAllArtifacts(for: doc.id)
                persistenceService.deleteDocumentFile(id: doc.id)
                RetrievalLogger.shared.removeEntries(referencing: doc.id)
            }

            documents.removeAll { doc in
                guard let fid = doc.folderId else { return false }
                return idsToDelete.contains(fid)
            }

            folders.removeAll { idsToDelete.contains($0.id) }
            normalizeFolderSortOrders(in: parentId)
            saveIndex()
        }
    }

    func folders(in parentId: UUID?) -> [DocumentFolder] {
        folders
            .filter { $0.parentId == parentId }
            .sorted { a, b in
                if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                return a.dateCreated < b.dateCreated
            }
    }

    func moveFolder(folderId: UUID, toParent parentId: UUID?) {
        guard let idx = folders.firstIndex(where: { $0.id == folderId }) else { return }
        let old = folders[idx]
        guard old.parentId != parentId else { return }

        // Prevent cycles (can't move into itself or its descendants).
        let descendants = descendantFolderIds(of: folderId)
        if let parentId, descendants.contains(parentId) || parentId == folderId {
            return
        }

        let maxOrder = folders
            .filter { $0.parentId == parentId && $0.id != old.id }
            .map { $0.sortOrder }
            .max() ?? -1

        folders[idx] = DocumentFolder(
            id: old.id,
            name: old.name,
            dateCreated: old.dateCreated,
            parentId: parentId,
            description: old.description,
            sortOrder: maxOrder + 1
        )

        normalizeFolderSortOrders(in: old.parentId)
        normalizeFolderSortOrders(in: parentId)
        saveIndex()
    }

    func descendantFolderIds(of folderId: UUID) -> Set<UUID> {
        var result = Set<UUID>()
        var stack: [UUID] = [folderId]
        while let current = stack.popLast() {
            let children = folders.filter { $0.parentId == current }.map { $0.id }
            for child in children {
                if result.insert(child).inserted {
                    stack.append(child)
                }
            }
        }
        return result
    }

    private func descendantFolderIds(includingSelf folderId: UUID) -> Set<UUID> {
        var ids = descendantFolderIds(of: folderId)
        ids.insert(folderId)
        return ids
    }

    private func normalizeFolderSortOrders(in parentId: UUID?) {
        let bucket = folders(in: parentId)
        for (i, f) in bucket.enumerated() {
            if let idx = folders.firstIndex(where: { $0.id == f.id }) {
                let old = folders[idx]
                if old.sortOrder != i {
                    folders[idx] = DocumentFolder(
                        id: old.id,
                        name: old.name,
                        dateCreated: old.dateCreated,
                        parentId: old.parentId,
                        description: old.description,
                        sortOrder: i
                    )
                }
            }
        }
    }

    func moveDocument(documentId: UUID, toFolder folderId: UUID?) {
        guard let idx = documents.firstIndex(where: { $0.id == documentId }) else { return }
        let old = documents[idx]

        let maxOrder = documents
            .filter { $0.folderId == folderId && $0.id != old.id }
            .map { $0.sortOrder }
            .max() ?? -1

        documents[idx] = old.with(folderId: folderId, sortOrder: maxOrder + 1)
        normalizeSortOrders(in: folderId)
        saveState()
    }

    func reorderDocuments(in folderId: UUID?, draggedId: UUID, targetId: UUID) {
        guard draggedId != targetId else { return }

        var bucket = documents
            .filter { $0.folderId == folderId }
            .sorted { $0.sortOrder < $1.sortOrder }

        guard let from = bucket.firstIndex(where: { $0.id == draggedId }),
              let to = bucket.firstIndex(where: { $0.id == targetId }) else { return }

        let moved = bucket.remove(at: from)
        bucket.insert(moved, at: to)

        // Write back sequential sortOrder
        for (i, doc) in bucket.enumerated() {
            if let idx = documents.firstIndex(where: { $0.id == doc.id }) {
                documents[idx] = documents[idx].with(sortOrder: i)
            }
        }

        saveState()
    }

    func documents(in folderId: UUID?) -> [Document] {
        documents
            .filter { $0.folderId == folderId }
            .sorted { a, b in
                if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
                return a.dateCreated < b.dateCreated
            }
    }

    /// Total items in a folder: documents + subfolders.
    func itemCount(in folderId: UUID) -> Int {
        documents(in: folderId).count + folders(in: folderId).count
    }

    func folderName(for folderId: UUID?) -> String? {
        guard let folderId else { return nil }
        return folders.first(where: { $0.id == folderId })?.name
    }

    // MARK: - AI Folder Suggestions

    func suggestFolderForDocument(documentId: UUID, keyword: String) {
        guard !keyword.isEmpty else { return }
        guard let doc = getDocument(by: documentId) else { return }
        guard doc.folderId == nil else { return }

        let match = folders.first { $0.parentId == nil && $0.name.lowercased() == keyword.lowercased() }

        if let folder = match {
            let subfolders = self.folders(in: folder.id)
            if subfolders.isEmpty {
                pendingSuggestions.append(FolderSuggestion(kind: .moveToFolder(documentId: documentId, folderId: folder.id, folderPath: folder.name)))
            } else {
                guard let edgeAI = EdgeAI.shared else {
                    pendingSuggestions.append(FolderSuggestion(kind: .moveToFolder(documentId: documentId, folderId: folder.id, folderPath: folder.name)))
                    return
                }
                let prompt = aiService.buildSubfolderRoutingPrompt(document: doc, parentFolder: folder, subfolders: subfolders)
                edgeAI.generate(prompt, resolver: { result in
                    DispatchQueue.main.async {
                        let raw = (result as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).first ?? ""
                        let matched = subfolders.first { $0.name.lowercased() == raw.lowercased() }
                        if let sub = matched {
                            self.pendingSuggestions.append(FolderSuggestion(kind: .moveToFolder(documentId: documentId, folderId: sub.id, folderPath: "\(folder.name) > \(sub.name)")))
                        } else {
                            self.pendingSuggestions.append(FolderSuggestion(kind: .moveToFolder(documentId: documentId, folderId: folder.id, folderPath: folder.name)))
                        }
                    }
                }, rejecter: { _, _, _ in })
            }
        } else {
            pendingSuggestions.append(FolderSuggestion(kind: .createFolderAndMove(documentId: documentId, name: keyword, parentId: nil)))
        }
    }

    func checkForSplitSuggestion(folderId: UUID) {
        let docs = documents(in: folderId)
        guard docs.count >= 10 else { return }
        guard let folder = folders.first(where: { $0.id == folderId }) else { return }
        let dismissedKey = "splitSuggestionDismissed_\(folderId.uuidString)"
        guard !UserDefaults.standard.bool(forKey: dismissedKey) else { return }
        let alreadyPending = pendingSuggestions.contains {
            if case .splitFolder(let sid, _) = $0.kind { return sid == folderId }
            return false
        }
        guard !alreadyPending else { return }
        guard let edgeAI = EdgeAI.shared else { return }
        let prompt = aiService.buildFolderSplitPrompt(folder: folder, documents: docs)
        edgeAI.generate(prompt, resolver: { result in
            DispatchQueue.main.async {
                let raw = result as? String ?? ""
                let jsonStr = raw.range(of: "{").flatMap { start in
                    raw.range(of: "}", options: .backwards).map { end in
                        String(raw[start.lowerBound..<end.upperBound])
                    }
                } ?? raw
                guard let data = jsonStr.data(using: .utf8),
                      let parsed = try? JSONDecoder().decode(FolderSplitJSON.self, from: data),
                      !parsed.subfolders.isEmpty else { return }
                var assigned = Set<UUID>()
                let proposed: [ProposedSubfolder] = parsed.subfolders.compactMap { entry in
                    let ids = entry.docs.compactMap { number -> UUID? in
                        guard docs.indices.contains(number - 1) else { return nil }
                        let id = docs[number - 1].id
                        return assigned.insert(id).inserted ? id : nil
                    }
                    return ids.isEmpty ? nil : ProposedSubfolder(name: entry.name, documentIds: ids)
                }
                guard !proposed.isEmpty else { return }
                self.pendingSuggestions.append(FolderSuggestion(kind: .splitFolder(folderId: folderId, proposed: proposed)))
            }
        }, rejecter: { _, _, _ in })
    }

    func executeSplit(_ proposal: [ProposedSubfolder], in folderId: UUID) {
        for sub in proposal {
            let newFolder = createFolderInternal(name: sub.name, parentId: folderId)
            for docId in sub.documentIds {
                moveDocument(documentId: docId, toFolder: newFolder.id)
            }
        }
        saveIndex()
        pendingSuggestions.removeAll {
            if case .splitFolder(let sid, _) = $0.kind { return sid == folderId }
            return false
        }
    }

    func acceptFolderSuggestion(_ suggestion: FolderSuggestion) {
        switch suggestion.kind {
        case .moveToFolder(let docId, let folderId, _):
            moveDocument(documentId: docId, toFolder: folderId)
            checkForSplitSuggestion(folderId: folderId)
        case .createFolderAndMove(let docId, let name, let parentId):
            // Several documents can suggest the same new folder.
            func existing() -> DocumentFolder? {
                folders.first { $0.parentId == parentId && $0.name.caseInsensitiveCompare(name) == .orderedSame }
            }
            if existing() == nil { createFolder(name: name, parentId: parentId) }
            if let folder = existing() {
                moveDocument(documentId: docId, toFolder: folder.id)
            }
        case .splitFolder:
            break
        }
        pendingSuggestions.removeAll { $0.id == suggestion.id }
    }

    func dismissFolderSuggestion(_ suggestion: FolderSuggestion) {
        if case .splitFolder(let folderId, _) = suggestion.kind {
            UserDefaults.standard.set(true, forKey: "splitSuggestionDismissed_\(folderId.uuidString)")
        }
        pendingSuggestions.removeAll { $0.id == suggestion.id }
    }

    private func normalizeSortOrders(in folderId: UUID?) {
        let bucket = documents(in: folderId)
        for (i, doc) in bucket.enumerated() {
            if let idx = documents.firstIndex(where: { $0.id == doc.id }), documents[idx].sortOrder != i {
                documents[idx] = documents[idx].with(sortOrder: i)
            }
        }
    }

    func getDocument(by id: UUID) -> Document? {
        return documents.first(where: { $0.id == id })
    }

    // MARK: - Lazy File Data Accessors

    func imageData(for documentId: UUID) -> [Data]? {
        return fileStorageService.loadImageData(for: documentId)
    }

    func pdfData(for documentId: UUID) -> Data? {
        return fileStorageService.loadPdfData(for: documentId)
    }

    func originalFileData(for documentId: UUID) -> Data? {
        return fileStorageService.loadOriginalFileData(for: documentId)
    }

    /// Common fallback chain: originalFileData → pdfData → imageData[0]
    func anyFileData(for documentId: UUID) -> Data? {
        return fileStorageService.loadAnyFileData(for: documentId)
    }

    /// Raise when text extraction improves, so documents imported earlier are read again.
    private static let textExtractionVersion = 2

    /// Early versions read only the first page of scanned PDFs and spreadsheets, and ran Word
    /// paragraphs together. Reads those files again, once, in the background.
    private func refreshOutdatedTextIfNeeded() {
        guard vaultUnavailableMessage == nil else { return }
        let userID = persistenceService.userID
        let key = "textExtractionVersion_\(userID)"
        guard UserDefaults.standard.integer(forKey: key) < Self.textExtractionVersion else { return }
        let candidates = documents.filter { [.docx, .pptx, .xlsx, .pdf].contains($0.type) }.map(\.id)

        Task.detached(priority: .utility) { [weak self] in
            for id in candidates {
                guard let self, await self.isCurrentUser(userID) else { return }
                await self.refreshContent(for: id, userID: userID)
            }
            UserDefaults.standard.set(Self.textExtractionVersion, forKey: key)
        }
    }

    @MainActor
    private func isCurrentUser(_ userID: String) -> Bool {
        persistenceService.userID == userID
    }

    private func refreshContent(for documentId: UUID, userID: String) async {
        guard let type = await MainActor.run(body: { getDocument(by: documentId)?.type }),
              let data = fileStorageService.loadOriginalFileData(for: documentId)
                ?? fileStorageService.loadPdfData(for: documentId)
        else { return }

        // The magic bytes tell .docx from an old binary .doc, which the reader can't handle better now.
        let isZip = data.starts(with: [0x50, 0x4B])
        guard isZip || type == .pdf else { return }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("refresh_\(documentId.uuidString).\(type.rawValue)")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
            let result = try await fileProcessingService.processFile(at: url)
            await MainActor.run {
                guard persistenceService.userID == userID,
                      let index = documents.firstIndex(where: { $0.id == documentId }) else { return }
                let old = documents[index]
                // Office files are read exactly, so the new text wins even when it is shorter: the old one
                // could carry leftover XML. Recognised text from a PDF is only replaced with more text.
                let isBetter = isZip
                    ? !result.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    : result.content.count >= old.content.count
                guard isBetter, result.content != old.content else { return }
                let updated = old.with(content: result.content).with(ocrPages: result.ocrPages)
                documents[index] = updated
                saveDocumentOnly(updated)
            }
        } catch {
            AppLogger.documents.error("Content refresh failed: \(error.localizedDescription)")
        }
    }

    func generateSummary(
        for document: Document,
        force: Bool = false,
        length: SummaryLength = .medium
    ) {
        if document.type == .zip { return }

        AppLogger.ai.info("Generating summary for '\(document.title)'")

        if force {
            updateSummary(for: document.id, to: "Processing summary...")
        }

        // Prompt is built lazily in SummaryCoordinator right before the EdgeAI call,
        // so keywordsResume is available even if keyword extraction finishes after queuing.
        NotificationCenter.default.post(
            name: AppConstants.Notifications.generateDocumentSummary,
            object: nil,
            userInfo: ["documentId": document.id.uuidString, "length": length.rawValue, "force": force]
        )
    }
    
    func getAllDocumentContent() -> String {
        AppLogger.documents.info("Getting all document content, document count: \(self.documents.count)")
        return aiService.getAllDocumentContent(from: documents)
    }

    func getDocumentSummaries() -> String {
        AppLogger.documents.info("Getting document summaries, document count: \(self.documents.count)")
        return aiService.getDocumentSummaries(from: documents)
    }

    func getSmartDocumentContext() -> String {
        AppLogger.documents.info("Getting smart document context, document count: \(self.documents.count)")
        return aiService.getSmartDocumentContext(from: documents)
    }
    
    // MARK: - File Processing

    func processFile(at url: URL) async -> Document? {
        AppLogger.documents.info("Processing file at \(url.lastPathComponent)")

        // Try to start accessing security scoped resource
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            // Use FileProcessingService to process the file
            let result = try await fileProcessingService.processFile(at: url)

            let docId = UUID()
            var content = result.content
            var ocrPages = result.ocrPages

            // Truncate if needed
            if content.count > AppConstants.Limits.maxOCRChars {
                content = String(content.prefix(AppConstants.Limits.maxOCRChars))
            }

            // Build pseudo-OCR pages if needed
            if ocrPages == nil && shouldAutoOCR(for: result.documentType) {
                ocrPages = buildPseudoOCRPages(from: content)
            }

            let detectedFlags = Array(SensitiveDataDetector.detect(in: content))
            let detectedExpiry = ExpiryExtractorService.shared.extract(from: content)

            let baseDocument = Document(
                id: docId,
                title: url.lastPathComponent,
                content: content,
                summary: "Processing...",
                ocrPages: ocrPages,
                category: .general,
                keywordsResume: "",
                tags: [],
                sourceDocumentId: nil,
                dateCreated: Date(),
                type: result.documentType,
                imageData: result.imageData,
                pdfData: result.pdfData,
                originalFileData: result.originalFileData,
                sensitiveFlags: detectedFlags,
                expirationDate: detectedExpiry?.date,
                expirationLabel: detectedExpiry?.label
            )

            AppLogger.documents.info("Document created: '\(baseDocument.title)' (\(baseDocument.type.rawValue), \(baseDocument.content.count) chars)")

            return baseDocument
        } catch {
            AppLogger.documents.error("Failed to process file: \(error.localizedDescription)")
            return nil
        }
    }
    
    // MARK: - OCR Helper Methods

    private func extractTextFromImageDetailed(url: URL) -> (text: String, pages: [OCRPage]?) {
        return ocrService.extractTextFromImage(at: url)
    }

    func buildVisionOCRPages(from data: Data, type: Document.DocumentType) -> [OCRPage]? {
        return ocrService.buildVisionOCRPages(from: data, type: type)
    }
    
    // MARK: - Persistence

    /// Full save: rewrites every document file + index. Use for bulk ops (migration, reorder, vault reset).
    private func saveState() {
        // Never write over a library that could not be read.
        guard vaultUnavailableMessage == nil else { return }
        do {
            try persistenceService.saveDocuments(documents, folders: folders, prefersGridLayout: prefersGridLayout)
            AppLogger.documents.info("Successfully saved \(self.documents.count) documents + \(self.folders.count) folders")
        } catch {
            AppLogger.documents.error("Failed to save documents: \(error.localizedDescription)")
        }
    }

    /// Saves a single document's encrypted file. No index update.
    private func saveDocumentOnly(_ doc: Document) {
        guard vaultUnavailableMessage == nil else { return }
        do {
            try persistenceService.saveDocument(doc)
        } catch {
            AppLogger.documents.error("Failed to save document '\(doc.title)': \(error.localizedDescription)")
        }
    }

    /// Saves only the index (document ordering + folders + layout preference). No per-doc writes.
    private func saveIndex() {
        guard vaultUnavailableMessage == nil else { return }
        do {
            try persistenceService.saveIndex(documentIds: documents.map(\.id), folders: folders, prefersGridLayout: prefersGridLayout)
        } catch {
            AppLogger.documents.error("Failed to save index: \(error.localizedDescription)")
        }
    }
    
    private func loadDocuments() {
        fileStorageService.cleanupShareTempFiles()
        LibraryBackup.removeLeftovers()
        vaultUnavailableMessage = nil
        do {
            let loaded = try persistenceService.loadDocuments()
            let backfilled = loaded.documents.map { Self.withBackfilledMetadata($0) }

            // Migrate inline binary data to FileStorageService
            var needsResave = false
            let migrated = backfilled.map { doc -> Document in
                let hasInlineData = doc.imageData != nil || doc.pdfData != nil || doc.originalFileData != nil
                if hasInlineData {
                    do {
                        try fileStorageService.saveFileData(
                            imageData: doc.imageData,
                            pdfData: doc.pdfData,
                            originalFileData: doc.originalFileData,
                            for: doc.id
                        )
                        AppLogger.documents.info("Migrated file data for '\(doc.title)' to disk")
                    } catch {
                        AppLogger.documents.error("Failed to migrate file data for '\(doc.title)': \(error.localizedDescription)")
                    }
                    needsResave = true
                    return doc.withoutFileData()
                }
                return doc
            }

            self.documents = migrated
            self.folders = loaded.folders
            self.prefersGridLayout = loaded.prefersGridLayout

            backfillSortOrdersIfNeeded()
            backfillFolderSortOrdersIfNeeded()
            backfillSensitiveDataIfNeeded()

            AppLogger.documents.info("Successfully loaded \(self.documents.count) documents + \(self.folders.count) folders")

            // Re-save if migration occurred or metadata was backfilled
            let metadataChanged = zip(loaded.documents, backfilled).contains(where: { $0.keywordsResume != $1.keywordsResume || $0.category != $1.category })
            if needsResave || metadataChanged {
                saveState()
            }
        } catch {
            AppLogger.documents.error("Failed to load documents: \(error.localizedDescription)")
            self.documents = []
            self.folders = []
            self.prefersGridLayout = false
            self.vaultUnavailableMessage = "Your documents can't be opened right now. Nothing was deleted. Unlock your iPhone and reopen Insight."
        }
    }

    func resetLocalVault() {
        do {
            try persistenceService.resetLocalVault()
            documents.removeAll()
            folders.removeAll()
            prefersGridLayout = false
            lastAccessedMap = [:]
            fileStorageService.clearSensitiveStorage()
            RetrievalLogger.shared.clearLogs()
            vaultUnavailableMessage = nil
            saveState()
        } catch {
            AppLogger.documents.error("Failed to reset local vault: \(error.localizedDescription)")
        }
    }

    // MARK: - Backup

    /// Documents that can't be read right now and would be missing from a backup.
    var unreadableDocumentCount: Int { persistenceService.unreadableDocumentCount }

    private var lastBackupKey: String { "lastLibraryBackup_\(persistenceService.userID)" }

    var lastBackupDate: Date? {
        get { UserDefaults.standard.object(forKey: lastBackupKey) as? Date }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: lastBackupKey)
        }
    }

    /// Adds what the backup holds to the library. Nothing already here is changed or removed.
    @MainActor
    func restore(_ backup: LibraryBackup.Opened, progress: (Double) -> Void) async throws -> LibraryBackup.RestoreResult {
        guard vaultUnavailableMessage == nil else { throw BackupError.libraryUnavailable }
        let userID = persistenceService.userID

        let knownFolders = Set(folders.map(\.id))
        folders += backup.manifest.folders.filter { !knownFolders.contains($0.id) }
        // Whatever happens below, documents already stored must stay listed.
        defer { if persistenceService.userID == userID { saveIndex() } }

        let folderIds = Set(folders.map(\.id))
        var known = Set(documents.map(\.id))
        var result = LibraryBackup.RestoreResult()
        let ids = backup.manifest.documentIds
        for (index, id) in ids.enumerated() {
            guard known.insert(id).inserted else {
                result.alreadyHere += 1
                continue
            }
            let contents: LibraryBackup.Contents
            do {
                contents = try await Task.detached { try backup.contents(of: id) }.value
            } catch {
                // One damaged document must not cost the others.
                AppLogger.documents.error("Backup document \(id.uuidString) is unreadable: \(error.localizedDescription)")
                result.unreadable += 1
                continue
            }
            guard persistenceService.userID == userID else { throw BackupError.accountChanged }

            var document = contents.document
            if let folderId = document.folderId, !folderIds.contains(folderId) {
                document = document.with(folderId: nil, sortOrder: document.sortOrder)
            }
            do {
                try fileStorageService.saveFileData(
                    imageData: contents.images, pdfData: contents.pdf, originalFileData: contents.original, for: id
                )
                try persistenceService.saveDocument(document)
            } catch {
                fileStorageService.deleteAllData(for: id)
                persistenceService.deleteDocumentFile(id: id)
                throw error
            }
            documents.append(document)
            result.added += 1
            progress(Double(index + 1) / Double(ids.count))

            generateKeywords(for: document)
            generateTags(for: document)
            generateSummary(for: document)
        }
        return result
    }

    func applyCurrentSecurityProfile() {
        persistenceService.applyCurrentSecurityProfile()
        fileStorageService.applyCurrentSecurityProfile()
    }

    private func backfillSortOrdersIfNeeded() {
        // If everything is 0 (legacy), assign stable ordering within each folder bucket
        let hasAnyNonZero = documents.contains(where: { $0.sortOrder != 0 })
        if hasAnyNonZero { return }

        // Preserve current array order within each folder bucket
        let grouped = Dictionary(grouping: documents, by: { $0.folderId })
        for (folderId, bucket) in grouped {
            for (i, doc) in bucket.enumerated() {
                if let idx = documents.firstIndex(where: { $0.id == doc.id }) {
                    documents[idx] = documents[idx].with(sortOrder: i)
                }
            }
            normalizeSortOrders(in: folderId)
        }
    }

    private func backfillFolderSortOrdersIfNeeded() {
        // If everything is 0 (legacy), assign stable ordering within each parent bucket.
        let hasAnyNonZero = folders.contains(where: { $0.sortOrder != 0 })
        if hasAnyNonZero { return }

        let grouped = Dictionary(grouping: folders, by: { $0.parentId })
        for (parentId, bucket) in grouped {
            let stable = bucket.sorted { a, b in a.dateCreated < b.dateCreated }
            for (i, f) in stable.enumerated() {
                if let idx = folders.firstIndex(where: { $0.id == f.id }) {
                    let old = folders[idx]
                    folders[idx] = DocumentFolder(
                        id: old.id,
                        name: old.name,
                        dateCreated: old.dateCreated,
                        parentId: old.parentId,
                        description: old.description,
                        sortOrder: i
                    )
                }
            }
            normalizeFolderSortOrders(in: parentId)
        }
        saveIndex()   // only folder sort orders changed — no per-doc writes needed
    }
    
    private func backfillSensitiveDataIfNeeded() {
        let key = "sensitiveDataScanVersion"
        let currentVersion = 1
        guard UserDefaults.standard.integer(forKey: key) < currentVersion else { return }

        var changed = false
        for i in documents.indices {
            let doc = documents[i]
            let flags = Array(SensitiveDataDetector.detect(in: doc.content))
            if !flags.isEmpty {
                documents[i] = doc.with(sensitiveFlags: flags)
                changed = true
            }
        }
        UserDefaults.standard.set(currentVersion, forKey: key)
        if changed { saveState() }
    }

    // MARK: - Search and Query

    func searchDocuments(query: String) -> [Document] {
        let lowercaseQuery = query.lowercased()
        return documents.filter { document in
            document.title.lowercased().contains(lowercaseQuery) ||
            document.content.lowercased().contains(lowercaseQuery) ||
            document.summary.lowercased().contains(lowercaseQuery) ||
            document.category.rawValue.lowercased().contains(lowercaseQuery) ||
            document.keywordsResume.lowercased().contains(lowercaseQuery) ||
            document.tags.joined(separator: " ").lowercased().contains(lowercaseQuery)
        }
    }

    // MARK: - Auto Categorization + Keywords

    private static func withInferredMetadataIfNeeded(_ doc: Document) -> Document {
        // All documents use general category
        return doc
    }

    private static func withBackfilledMetadata(_ doc: Document) -> Document {
        withInferredMetadataIfNeeded(doc)
    }



    static func inferCategory(title: String, content: String, summary: String) -> Document.DocumentCategory {
        return .general
    }

    static func makeKeywordsResume(title: String, content: String, summary: String) -> String {
        return ""
    }


    private func shouldAutoOCR(for type: Document.DocumentType) -> Bool {
        switch type {
        case .pdf, .docx, .ppt, .pptx, .xls, .xlsx, .image, .text, .scanned:
            return true
        case .zip:
            return false
        }
    }

    private func buildPseudoOCRPages(from text: String) -> [OCRPage]? {
        let pages = ocrService.buildPseudoOCRPages(from: text)
        return pages.isEmpty ? nil : pages
    }

    private func handleSourceDeletion(sourceId: UUID) {
        let derived = documents.filter { $0.sourceDocumentId == sourceId }
        for doc in derived {
            if shouldAutoOCR(for: doc.type) && (doc.ocrPages == nil || doc.ocrPages?.isEmpty == true) {
                let trimmed = String(doc.content.prefix(maxOCRChars))
                let pages = buildPseudoOCRPages(from: trimmed)
                if let pages = pages, !pages.isEmpty {
                    updateOCRPages(for: doc.id, to: pages)
                }
            }
            updateSourceDocumentId(for: doc.id, to: nil)
            let updated = getDocument(by: doc.id) ?? doc
            if updated.tags.isEmpty {
                generateTags(for: updated)
            }
            if updated.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                updated.summary == "Processing..." ||
                updated.summary == "Processing summary..." ||
                updated.summary == Self.summaryUnavailableMessage {
                generateSummary(for: updated)
            }
        }
    }
}
