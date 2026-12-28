import Foundation
import UIKit
import PDFKit
import QuickLookThumbnailing
import SSZipArchive
import OSLog

struct ProcessedFileResult {
    let content: String
    let ocrPages: [OCRPage]?
    let documentType: Document.DocumentType
    let imageData: [Data]?
    let pdfData: Data?
    let originalFileData: Data?
}

class FileProcessingService {
    static let shared = FileProcessingService()

    private let ocrService = OCRService.shared
    private let maxOCRChars = AppConstants.Limits.maxOCRChars

    private init() {}

    // MARK: - Main Processing

    /// Processes a file at the given URL and returns extracted content and metadata
    func processFile(at url: URL) async throws -> ProcessedFileResult {
        AppLogger.fileProcessing.info("Processing \(url.lastPathComponent)")

        // Try to start accessing security scoped resource
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let fileExtension = url.pathExtension.lowercased()
        AppLogger.fileProcessing.info("File type: \(fileExtension)")

        var content = ""
        var ocrPages: [OCRPage]? = nil
        var documentType: Document.DocumentType = .text

        // Extract content based on file type
        switch fileExtension {
        case "pdf":
            (content, ocrPages) = extractTextFromPDF(url: url)
            documentType = .pdf
        case "rtf":
            content = extractTextFromRTF(url: url)
            documentType = .text
        case "txt":
            content = extractTextFromTXT(url: url)
            documentType = .text
        case "jpg", "jpeg", "png", "heic", "gif":
            let result = await extractTextFromPresentationViaOCR(url: url)
            content = result.text.isEmpty ? "No text found in image." : result.text
            ocrPages = result.pages
            documentType = .image
        case "docx", "doc":
            content = await extractTextFromWordDocument(url: url)
            documentType = .docx
        case "json":
            content = extractTextFromJSON(url: url)
            documentType = .text
        case "xml":
            content = extractTextFromXML(url: url)
            documentType = .text
        case "zip":
            content = "ZIP archive"
            documentType = .zip
        case "ppt":
            let result = await extractTextFromPresentationViaOCR(url: url)
            content = result.text.isEmpty ? "PowerPoint document - text extraction is limited on this file." : result.text
            ocrPages = result.pages
            documentType = .ppt
        case "pptx":
            let parsed = extractTextFromPPTXArchive(url: url)
            if !parsed.isEmpty {
                content = parsed
                ocrPages = nil
            } else {
                let result = await extractTextFromPresentationViaOCR(url: url)
                content = result.text.isEmpty ? "PowerPoint document - text extraction is limited on this file." : result.text
                ocrPages = result.pages
            }
            documentType = .pptx
        case "xls":
            content = await extractTextFromSpreadsheetViaOCR(url: url)
            documentType = .xls
        case "xlsx":
            content = extractTextFromXLSXArchive(url: url)
            if content.isEmpty {
                content = await extractTextFromSpreadsheetViaOCR(url: url)
            }
            documentType = .xlsx
        default:
            throw FileProcessingError.unsupportedFormat(fileExtension)
        }

        AppLogger.fileProcessing.info("Content extracted (\(content.count) chars)")

        // Truncate if too long
        if content.count > maxOCRChars {
            content = Self.truncateText(content, maxChars: maxOCRChars)
        }

        // Build pseudo-OCR pages if needed
        if ocrPages == nil && shouldAutoOCR(for: documentType) {
            ocrPages = ocrService.buildPseudoOCRPages(from: content)
        }

        // Read file data for preview
        var imageData: [Data]? = nil
        var pdfData: Data? = nil
        var originalFileData: Data? = nil

        do {
            let fileData = try Data(contentsOf: url)
            AppLogger.fileProcessing.info("Read \(fileData.count) bytes")

            // Always store original file data for QuickLook preview
            originalFileData = fileData

            switch fileExtension {
            case "pdf":
                pdfData = fileData
            case "jpg", "jpeg", "png", "heic", "gif", "bmp", "tiff":
                imageData = [fileData]
            default:
                break
            }
        } catch {
            AppLogger.fileProcessing.error("Could not read file data: \(error.localizedDescription)")
        }

        return ProcessedFileResult(
            content: content,
            ocrPages: ocrPages,
            documentType: documentType,
            imageData: imageData,
            pdfData: pdfData,
            originalFileData: originalFileData
        )
    }

    // MARK: - Text Extraction Methods

    /// Pages with less text than this are treated as scans and go through OCR.
    private static let minPageTextLength = 20
    /// OCR takes about a second per page, so very long scans stop here.
    private static let maxOCRPagesPerPDF = 60

