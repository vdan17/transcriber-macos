import Foundation

/// Light cleanup of Deepgram's Russian text: doubled commas and extra spaces.
/// Pure functions, no network. Applied only for Russian.
enum DeepgramCleanup {

    static func clean(_ text: String) -> String {
        var s = text
        // ",," -> ","
        s = replace(s, pattern: #",{2,}"#, with: ",")
        // Collapse runs of spaces.
        s = replace(s, pattern: #" {2,}"#, with: " ")
        // Remove a space before punctuation.
        s = replace(s, pattern: #" +([,.!?;:…])"#, with: "$1")
        return s
    }

    private static func replace(_ text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
