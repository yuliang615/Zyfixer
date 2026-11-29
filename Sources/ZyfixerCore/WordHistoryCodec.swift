import Foundation

public struct ExportedWord: Codable, Equatable {
    public let word: String
    public let reading: String
    public let original: String
    public let left: String
    public let time: String

    public init(word: String, reading: String, original: String = "", left: String = "", time: String = "") {
        self.word = word
        self.reading = reading
        self.original = original
        self.left = left
        self.time = time
    }
}

public struct WordExportEnvelope: Codable, Equatable {
    public let version: Int
    public let exportedAt: String
    public let words: [ExportedWord]

    public init(version: Int = 1, exportedAt: String, words: [ExportedWord]) {
        self.version = version
        self.exportedAt = exportedAt
        self.words = words
    }
}

public enum WordHistoryCodec {
    public static func exportTime(_ date: Date) -> String {
        ISO8601DateFormatter.string(from: date, timeZone: .current, formatOptions: [.withInternetDateTime])
    }

    public static func encode(words: [ExportedWord], exportedAt: Date = Date()) throws -> Data {
        let iso = exportTime(exportedAt)
        let envelope = WordExportEnvelope(version: 1, exportedAt: iso, words: words)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(envelope)
    }

    public static func decode(data: Data) throws -> [ExportedWord] {
        try JSONDecoder().decode(WordExportEnvelope.self, from: data).words
    }

    public static func validate(word rawWord: String, reading rawReading: String) -> Result<(word: String, reading: String), ValidationError> {
        let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let reading = rawReading
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .replacingOccurrences(of: "ˉ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !reading.isEmpty else { return .failure(.empty) }
        guard word.count >= 2 else { return .failure(.tooShort) }
        let syllables = reading.split(separator: " ").map(String.init)
        let bopomofo = Set(Keys.charToBopomofo.values)
        let tones: Set<Character> = ["ˊ", "ˇ", "ˋ", "˙"]
        let valid = syllables.allSatisfy { s in
            guard let first = s.first, !tones.contains(first) else { return false }
            let toneCount = s.filter { tones.contains($0) }.count
            return toneCount <= 1 && s.allSatisfy { bopomofo.contains(String($0)) || tones.contains($0) }
        }
        guard valid, Keys.typingKeys(forReading: syllables.joined(separator: " ")) != nil else { return .failure(.invalidReading) }
        guard syllables.count == word.count || (syllables.count >= 2 && syllables.count < word.count) else {
            return .failure(.syllableMismatch)
        }
        return .success((word: word, reading: syllables.joined(separator: " ")))
    }

    public enum ValidationError: Error, Equatable {
        case empty, tooShort, invalidReading, syllableMismatch
    }

    public static func matches(query rawQuery: String, word: String, original: String, reading: String, left: String) -> Bool {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        let lowered = q.lowercased()
        if word.lowercased().contains(lowered) { return true }
        if original.lowercased().contains(lowered) { return true }
        if left.lowercased().contains(lowered) { return true }
        let compactQuery = q.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "ˉ", with: "")
        let compactReading = reading.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "ˉ", with: "")
        if reading.contains(q) || (!compactQuery.isEmpty && compactReading.contains(compactQuery)) { return true }
        return false
    }
}