    /// Uses the PDF's own text where there is any and OCR for the pages that are only images.
    private func extractTextFromPDF(url: URL) -> (text: String, pages: [OCRPage]?) {
        guard let pdf = PDFDocument(url: url) else {
            return ("Could not read PDF file", nil)
        }
        if pdf.isLocked {
            return ("This PDF is password-protected, so its text can't be read.", nil)
        }

        var pages: [OCRPage] = []
        var ocrCount = 0
        var length = 0
        for index in 0..<pdf.pageCount where length < maxOCRChars {
            autoreleasepool {
                guard let page = pdf.page(at: index) else { return }
                let text = OfficeTextExtractor.tidy(page.string ?? "")
                if text.count >= Self.minPageTextLength || ocrCount >= Self.maxOCRPagesPerPDF {
                    length += text.count
                    guard !text.isEmpty else { return }
                    let bounds = OCRBoundingBox(x: 0, y: 0, width: 1, height: 1)
                    let block = OCRBlock(text: text, confidence: 1.0, bbox: bounds, order: 0)
                    pages.append(OCRPage(pageIndex: index, blocks: [block]))
                } else if let image = ocrService.renderPDFPageForOCR(page) {
                    ocrCount += 1
                    let result = ocrService.performOCR(on: image, pageIndex: index)
                    guard !result.page.blocks.isEmpty else { return }
                    length += result.text.count
                    pages.append(result.page)
                }
            }
        }

        AppLogger.fileProcessing.info("PDF: \(pdf.pageCount) pages, \(ocrCount) through OCR")
        guard !pages.isEmpty else { return ("No text found in PDF", nil) }
        return (ocrService.buildStructuredText(from: pages, includePageLabels: false), pages)
    }

