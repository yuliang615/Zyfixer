import Foundation

public enum Keys {
    public static let charToBopomofo: [String: String] = [
        "1":"ㄅ", "q":"ㄆ", "a":"ㄇ", "z":"ㄈ",
        "2":"ㄉ", "w":"ㄊ", "s":"ㄋ", "x":"ㄌ",
        "3":"ˇ",  "e":"ㄍ", "d":"ㄎ", "c":"ㄏ",
        "4":"ˋ",  "r":"ㄐ", "f":"ㄑ", "v":"ㄒ",
        "5":"ㄓ", "t":"ㄔ", "g":"ㄕ", "b":"ㄖ",
        "6":"ˊ",  "y":"ㄗ", "h":"ㄘ", "n":"ㄙ",
        "7":"˙",  "u":"ㄧ", "j":"ㄨ", "m":"ㄩ",
        "8":"ㄚ", "i":"ㄛ", "k":"ㄜ", ",":"ㄝ",
        "9":"ㄞ", "o":"ㄟ", "l":"ㄠ", ".":"ㄡ",
        "0":"ㄢ", "p":"ㄣ", ";":"ㄤ", "/":"ㄥ",
        "-":"ㄦ",
    ]

    public static let bopomofoToChar: [String: String] = {
        var m = [String: String]()
        for (ch, sym) in charToBopomofo { m[sym] = ch }
        return m
    }()

    public static func typingKeys(forReading reading: String) -> String? {
        var tokens: [String] = []
        for part in reading.split(separator: " ") {
            let syllable = "ˉˊˇˋ˙".contains(part.last ?? " ") ? String(part) : String(part) + "ˉ"
            for character in syllable {
                if character == "ˉ" { tokens.append("space") }
                else if let key = bopomofoToChar[String(character)] { tokens.append(key) }
                else { return nil }
            }
        }
        return tokens.isEmpty ? nil : tokens.joined(separator: " ")
    }
}
