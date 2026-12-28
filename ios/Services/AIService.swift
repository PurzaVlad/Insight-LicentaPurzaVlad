import Foundation
import OSLog

enum SummaryLength: String, CaseIterable {
    case short
    case medium
    case long
}

class AIService {
    static let shared = AIService()

    private let ocrService = OCRService.shared

    private init() {}

    // MARK: - Content Sampling

    /// Selects representative content from a document using zone-based sampling.
    /// For long documents, samples from front, middle, and tail rather than blindly truncating.
    private func selectRepresentativeContent(for document: Document, budget: Int) -> String {
        // Prefer structured OCR pages when available
        if let pages = document.ocrPages, !pages.isEmpty {
            let fullText = ocrService.buildStructuredText(from: pages, includePageLabels: false)
            if fullText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 40 {
                return sampleFromPages(pages, budget: budget)
            }
        }
        let content = document.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return sampleFromFlatText(content, budget: budget)
    }

    private func sampleFromPages(_ pages: [OCRPage], budget: Int) -> String {
        // Build per-page text strings
        let pageTexts: [String] = pages.map { page in
            let sorted = page.blocks.sorted { $0.order < $1.order }
            return sorted.map { $0.text }.joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let totalChars = pageTexts.reduce(0) { $0 + $1.count }
        let n = pages.count

        // If everything fits, return with page labels
        if totalChars <= budget {
            return zip(0..<n, pageTexts).map { (i, text) in
                "[Page \(i + 1)] \(text)"
            }.joined(separator: "\n\n")
        }

        let frontBudget  = (budget * 40) / 100
        let middleBudget = (budget * 40) / 100
        let tailBudget   = budget - frontBudget - middleBudget

        var result: [String] = []

        // Front zone: greedily take pages until front budget exhausted
        var frontChars = 0
        var frontEnd = 0
        for i in 0..<n {
            let available = frontBudget - frontChars
            guard available > 0 else { break }
            let snippet = String(pageTexts[i].prefix(available))
            result.append("[Page \(i + 1)] \(snippet)")
            frontChars += snippet.count
            frontEnd = i + 1
            if frontChars >= frontBudget { break }
        }

        // Tail zone: always include last 2 pages (conclusions, totals, signatures)
        let tailStart = max(frontEnd, n - 2)
        var tailChars = 0
        for i in tailStart..<n {
            let available = tailBudget - tailChars
            guard available > 0 else { break }
            let snippet = String(pageTexts[i].prefix(available))
            result.append("[Page \(i + 1)] \(snippet)")
            tailChars += snippet.count
        }

        // Middle zone: 3 evenly-spaced samples between front and tail
        let middleRegion = frontEnd..<tailStart
        if !middleRegion.isEmpty {
            let step = max(1, middleRegion.count / 3)
            let perSample = middleBudget / max(1, middleRegion.count / step)
            var middleChars = 0
            var idx = middleRegion.lowerBound
            while idx < middleRegion.upperBound && middleChars < middleBudget {
                let available = min(perSample, middleBudget - middleChars)
                guard available > 0 else { break }
                let snippet = String(pageTexts[idx].prefix(available))
                result.append("[Page \(idx + 1)] \(snippet)")
                middleChars += snippet.count
                idx += step
            }
        }

        return result.joined(separator: "\n\n")
    }

    private func sampleFromFlatText(_ text: String, budget: Int) -> String {
        guard text.count > budget else { return text }

        let frontLen  = (budget * 45) / 100
        let middleLen = (budget * 25) / 100
        let tailLen   = budget - frontLen - middleLen

        let front = String(text.prefix(frontLen))

        let midStart = max(frontLen, (text.count / 2) - (middleLen / 2))
        let midIdx = text.index(text.startIndex, offsetBy: min(midStart, text.count))
        let midSlice = String(text[midIdx...].prefix(middleLen))

        let tail = String(text.suffix(tailLen))

        return [front, "...", midSlice, "...", tail].joined(separator: "\n")
    }

    // MARK: - Summary Generation

    func buildSummaryPrompt(for document: Document, length: SummaryLength = .medium) -> String {
        let factLimit: Int
        switch length {
        case .short:  factLimit = 4
        case .medium: factLimit = 8
        case .long:   factLimit = 16
        }
        let docText = fullDocumentText(for: document)
        let facts = FactExtractorService.extract(from: docText, maxFacts: factLimit)
        let limitedFacts = facts.facts
        // Don't attempt generation if there is truly nothing to summarize
        guard !docText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !limitedFacts.isEmpty else {
            return ""
        }
        let targetTok = targetTokens(factCount: limitedFacts.count, length: length)

        let docType = validatedDocType(document.keywordsResume)
        AppLogger.ai.debug("FactExtractor: \(limitedFacts.count) facts, n_predict=\(targetTok), docType='\(docType.isEmpty ? "(none)" : docType)' for '\(document.title)'")

        let systemPrompt = buildSummarySystemPrompt(length: length, docType: docType, factCount: limitedFacts.count)
        let organizedInput = buildOrganizedInput(
            facts: limitedFacts,
            docType: docType,
            title: document.title,
            document: document,
            length: length,
            nPredict: targetTok
        )

        return """
        <<<NO_HISTORY>>>
        <<<SUMMARY_TASK:\(length.rawValue)>>>
        <<<N_PREDICT:\(targetTok)>>>
        SYSTEM:
        \(systemPrompt)

        \(organizedInput)
        """
    }

    /// n_predict is fact-count-based, not document-size-based.
    /// Short is fixed. Medium/long scale with facts so the model has just enough room.
    private func targetTokens(factCount: Int, length: SummaryLength) -> Int {
        switch length {
        case .short:  return 110
        case .medium: return max(120, min(320, factCount * 28 + 50))
        case .long:   return max(350, min(700, factCount * 30 + 200))
        }
    }

    private func buildSummarySystemPrompt(length: SummaryLength, docType: String, factCount: Int) -> String {
        let typeHint = docType.isEmpty ? "" : " Document type: \(docType)."
        switch length {
        case .short:
            let lowOCRHint = factCount < 2 ? " If the content is unclear or unreadable, state that briefly." : ""
            return "Write 2 plain sentences: first, what type of document this is and who or what it concerns; second, its most important facts, with the exact amounts, dates and decisions. State only what is shown. No preamble, no markdown, no bullets.\(typeHint)\(lowOCRHint)"
        case .medium:
            return "List 4-6 of the document's most important points as bullet items. Start each with `- `. Each bullet is one clear statement under 20 words. Include key facts, figures, names, or decisions. No intro line, no closing line, no inferences.\(typeHint)"
        case .long:
            return "Write a thorough summary. Open with one sentence stating the document's purpose. Then write 3-5 `## ` sections for the document's main topics, with 1-2 sentences under each. Bold key terms with `**term**`. State only what the document contains — no inferences.\(typeHint)"
        }
    }

    private func buildOrganizedInput(facts: [ExtractedFact], docType: String, title: String, document: Document, length: SummaryLength, nPredict: Int) -> String {
        var parts: [String] = []

        let baseName: String
        if let dotRange = title.range(of: ".", options: .backwards) {
            baseName = String(title[title.startIndex..<dotRange.lowerBound])
        } else {
            baseName = title
        }
        parts.append("TITLE:\n\(baseName)")

        if !facts.isEmpty {
            let bulletFacts = facts.map { fact in
                fact.label == "Key Point"
                    ? "- \(fact.value)"
                    : "- \(fact.label): \(fact.value)"
            }.joined(separator: "\n")
            parts.append("KEY FACTS:\n\(bulletFacts)")
        }

        var contentBudget: Int
        switch length {
        case .short:  contentBudget = 600
        case .medium: contentBudget = 1200
        case .long:   contentBudget = 5000
        }

        // Token headroom guard: clamp content so total prompt stays within context window
        let estimatedFixedTokens = 120 + facts.count * 15 + nPredict
        let tokenHeadroom = 1750 - estimatedFixedTokens
        if tokenHeadroom > 0 {
            let maxContentChars = Int(Double(tokenHeadroom) * 3.5)
            contentBudget = min(contentBudget, maxContentChars)
        } else {
            contentBudget = 0
        }

        if contentBudget > 0 {
            let content = selectRepresentativeContent(for: document, budget: contentBudget)
            if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append("CONTENT:\n\(content)")
            }
        }

        return parts.joined(separator: "\n\n")
    }

