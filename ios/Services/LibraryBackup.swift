import Foundation
import SSZipArchive

/// Reads and writes library backups: a plain ZIP with every file, plus what Insight knows about it.
///
///     backup.json            format, version, folders, document ids
///     Data/<id>/entry.json   the document (text, summary, tags, folder) and where its files are
///     Documents/...          the files themselves, in the user's folders, readable without Insight
///
/// File names inside a ZIP stay visible even when it has a password, so protected backups
/// keep their files under `Data/<id>/` instead.
enum LibraryBackup {
    static let formatName = "insight-library"
    static let currentVersion = 1

    struct Manifest: Codable {
        let format: String
        let version: Int
        let createdAt: Date
        let folders: [DocumentFolder]
        let documentIds: [UUID]
    }

    struct Entry: Codable {
        let document: Document
        let images: [String]
        let pdf: String?
        let original: String?
    }

    struct Contents {
        let document: Document
        let images: [Data]?
        let pdf: Data?
        let original: Data?
    }

    struct RestoreResult {
        var added = 0
        var alreadyHere = 0
        var unreadable = 0
    }

    typealias Progress = (Double) -> Void

    // MARK: - Create

    /// Returns a ZIP in a temporary folder of its own; the caller removes that folder.
    static func create(
        documents: [Document],
        folders: [DocumentFolder],
        password: String?,
        storage: FileStorageService = .shared,
        progress: @escaping Progress
    ) throws -> URL {
        let fm = FileManager.default
        let work = try makeWorkDirectory()
        do {
            let staging = work.appendingPathComponent("staging", isDirectory: true)
            var usedPaths: Set<String> = []
            var totalBytes: Int64 = 0

            for document in documents {
                let data = "Data/\(document.id.uuidString)"
                try fm.createDirectory(at: staging.appendingPathComponent(data), withIntermediateDirectories: true)
                let files = try storage.storedFiles(for: document.id)
                let folder = password == nil
                    ? (["Documents"] + zipFolderPathComponents(for: document.folderId, folders: folders).map(safeName)).joined(separator: "/")
                    : data
                let title = splitDisplayTitle(document.title)
                let base = password == nil ? safeName(title.base) : "file"

                /// Copies are clones on APFS, so staging takes almost no extra space.
                func add(_ source: URL, ext: String) throws -> String {
                    var path = "\(folder)/\(base).\(ext)"
                    var number = 2
                    while !usedPaths.insert(path.lowercased()).inserted {
                        path = "\(folder)/\(base) \(number).\(ext)"
                        number += 1
                    }
                    let destination = staging.appendingPathComponent(path)
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: source, to: destination)
                    totalBytes += Int64(try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                    return path
                }

                let originalExt = title.ext.isEmpty ? fileExtension(for: document.type) : safeName(title.ext)
                let original = try files.original.map { try add($0, ext: originalExt) }
                let pdf: String?
                if let source = files.pdf {
                    let sameAsOriginal = files.original.map { fm.contentsEqual(atPath: $0.path, andPath: source.path) } ?? false
                    pdf = sameAsOriginal ? original : try add(source, ext: "pdf")
                } else {
                    pdf = nil
                }
                let images = try files.images.map { source -> String in
                    if let kept = files.original, fm.contentsEqual(atPath: kept.path, andPath: source.path), let original {
                        return original
                    }
                    return try add(source, ext: try imageExtension(of: source))
                }

                if original == nil, pdf == nil, images.isEmpty, password == nil, !document.content.isEmpty {
                    // Only for people opening the ZIP: Insight restores the text from entry.json.
                    let text = work.appendingPathComponent("text.txt")
                    try Data(document.content.utf8).write(to: text)
                    _ = try add(text, ext: "txt")
                }

                let entry = Entry(document: document, images: images, pdf: pdf, original: original)
                try JSONEncoder().encode(entry).write(to: staging.appendingPathComponent("\(data)/entry.json"))
            }

            let manifest = Manifest(
                format: formatName, version: currentVersion, createdAt: Date(),
                folders: folders, documentIds: documents.map(\.id)
            )
            try JSONEncoder().encode(manifest).write(to: staging.appendingPathComponent("backup.json"))
            try requireFreeSpace(totalBytes, at: work)

            let zip = work.appendingPathComponent("Insight Backup \(zipShortDateString()).zip")
            let created = SSZipArchive.createZipFile(
                atPath: zip.path, withContentsOfDirectory: staging.path, keepParentDirectory: false,
                compressionLevel: -1, password: password, aes: password != nil,
                progressHandler: { done, total in progress(total == 0 ? 0 : Double(done) / Double(total)) }
            )
            guard created else { throw BackupError.couldNotWrite }
            try fm.removeItem(at: staging)
            return zip
        } catch {
            removeWorkDirectory(work)
            throw error
        }
    }