    private func extractTextFromTXT(url: URL) -> String {
        do {
            let data = try Data(contentsOf: url)
            if let text = String(data: data, encoding: .utf8) { return text }
            // Not UTF-8: let Foundation work out the encoding (UTF-16, Windows-1252, ...).
            var text: NSString?
            NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &text, usedLossyConversion: nil)
            return text as String? ?? "Could not read text file"
        } catch {
            return "Could not read text file: \(error.localizedDescription)"
        }
    }

    private func extractTextFromRTF(url: URL) -> String {
        do {
            let text = try NSAttributedString(
                url: url,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
            )
            return OfficeTextExtractor.tidy(text.string)
        } catch {
            AppLogger.fileProcessing.error("RTF extraction failed: \(error.localizedDescription)")
            return extractTextFromTXT(url: url)
        }
    }

    private func extractTextFromWordDocument(url: URL) async -> String {
        AppLogger.fileProcessing.info("Extracting Word document")
        let ext = url.pathExtension.lowercased()

        // Preferred: Parse DOCX XML and extract <w:t> text nodes
        if ext == "docx" {
            let parsed = extractTextFromDOCXArchive(url: url)
            if !parsed.isEmpty {
                AppLogger.fileProcessing.info("Using DOCX parsed text (\(parsed.count) chars)")
                return parsed
            }
        }

        // Fallback: OCR a rendered thumbnail
        if let ocrText = await extractTextFromDOCXViaOCR(url: url), !ocrText.isEmpty, !ocrText.contains("OCR failed") {
            AppLogger.fileProcessing.info("Using OCR text (\(ocrText.count) chars)")
            return formatExtractedText(ocrText)
        }

        // Last resort placeholder
        AppLogger.fileProcessing.info("No readable text extracted")
        return "Imported Word document. Text extraction is limited on this file."
    }

    // ZIP extraction size limits (ZIP bomb protection)
    private static let maxExtractedBytes: UInt64 = 300 * 1024 * 1024 // 300 MB

    /// Sum of file sizes inside `directory`. Used to catch ZIP bombs post-extraction.
    private func extractedDirectorySize(at directory: URL) -> UInt64 {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += UInt64(size)
            }
        }
        return total
    }

    /// Unzips an Office file into a temporary directory. The caller deletes it.
    private func unzipOfficeFile(_ url: URL) -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("office_extract_\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            AppLogger.fileProcessing.error("Failed to create temp directory: \(error.localizedDescription)")
            return nil
        }

        var unzipError: NSError?
        let unzipped = SSZipArchive.unzipFile(
            atPath: url.path,
            toDestination: directory.path,
            preserveAttributes: false,
            overwrite: true,
            password: nil,
            error: &unzipError,
            delegate: nil
        )
        guard unzipped, extractedDirectorySize(at: directory) <= Self.maxExtractedBytes else {
            AppLogger.fileProcessing.error("Office file rejected: \(unzipError?.localizedDescription ?? "too large")")
            cleanupTempDir(directory)
            return nil
        }
        return directory
    }

    private func extractTextFromDOCXArchive(url: URL) -> String {
        guard let directory = unzipOfficeFile(url) else { return "" }
        defer { cleanupTempDir(directory) }
        // Contracts and studies often keep conditions in footnotes.
        return ["word/document.xml", "word/footnotes.xml"]
            .compactMap { try? Data(contentsOf: directory.appendingPathComponent($0)) }
            .map(OfficeTextExtractor.wordText)
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    private func extractTextFromPPTXArchive(url: URL) -> String {
        guard let directory = unzipOfficeFile(url) else { return "" }
        defer { cleanupTempDir(directory) }
        do {
            let slides = try FileManager.default
                .contentsOfDirectory(at: directory.appendingPathComponent("ppt/slides"), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "xml" }
            return try OfficeTextExtractor.naturallySorted(slides)
                .map { OfficeTextExtractor.slideText(try Data(contentsOf: $0)) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        } catch {
            AppLogger.fileProcessing.error("PPTX extraction failed: \(error.localizedDescription)")
            return ""
        }
    }

    private func extractTextFromXLSXArchive(url: URL) -> String {
        guard let directory = unzipOfficeFile(url) else { return "" }
        defer { cleanupTempDir(directory) }
        return OfficeTextExtractor.workbookText(directory: directory, maxChars: maxOCRChars)
    }

    private func extractTextFromJSON(url: URL) -> String {
        do {
            let jsonString = try String(contentsOf: url, encoding: .utf8)

            // Try to pretty-print the JSON
            if let jsonData = jsonString.data(using: .utf8),
               let jsonObject = try? JSONSerialization.jsonObject(with: jsonData, options: []),
               let prettyJsonData = try? JSONSerialization.data(withJSONObject: jsonObject, options: [.prettyPrinted]),
               let prettyJsonString = String(data: prettyJsonData, encoding: .utf8) {
                return prettyJsonString
            }

            return jsonString
        } catch {
            return "Could not read JSON file: \(error.localizedDescription)"
        }
    }

    private func extractTextFromXML(url: URL) -> String {
        do {
            let xmlString = try String(contentsOf: url, encoding: .utf8)
            return xmlString.isEmpty ? "No content found in XML file" : xmlString
        } catch {
            return "Could not read XML file: \(error.localizedDescription)"
        }
    }

    // MARK: - OCR-based Extraction

    private func extractTextFromDOCXViaOCR(url: URL) async -> String? {
        if let img = await generateThumbnail(url: url) {
            let result = ocrService.performOCR(on: img, pageIndex: 0)
            return result.text
        }
        return nil
    }

    private func extractTextFromSpreadsheetViaOCR(url: URL) async -> String {
        if let img = await generateThumbnail(url: url) {
            let result = ocrService.performOCR(on: img, pageIndex: 0)
            if !result.text.isEmpty && !result.text.contains("OCR failed") {
                return formatExtractedText(result.text)
            }
        }
        return "Imported spreadsheet. Text extraction is limited on this file."
    }

    private func extractTextFromPresentationViaOCR(url: URL) async -> (text: String, pages: [OCRPage]?) {
        if let img = await generateThumbnail(url: url) {
            let result = ocrService.performOCR(on: img, pageIndex: 0)
            if !result.text.isEmpty && !result.text.contains("OCR failed") {
                return (ocrService.buildStructuredText(from: [result.page], includePageLabels: false), [result.page])
            }
        }
        return ("", nil)
    }

    private func generateThumbnail(url: URL, size: CGSize = CGSize(width: 2048, height: 2048)) async -> UIImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url,
                                                   size: size,
                                                   scale: UIScreen.main.scale,
                                                   representationTypes: .thumbnail)
        // withCheckedContinuation suspends the task instead of blocking a thread,
        // eliminating the QoS priority inversion that occurs with semaphore.wait().
        return await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, error in
                if let error = error {
                    AppLogger.fileProcessing.error("Thumbnail generation error: \(error.localizedDescription)")
                }
                continuation.resume(returning: rep?.uiImage)
            }
        }
    }

    // MARK: - Helper Methods

    private func formatExtractedText(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: "[\\x00-\\x08\\x0B\\x0C\\x0E-\\x1F\\x7F]", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "&amp;", with: "&")
        result = result.replacingOccurrences(of: "&lt;", with: "<")
        result = result.replacingOccurrences(of: "&gt;", with: ">")
        result = result.replacingOccurrences(of: "&quot;", with: "\"")
        result = result.replacingOccurrences(of: "&apos;", with: "'")
        result = result.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }

    private func shouldAutoOCR(for type: Document.DocumentType) -> Bool {
        switch type {
        case .pdf, .docx, .ppt, .pptx, .xls, .xlsx, .image, .text, .scanned:
            return true
        case .zip:
            return false
        }
    }

    static func truncateText(_ text: String, maxChars: Int) -> String {
        if text.count <= maxChars { return text }
        return String(text.prefix(maxChars))
    }

    private func cleanupTempDir(_ dir: URL) {
        do {
            try FileManager.default.removeItem(at: dir)
        } catch {
            AppLogger.fileProcessing.warning("Failed to clean up temp directory: \(error.localizedDescription)")
        }
    }
}