    /// Returns the full best-available text for a document (for fact extraction — not zone-sampled).
    private func fullDocumentText(for document: Document) -> String {
        if let pages = document.ocrPages, !pages.isEmpty {
            let full = ocrService.buildStructuredText(from: pages, includePageLabels: false)
            if full.trimmingCharacters(in: .whitespacesAndNewlines).count >= 40 {
                return full
            }
        }
        return document.content
    }


    // MARK: - Tag Generation

    /// Builds a semantic tag prompt using multi-word concept extraction and zoned sampling.
    func buildTagPrompt(for document: Document) -> String {
        let content = selectRepresentativeContent(for: document, budget: 4000)
        return """
        <<<TAG_REQUEST>>>
        <<<N_PREDICT:50>>>
        Document:
        \(content)

        Write exactly 4 tags for this document, one per line, each 1-3 words: its field, its main person, company or thing, its type, and one more key topic.
        Example for a dentist's bill:
        Healthcare
        Bright Dental
        Invoice
        Tooth crown
        """
    }

    /// Processes AI-generated tags into a clean array of 4 semantic tags.
    func processTags(rawResponse: String, document: Document) -> [String] {
        var tags = Self.parseTags(from: rawResponse, limit: 4)

        if tags.isEmpty {
            // Minimal fallback: use archetype if available, otherwise generic descriptors
            let archetype = document.keywordsResume.trimmingCharacters(in: .whitespacesAndNewlines)
            tags = archetype.isEmpty
                ? ["Document", "Content", "Reference", "File"]
                : [archetype, "Document", "Content", "Reference"]
        }

        return Array(tags.prefix(4))
    }

