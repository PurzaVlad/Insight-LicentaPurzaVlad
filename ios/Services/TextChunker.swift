import Foundation

/// Splits document text into the passages that chat searches and shows to the model.
enum TextChunker {
    static let maxLength = 600
    static let overlap = 60

    /// Passages of at most `maxLength` characters that end at a sentence or a line where possible.
    /// Joining never changes the text inside a passage: "$59.28" and table rows stay as written.
    static func chunks(of text: String) -> [String] {
        var chunks: [String] = []
        var current: [Substring] = []
        var length = 0

        func flush() {
            let chunk = current.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { chunks.append(chunk) }
        }

        for unit in units(of: text) {
            let unitLength = unit.count
            if length + unitLength > maxLength, length > 0 {
                flush()
                // Repeat the end of the previous passage when it is short enough to give context.
                var tail: [Substring] = []
                var tailLength = 0
                for previous in current.reversed() {
                    let next = tailLength + previous.count
                    if next > overlap || next + unitLength > maxLength { break }
                    tail.insert(previous, at: 0)
                    tailLength = next
                }
                current = tail
                length = tailLength
            }
            current.append(unit)
            length += unitLength
        }
        flush()
        return chunks
    }

    /// Sentences and lines, each with the whitespace that follows it, none longer than `maxLength`.
    private static func units(of text: String) -> [Substring] {
        var units: [Substring] = []
        var start = text.startIndex
        var index = start
        var length = 0
        var lastSpace: String.Index?
        var endsSentence = false

        func cut(at end: String.Index) {
            if start < end { units.append(text[start..<end]) }
            start = end
            length = text.distance(from: end, to: index)
            lastSpace = nil
        }

        while index < text.endIndex {
            let character = text[index]
            if character.isWhitespace {
                let next = text.index(after: index)
                let closes = character.isNewline || endsSentence
                index = next
                length += 1
                if closes {
                    cut(at: next)
                    endsSentence = false
                } else {
                    lastSpace = next
                }
            } else {
                // A period inside a number, an address or a file name is not followed by a space.
                if ".!?".contains(character) {
                    endsSentence = true
                } else if !"\"')”’]".contains(character) {
                    endsSentence = false
                }
                index = text.index(after: index)
                length += 1
            }
            if length >= maxLength { cut(at: lastSpace ?? index) }
        }
        cut(at: text.endIndex)
        return units
    }
}
