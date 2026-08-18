import Foundation

/// Parses contacts from CSV or vCard (.vcf) exports so they can be merged
/// into the app's contact list, independent of the Palm PDB import path.
/// vCard covers "export from other apps" broadly, since it's the format
/// Apple Contacts, Google, and Outlook all offer for contact export.
enum ContactFileImporter {
    struct ParsedContact {
        var name: String
        var company: String?
        var phone: String?
        var email: String?
    }

    enum ImportError: Error, LocalizedError {
        case unsupportedFormat
        case empty

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: "Unsupported file format (expected .csv or .vcf)"
            case .empty: "No contacts found in file"
            }
        }
    }

    static func parse(fileURL: URL) throws -> [ParsedContact] {
        let data = try Data(contentsOf: fileURL)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ImportError.empty
        }

        let contacts: [ParsedContact]
        switch fileURL.pathExtension.lowercased() {
        case "vcf", "vcard":
            contacts = parseVCard(text)
        case "csv", "txt":
            contacts = parseCSV(text)
        default:
            throw ImportError.unsupportedFormat
        }

        guard !contacts.isEmpty else { throw ImportError.empty }
        return contacts
    }

    // MARK: - vCard (RFC 6350)

    private static func parseVCard(_ text: String) -> [ParsedContact] {
        var results: [ParsedContact] = []
        let unfolded = unfoldVCardLines(text)
        let cards = unfolded.components(separatedBy: "BEGIN:VCARD").dropFirst()

        for card in cards {
            var name: String?
            var company: String?
            var phone: String?
            var email: String?

            for rawLine in card.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, line != "END:VCARD", let colonIndex = line.firstIndex(of: ":") else { continue }

                let keyPart = String(line[line.startIndex..<colonIndex])
                let value = String(line[line.index(after: colonIndex)...])
                    .replacingOccurrences(of: "\\,", with: ",")
                    .replacingOccurrences(of: "\\;", with: ";")
                    .replacingOccurrences(of: "\\n", with: " ")
                let key = keyPart.components(separatedBy: ";").first?.uppercased() ?? ""

                switch key {
                case "FN":
                    name = value
                case "N":
                    if name == nil {
                        let parts = value.components(separatedBy: ";")
                        let assembled = [parts.count > 1 ? parts[1] : "", parts.first ?? ""]
                            .filter { !$0.isEmpty }
                            .joined(separator: " ")
                        if !assembled.isEmpty { name = assembled }
                    }
                case "ORG":
                    company = value.components(separatedBy: ";").first
                case "TEL":
                    if phone == nil { phone = value }
                case "EMAIL":
                    if email == nil { email = value }
                default:
                    break
                }
            }

            if let name, !name.isEmpty {
                results.append(ParsedContact(name: name, company: company, phone: phone, email: email))
            }
        }
        return results
    }

    /// A line starting with a single space/tab continues the previous line.
    private static func unfoldVCardLines(_ text: String) -> String {
        var output = ""
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                output += line.dropFirst()
            } else {
                output += "\n" + line
            }
        }
        return output
    }

    // MARK: - CSV

    private static func parseCSV(_ text: String) -> [ParsedContact] {
        let rows = parseCSVRows(text)
        guard let header = rows.first else { return [] }
        let normalizedHeader = header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }

        func columnIndex(_ candidates: [String]) -> Int? {
            candidates.compactMap { normalizedHeader.firstIndex(of: $0) }.first
        }

        let nameIdx = columnIndex(["name", "full name", "display name"])
        let firstIdx = columnIndex(["first name", "given name"])
        let lastIdx = columnIndex(["last name", "family name", "surname"])
        let companyIdx = columnIndex(["company", "organization", "organisation"])
        let phoneIdx = columnIndex(["phone", "phone number", "phone 1 - value", "mobile phone", "primary phone"])
        let emailIdx = columnIndex(["email", "e-mail", "email address", "e-mail 1 - value", "e-mail address"])

        var results: [ParsedContact] = []
        for row in rows.dropFirst() {
            func field(_ index: Int?) -> String? {
                guard let index, index < row.count else { return nil }
                let value = row[index].trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }

            var name = field(nameIdx)
            if name == nil {
                let combined = [field(firstIdx) ?? "", field(lastIdx) ?? ""]
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                name = combined.isEmpty ? nil : combined
            }
            guard let resolvedName = name else { continue }

            results.append(ParsedContact(
                name: resolvedName,
                company: field(companyIdx),
                phone: field(phoneIdx),
                email: field(emailIdx)
            ))
        }
        return results
    }

    /// Minimal RFC 4180-ish CSV parser: quoted fields, escaped quotes,
    /// and commas/newlines inside quotes.
    private static func parseCSVRows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var insideQuotes = false
        let chars = Array(text)
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if insideQuotes {
                if c == "\"" {
                    if i + 1 < chars.count, chars[i + 1] == "\"" {
                        currentField.append("\"")
                        i += 1
                    } else {
                        insideQuotes = false
                    }
                } else {
                    currentField.append(c)
                }
            } else {
                switch c {
                case "\"":
                    insideQuotes = true
                case ",":
                    currentRow.append(currentField)
                    currentField = ""
                case "\n":
                    currentRow.append(currentField)
                    rows.append(currentRow)
                    currentRow = []
                    currentField = ""
                case "\r":
                    break
                default:
                    currentField.append(c)
                }
            }
            i += 1
        }
        if !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append(currentField)
            rows.append(currentRow)
        }
        return rows.filter { !($0.count == 1 && $0[0].isEmpty) }
    }
}