    // MARK: - Tag Parsing

    /// Parses multi-word semantic tags from AI response text.
    static func parseTags(from text: String, limit: Int = 4) -> [String] {
        guard limit > 0 else { return [] }

        // Split on newlines first (primary delimiter), then commas (secondary)
        var candidates: [String] = []
        let lines = text.components(separatedBy: CharacterSet.newlines)
        for line in lines {
            // Strip leading bullets, numbers, dashes, punctuation
            var cleaned = line.replacingOccurrences(
                of: "^[\\d\\-\\*\\.\\)\\]\\[]+\\s*",
                with: "",
                options: .regularExpression
            )
            // Allow only letters, digits, spaces, hyphens
            cleaned = cleaned.replacingOccurrences(
                of: "[^\\p{L}\\p{N} \\-]",
                with: "",
                options: .regularExpression
            )
            // Collapse whitespace
            cleaned = cleaned.replacingOccurrences(
                of: "\\s+",
                with: " ",
                options: .regularExpression
            ).trimmingCharacters(in: .whitespacesAndNewlines)

            if cleaned.isEmpty { continue }

            // If the line contains a comma, split further
            let parts = cleaned.components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            candidates.append(contentsOf: parts)
        }

        // Validate candidates: 2-40 chars, must contain at least one letter
        let valid = candidates.filter { candidate in
            candidate.count >= 2 &&
            candidate.count <= 40 &&
            candidate.rangeOfCharacter(from: .letters) != nil
        }

        // Deduplicate preserving order
        var seen = Set<String>()
        let deduped = valid.filter { seen.insert($0.lowercased()).inserted }

        // Title-case each tag
        return deduped.prefix(limit).map { tag in
            tag.split(separator: " ")
               .map { word in
                   // Short capitals are usually abbreviations: keep PDF, VAT, IBAN as they are.
                   word.count <= 4 && word == word.uppercased()
                       ? String(word)
                       : word.prefix(1).uppercased() + word.dropFirst().lowercased()
               }
               .joined(separator: " ")
        }
    }

