import Foundation

/// File names and identifiers that arrive from another device, made safe to use as one path component.
enum SafeFileName {
    private static let forbidden = CharacterSet(charactersIn: "/\\:\u{0}")
    private static let identifierCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))

    static func component(_ raw: String, fallback: String = "file") -> String {
        let cleaned = raw.unicodeScalars
            .map { forbidden.contains($0) ? "_" : String($0) }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return fallback }
        return cleaned
    }

    static func identifier(_ raw: String) -> String? {
        guard !raw.isEmpty, raw != ".", raw != "..",
              raw.unicodeScalars.allSatisfy({ identifierCharacters.contains($0) }) else { return nil }
        return raw
    }
}