    // MARK: - Open

    /// An unpacked backup. Call `close()` when done with it.
    struct Opened {
        let manifest: Manifest
        fileprivate let root: URL

        func contents(of id: UUID) throws -> Contents {
            let entry = try JSONDecoder().decode(
                Entry.self, from: Data(contentsOf: file("Data/\(id.uuidString)/entry.json"))
            )
            guard entry.document.id == id else { throw BackupError.damaged }
            let images = try entry.images.map { try Data(contentsOf: file($0)) }
            return Contents(
                document: entry.document,
                images: images.isEmpty ? nil : images,
                pdf: try entry.pdf.map { try Data(contentsOf: file($0)) },
                original: try entry.original.map { try Data(contentsOf: file($0)) }
            )
        }

        /// The paths come from the file, so they must not lead outside the unpacked folder.
        private func file(_ path: String) throws -> URL {
            let base = root.resolvingSymlinksInPath().path + "/"
            let url = root.appendingPathComponent(path).resolvingSymlinksInPath()
            guard url.path.hasPrefix(base) else { throw BackupError.damaged }
            return url
        }

        func close() {
            LibraryBackup.removeWorkDirectory(root.deletingLastPathComponent())
        }
    }

    static func needsPassword(_ zip: URL) -> Bool {
        SSZipArchive.isFilePasswordProtected(atPath: zip.path)
    }

    static func open(_ zip: URL, password: String?, progress: @escaping Progress) throws -> Opened {
        if needsPassword(zip) {
            guard let password, SSZipArchive.isPasswordValidForArchive(atPath: zip.path, password: password, error: nil) else {
                throw BackupError.wrongPassword
            }
        }
        let work = try makeWorkDirectory()
        do {
            var sizeError: NSError?
            let size = SSZipArchive.payloadSizeForArchive(atPath: zip.path, error: &sizeError)
            if sizeError != nil { throw BackupError.notABackup }
            // Unpacked once, then stored once more in the library.
            try requireFreeSpace(size.int64Value * 2, at: work)

            let root = work.appendingPathComponent("unpacked", isDirectory: true)
            let unpacked = SSZipArchive.unzipFile(
                atPath: zip.path, toDestination: root.path, overwrite: true, password: password,
                progressHandler: { _, _, done, total in progress(total == 0 ? 0 : Double(done) / Double(total)) },
                completionHandler: nil
            )
            guard unpacked else { throw BackupError.damaged }

            guard let data = try? Data(contentsOf: root.appendingPathComponent("backup.json")),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                  manifest.format == formatName
            else { throw BackupError.notABackup }
            guard manifest.version <= currentVersion else { throw BackupError.newerVersion }
            return Opened(manifest: manifest, root: root)
        } catch {
            removeWorkDirectory(work)
            throw error
        }
    }

    // MARK: - Helpers

    /// Images are stored without their type, so it is read from the first bytes.
    private static func imageExtension(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let start = try handle.read(upToCount: 12) ?? Data()
        if start.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if start.dropFirst(4).starts(with: Data("ftyp".utf8)) { return "heic" }
        return "jpg"
    }

    private static let workPrefix = "library_backup_"

    static func makeWorkDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(workPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]
        )
        return url
    }

    static func removeWorkDirectory(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) } catch {
            AppLogger.fileStorage.warning("Could not remove backup work files: \(error.localizedDescription)")
        }
    }

    /// Unprotected copies of the documents must not stay behind if the app was closed midway.
    static func removeLeftovers() {
        let temp = FileManager.default.temporaryDirectory
        let items = (try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? []
        items.filter { $0.lastPathComponent.hasPrefix(workPrefix) }.forEach(removeWorkDirectory)
    }

    private static func requireFreeSpace(_ bytes: Int64, at url: URL) throws {
        let free = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? .max
        // Some volumes report 0 when they can't tell.
        guard free == 0 || free > bytes + 50_000_000 else {
            throw BackupError.notEnoughSpace(bytes + 50_000_000 - free)
        }
    }

    /// Safe as one path component on iOS, macOS and Windows, and short enough for all of them.
    private static func safeName(_ name: String) -> String {
        let cleaned = zipSanitizedFileName(name)
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? "Document" : String(cleaned.prefix(60))
    }
}