    // MARK: - Keyword Generation

    /// Extracts the top N most-frequent content words (non-stopwords, ≥4 chars) from text.
    /// These act as anchor words that reveal the document's vocabulary/domain.
    private func extractTopWords(from text: String, count: Int = 10) -> [String] {
        let stopwords: Set<String> = [
            "that","this","with","from","have","been","were","they","their","about",
            "would","could","should","which","there","these","those","more","some",
            "than","into","also","when","will","what","each","after","before","where",
            "such","even","here","then","both","same","most","other","while","under",
            "over","between","through","against","during","without","within","along",
            "following","across","however","therefore","whereas","although","whether",
            "provided","including","regarding","concerning","pursuant","thereof","herein"
        ]
        var freq: [String: Int] = [:]
        text.lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { $0.count >= 4 && !stopwords.contains($0) }
            .forEach { freq[$0, default: 0] += 1 }
        return freq.sorted { $0.value > $1.value }.prefix(count).map { $0.key }
    }

    /// Builds a keyword prompt that identifies the document archetype (type, not topic).
    /// Uses the KEYWORD_REQUEST marker so JS routes it through a dedicated low-temperature,
    /// single-line generation path.
    func buildKeywordPrompt(for document: Document) -> String {
        let titleAnchor: String = {
            let base = document.title
            if let dotRange = base.range(of: ".", options: .backwards) {
                return String(base[base.startIndex..<dotRange.lowerBound])
            }
            return base
        }()

        let rawContent = fullDocumentText(for: document)
        let briefContent = rawContent.trimmingCharacters(in: .whitespacesAndNewlines).prefix(700)
        let contentHint = briefContent.isEmpty ? "" : "\nContent: \(briefContent)"

        // Listing the categories already in use makes the model pick one of them even when none fits.
        // `normalizeKeyword` joins near-identical names afterwards.
        return "<<<KEYWORD_REQUEST>>>\nTitle: \(titleAnchor)\(contentHint)\n\nName the general subject area of this document in 1-3 words, for example Finance, Legal, Healthcare, Employment, Real Estate, Travel, Vehicles or Project Management. Reply with the subject area only."
    }

    func buildSubfolderRoutingPrompt(document: Document, parentFolder: DocumentFolder, subfolders: [DocumentFolder]) -> String {
        let names = subfolders.map { $0.name }.joined(separator: ", ")
        return "<<<SUBFOLDER_ROUTE>>>\nParent: \(parentFolder.name)\nSubfolders: \(names)\nDocument: \(document.title) (keyword: \(document.keywordsResume))\nWhich subfolder? Reply with just the name."
    }

    func buildFolderSplitPrompt(folder: DocumentFolder, documents: [Document]) -> String {
        // Short numbers instead of UUIDs: the model has to repeat every reference in its answer,
        // and ten UUIDs alone would overrun the output limit.
        let docList = documents.enumerated().map { "\($0.offset + 1): \($0.element.title)" }.joined(separator: "\n")
        return "<<<FOLDER_SPLIT_REQUEST>>>\nFolder: \(folder.name)\nDocuments:\n\(docList)"
    }

