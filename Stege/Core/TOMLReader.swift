import Foundation

/// Reads one list of strings out of a TOML file's text.
///
/// The counterpart of `TOMLWriter`, for the one thing it needs: a value that
/// is built from what the file holds at the moment of the edit. The decoded
/// `Config` cannot answer that, it is a copy from the last reload and may not
/// have caught up with a write made a moment ago.
///
/// Not a TOML parser either. It follows the same single line assignments and
/// brackets `TOMLWriter` replaces, so what one writes the other reads back.
enum TOMLReader {
    /// The strings in the array at `key`, in order, or an empty list when the
    /// key is missing. Anything in the array that is not a string is skipped.
    static func strings(in text: String, key: String) -> [String] {
        let components = key.split(separator: ".").map(String.init)
        guard let name = components.last else { return [] }
        let header = "[\(components.dropLast().joined(separator: "."))]"

        var insideTable = components.count == 1
        var value: String?
        var openDepth = 0

        for line in text.components(separatedBy: "\n") {
            if value != nil {
                guard openDepth > 0 else { break }
                value? += "\n" + line
                openDepth += TOMLWriter.depthChange(in: line)
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                insideTable = trimmed == header
                continue
            }
            if insideTable, let found = TOMLWriter.value(of: name, in: trimmed) {
                value = found
                openDepth = TOMLWriter.depthChange(in: found)
            }
        }
        return value.map(quotedStrings) ?? []
    }

    /// Every quoted string between the opening bracket and its match. A
    /// comment is skipped to the end of its line, so a quote inside one cannot
    /// start a string, and a basic string's escapes are undone, which is the
    /// other half of what `RevealFilter.tomlArray` escapes.
    private static func quotedStrings(in value: String) -> [String] {
        var result: [String] = []
        var depth = 0
        var characters = value.makeIterator()
        while let character = characters.next() {
            switch character {
            case "[":
                depth += 1
            case "]":
                depth -= 1
                if depth <= 0 { return result }
            case "#":
                while let next = characters.next(), next != "\n" {}
            case "\"":
                var text = ""
                while let next = characters.next(), next != "\"" {
                    guard next == "\\" else {
                        text.append(next)
                        continue
                    }
                    guard let escaped = characters.next() else { break }
                    switch escaped {
                    case "n": text.append("\n")
                    case "t": text.append("\t")
                    case "r": text.append("\r")
                    default: text.append(escaped)
                    }
                }
                result.append(text)
            case "'":
                var text = ""
                while let next = characters.next(), next != "'" {
                    text.append(next)
                }
                result.append(text)
            default:
                break
            }
        }
        return result
    }
}
