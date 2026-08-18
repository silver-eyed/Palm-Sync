import Foundation
import Testing
@testable import PalmSyncMac

@MainActor
private func makeStore() -> AppStore {
    AppStore.preview
}

private func writeTempFile(_ contents: String, extension ext: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("contact-import-test-\(UUID().uuidString).\(ext)")
    try contents.write(to: url, atomically: true, encoding: .utf8)
    return url
}

struct ContactFileImporterTests {
    @Test func parsesCSVWithCombinedNameColumn() throws {
        let csv = """
        Name,Company,Phone,Email
        Ana Pereira,Acme,+1 555-0101,ana@example.com
        Carlos Mendes,,+1 555-0202,carlos@example.com
        """
        let url = try writeTempFile(csv, extension: "csv")
        let parsed = try ContactFileImporter.parse(fileURL: url)

        #expect(parsed.count == 2)
        #expect(parsed[0].name == "Ana Pereira")
        #expect(parsed[0].company == "Acme")
        #expect(parsed[0].phone == "+1 555-0101")
        #expect(parsed[1].company == nil)
    }

    @Test func parsesCSVWithFirstLastNameColumns() throws {
        let csv = """
        First Name,Last Name,E-mail Address
        Maria,Silva,maria@example.com
        """
        let url = try writeTempFile(csv, extension: "csv")
        let parsed = try ContactFileImporter.parse(fileURL: url)

        #expect(parsed.count == 1)
        #expect(parsed[0].name == "Maria Silva")
        #expect(parsed[0].email == "maria@example.com")
    }

    @Test func parsesCSVWithQuotedFieldsContainingCommas() throws {
        let csv = """
        Name,Company,Phone,Email
        "Doe, John","Acme, Inc.",555-0101,john@example.com
        """
        let url = try writeTempFile(csv, extension: "csv")
        let parsed = try ContactFileImporter.parse(fileURL: url)

        #expect(parsed.count == 1)
        #expect(parsed[0].name == "Doe, John")
        #expect(parsed[0].company == "Acme, Inc.")
    }

    @Test func parsesMultipleVCards() throws {
        let vcf = """
        BEGIN:VCARD
        VERSION:3.0
        FN:Ana Pereira
        ORG:Acme;
        TEL;TYPE=CELL:+1 555-0101
        EMAIL:ana@example.com
        END:VCARD
        BEGIN:VCARD
        VERSION:3.0
        N:Mendes;Carlos;;;
        EMAIL:carlos@example.com
        END:VCARD
        """
        let url = try writeTempFile(vcf, extension: "vcf")
        let parsed = try ContactFileImporter.parse(fileURL: url)

        #expect(parsed.count == 2)
        #expect(parsed[0].name == "Ana Pereira")
        #expect(parsed[0].company == "Acme")
        #expect(parsed[0].phone == "+1 555-0101")
        #expect(parsed[1].name == "Carlos Mendes")
        #expect(parsed[1].email == "carlos@example.com")
    }

    @Test func throwsOnEmptyFile() throws {
        let url = try writeTempFile("Name,Email\n", extension: "csv")
        #expect(throws: (any Error).self) {
            try ContactFileImporter.parse(fileURL: url)
        }
    }

    @Test func throwsOnUnsupportedExtension() throws {
        let url = try writeTempFile("hello", extension: "json")
        #expect(throws: (any Error).self) {
            try ContactFileImporter.parse(fileURL: url)
        }
    }

    @MainActor
    @Test func importContactsFileAddsNewContactsAndDedupesOnReimport() throws {
        let store = makeStore()
        let baseline = store.contacts.count

        let csv = """
        Name,Phone,Email
        New Person,555-1234,new@example.com
        """
        let url = try writeTempFile(csv, extension: "csv")

        store.importContactsFile(from: url)
        #expect(store.contacts.count == baseline + 1)
        #expect(store.contacts.contains { $0.name == "New Person" && $0.email == "new@example.com" })

        // Re-importing the same file should update in place, not duplicate.
        store.importContactsFile(from: url)
        #expect(store.contacts.count == baseline + 1)
    }
}