    /// Normalizes a keyword against existing ones using exact, prefix, and Levenshtein matching.
    /// Returns the existing keyword if close enough, otherwise the original.
    func normalizeKeyword(_ keyword: String, against existing: [String]) -> String {
        guard !existing.isEmpty else { return keyword }

        let lowered = keyword.lowercased().replacingOccurrences(of: " ", with: "")

        for candidate in existing {
            let candLowered = candidate.lowercased().replacingOccurrences(of: " ", with: "")

            // Exact match
            if candLowered == lowered { return candidate }

            // Shared-prefix rule: prefix >= 70% of shorter word (min 5 chars)
            let minLen = min(lowered.count, candLowered.count)
            if minLen >= 5 {
                let sharedPrefix = zip(lowered, candLowered).prefix(while: { $0 == $1 }).count
                let prefixThreshold = Int(ceil(Double(minLen) * 0.7))
                if sharedPrefix >= prefixThreshold { return candidate }
            }

            // Normalized Levenshtein <= 0.30
            let maxLen = max(lowered.count, candLowered.count)
            if maxLen > 0 {
                let dist = levenshtein(lowered, candLowered)
                if Double(dist) / Double(maxLen) <= 0.30 { return candidate }
            }
        }

        return keyword
    }

    private func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var dp = Array(0...b.count)
        for i in 1...a.count {
            var prev = dp[0]
            dp[0] = i
            for j in 1...b.count {
                let temp = dp[j]
                dp[j] = a[i-1] == b[j-1] ? prev : min(prev, min(dp[j], dp[j-1])) + 1
                prev = temp
            }
        }
        return dp[b.count]
    }

    /// Returns the stored keyword/sentence if it looks like real content (not a template artifact).
    private func validatedDocType(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3,
              trimmed.count <= 40,
              !trimmed.contains("<<<"),
              trimmed.range(of: #"^[A-Za-z][A-Za-z \-]*$"#, options: .regularExpression) != nil
        else { return "" }
        return trimmed
    }

    /// Returns true if the stored keyword is real content, not empty or a template artifact.
    func isValidKeyword(_ keyword: String) -> Bool {
        !validatedDocType(keyword).isEmpty
    }

    /// Returns the AI-generated keyword sentence with only preamble stripped.
    func processKeyword(rawResponse: String) -> String {
        // Take first non-empty line
        let lines = rawResponse
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "" }

        // Try first line; if it's all preamble, fall back to second
        var result = stripKeywordPreamble(lines[0])
        if result.isEmpty, lines.count > 1 {
            result = stripKeywordPreamble(lines[1])
        }

        guard !result.isEmpty else { return "" }

        // Truncate to first meaningful token — keywords are a single concept, never a sentence.
        // Take text up to the first comma, period, or sentence-continuing word.
        let firstSegment = result.components(separatedBy: CharacterSet(charactersIn: ".,;")).first?.trimmingCharacters(in: .whitespaces) ?? result
        let words = firstSegment.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        let keyword = words.prefix(2).joined(separator: " ")

        guard !keyword.isEmpty else { return "" }
        return keyword.prefix(1).uppercased() + keyword.dropFirst()
    }

    private func stripKeywordPreamble(_ line: String) -> String {
        var s = line
        // Strip template markers
        s = s.replacingOccurrences(of: "<<<[^>]+>>>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        // Strip preamble ("Sure!", "Here is a description:", etc.)
        s = s.replacingOccurrences(
            of: #"^(?:Sure[,!]?|Here(?:\s+(?:is|are|follows))?|I will|I'll|I can|As requested[,:]?|Below[:\s])[^\n]*?[.!?:]\s*"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespaces)
        // Reject literal non-answers the model produces when it can't classify
        let lower = s.lowercased()
        let useless = ["none", "n/a", "unknown", "not specified", "not available",
                       "unable to determine", "cannot determine", "i cannot", "i don't know",
                       "i do not know", "no information"]
        if useless.contains(where: { lower == $0 || lower.hasPrefix($0 + ".") || lower.hasPrefix($0 + ",") }) {
            return ""
        }
        return s
    }

    // MARK: - Conversation Title Generation

    /// Builds a prompt to generate a short conversation title from the first exchange
    func buildTitlePrompt(userMessage: String, assistantExcerpt: String) -> String {
        let userSnip = String(userMessage.prefix(200))
        let assistantSnip = String(assistantExcerpt.prefix(300))
        return """
        <<<TITLE_REQUEST>>>
        Based on this conversation excerpt, write a short title (4–7 words, no punctuation at the end).
        Output only the title text, nothing else.

        User: \(userSnip)
        Assistant: \(assistantSnip)
        """
    }

    // MARK: - Summary Cleaning

    /// Post-processing pipeline for AI-generated summary output.
    func cleanSummaryOutput(_ raw: String) -> String {
        var result = raw
        // Strip the entire first line when it starts with a known preamble phrase
        result = result.replacingOccurrences(
            of: #"^\s*(?:Here(?:\s+(?:is|are|follows))?|Sure[,!]?|I will|I'll|I can|The user|As requested[,:]?|This is a summary|Below[:\s])[^\n]*\n"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        // Strip echoed "Summary:" label
        result = result.replacingOccurrences(
            of: #"^\s*Summary:\s*"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        // Strip echoed prompt section header if model echoes it as the first line
        result = result.replacingOccurrences(
            of: #"^\s*(?:KEY FACTS|DOCUMENT CONTENT|DOCUMENT TYPE|TARGET LENGTH)[^\n]*\n"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        // Collapse 3+ newlines → one blank line
        result = result.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        // Ensure output starts with a capital letter
        if let first = result.unicodeScalars.first,
           CharacterSet.lowercaseLetters.contains(first) {
            result = result.prefix(1).uppercased() + result.dropFirst()
        }
        return result
    }

    // MARK: - Document Context Building

    /// Builds a comprehensive context string from all documents
    func getAllDocumentContent(from documents: [Document]) -> String {
        documents.map { document in
            """
            Document: \(document.title)
            Type: \(document.type.rawValue)
            Category: \(document.category.rawValue)
            Keywords: \(document.keywordsResume)
            Tags: \(document.tags.joined(separator: ", "))
            Date: \(DateFormatter.localizedString(from: document.dateCreated, dateStyle: .short, timeStyle: .none))
            Summary: \(document.summary)

            Content:
            \(document.content)

            ---

            """
        }.joined()
    }

    /// Builds a summaries-only context string
    func getDocumentSummaries(from documents: [Document]) -> String {
        documents.map { document in
            """
            Document: \(document.title)
            Type: \(document.type.rawValue)
            Date: \(DateFormatter.localizedString(from: document.dateCreated, dateStyle: .short, timeStyle: .none))
            Summary: \(document.summary)
            Tags: \(document.tags.joined(separator: ", "))
            Content Length: \(document.content.count) characters

            ---

            """
        }.joined()
    }

    /// Builds smart context using summaries when available, content preview otherwise
    func getSmartDocumentContext(from documents: [Document]) -> String {
        let summaryUnavailableMessage = "Not available as source file is still available."

        return documents.map { document in
            let summaryTrimmed = document.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasUsableSummary = !summaryTrimmed.isEmpty &&
                                  summaryTrimmed != "Processing..." &&
                                  summaryTrimmed != "Processing summary..." &&
                                  !summaryTrimmed.contains("Processing summary") &&
                                  summaryTrimmed != summaryUnavailableMessage

            let contentToUse = hasUsableSummary ? document.summary : String(document.content.prefix(500))
            let contentType = hasUsableSummary ? "Summary:" : "Content (first 500 chars):"

            return """
            Document: \(document.title)
            Type: \(document.type.rawValue)
            Date: \(DateFormatter.localizedString(from: document.dateCreated, dateStyle: .short, timeStyle: .none))
            Tags: \(document.tags.joined(separator: ", "))
            \(contentType)
            \(contentToUse)

            ---

            """
        }.joined()
    }
}
