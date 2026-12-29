import Foundation
import TestSupport
import Testing

@testable import AttachmentContent

@Suite struct AttachmentTypeTests {
    let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])

    @Test func trustsRecognisableBytesOverAGenericOrWrongLabel() {
        let generic = AttachmentSource(filename: "x.bin", mimeType: "application/octet-stream")
        #expect(AttachmentType.effective(png, from: generic) == "image/png")
        #expect(
            AttachmentType.effective(Data("%PDF-1.4".utf8), from: .init(mimeType: "text/plain"))
                == "application/pdf")
        #expect(AttachmentType.effective(Data("RIFF1234WEBP".utf8), from: .init()) == "image/webp")
    }

    @Test func fallsBackToTheDeclaredTypeThenTheExtension() {
        let text = Data("a,b\n1,2".utf8)
        func type(_ filename: String?, _ mimeType: String?) -> String {
            AttachmentType.effective(text, from: .init(filename: filename, mimeType: mimeType))
        }
        #expect(type("x", "text/csv") == "text/csv")
        #expect(type("x", "Text/CSV; charset=utf-8") == "text/csv")
        #expect(type("x", "image/jpg") == "image/jpeg")
        #expect(type("data.CSV", "application/octet-stream") == "text/csv")
        #expect(type(nil, nil) == "application/octet-stream")
        #expect(type("trailing.", "") == "application/octet-stream")
    }
}

@Suite struct AttachmentConverterTests {
    let converter = AttachmentConverter()

    func convertedText(
        _ data: Data, _ source: AttachmentSource, maxCharacters: Int = 1000
    ) async throws -> ConvertedAttachment.Text {
        let result = try await converter.convert(data, from: source, maxCharacters: maxCharacters)
        guard case .text(let text) = result else { throw AttachmentError("Expected text") }
        return text
    }

    func message(_ data: Data, _ source: AttachmentSource) async -> String? {
        do {
            _ = try await converter.convert(data, from: source, maxCharacters: 1000)
            return nil
        } catch {
            return (error as? AttachmentError)?.message
        }
    }

    @Test func returnsImagesAsTheyAre() async throws {
        let png = try Data(contentsOf: RepoPaths.fixtures.appending(path: "attachment/dot.png"))
        let result = try await converter.convert(png, from: .init(filename: "a.bin"), maxCharacters: 10)
        #expect(result == .image(.init(mimeType: "image/png", data: png)))
    }

    @Test func decodesTextInItsCharsetAndConvertsHTML() async throws {
        let notes = AttachmentSource(filename: "notes.txt", mimeType: "text/plain", charset: "iso-8859-1")
        #expect(try await convertedText(Data([0x43, 0x61, 0x66, 0xE9]), notes).text == "Café")
        let page = AttachmentSource(filename: "p.html", mimeType: "text/html", charset: "no-such-charset")
        let html = try await convertedText(Data("<h1>Agenda</h1><p>Item <b>one</b></p>".utf8), page)
        #expect(html.text == "Agenda\n\nItem one")
        #expect(html.mimeType == "text/html" && html.format == .text && html.pages == nil)
    }

    @Test func cutsLongTextAndSaysSo() async throws {
        let source = AttachmentSource(mimeType: "text/plain")
        let long = try await convertedText(
            Data(String(repeating: "x", count: 500).utf8), source, maxCharacters: 100)
        #expect(long.characters == 500 && long.truncated && long.text.count == 100)
        let emoji = try await convertedText(Data("ab😀c".utf8), source, maxCharacters: 3)
        #expect(emoji.text == "ab" && emoji.truncated && emoji.characters == 5)
        let exact = try await convertedText(Data("ab😀".utf8), source, maxCharacters: 4)
        #expect(exact.text == "ab😀" && !exact.truncated)
    }

    @Test func refusesWhatItCannotShowWithTheReason() async {
        let heic = await message(Data("x".utf8), .init(filename: "IMG_1.HEIC", mimeType: "image/heic"))
        #expect(heic?.hasPrefix("\"IMG_1.HEIC\" is a image/heic image") == true)
        let mail = await message(Data("x".utf8), .init(mimeType: "message/rfc822"))
        #expect(mail == "This attachment is an attached email, which can't be read yet.")
        let zip = await message(Data("PK".utf8), .init(filename: "a.zip"))
        #expect(zip?.contains("is application/zip, which can't be read yet. Supported:") == true)
    }

    @Test func refusesWhatIsTooBig() async {
        let image = Data([0xFF, 0xD8, 0xFF]) + Data(count: AttachmentLimits.maxImageBytes)
        #expect(
            await message(image, .init())
                == "The image is 5.0 MB, over the 5.0 MB that can be shown to a model.")
        let text = await message(Data(count: AttachmentLimits.maxBytes + 1), .init(mimeType: "text/plain"))
        #expect(text?.contains("over the 10.0 MB limit") == true)
        #expect(AttachmentLimits.describe(bytes: 1000) == "1000 B")
        #expect(AttachmentLimits.describe(bytes: 1536) == "1.5 KB")
    }
}

/// Only a Mac may go without `pdftotext`. On Linux, where the server runs, its tests fail when it is missing.
private enum PDFToText {
    #if os(Linux)
        static let mayRun = true
    #else
        static let mayRun = ["/usr/local/bin", "/usr/bin", "/bin", "/opt/homebrew/bin"].contains {
            FileManager.default.isExecutableFile(atPath: "\($0)/pdftotext")
        }
    #endif
}

/// These run the real `pdftotext`, so poppler-utils has to be installed.
@Suite(.enabled(if: PDFToText.mayRun, "Needs pdftotext: brew install poppler")) struct PDFTests {
    let converter = AttachmentConverter()

    func convert(_ data: Data) async throws -> ConvertedAttachment.Text {
        let result = try await converter.convert(
            data, from: .init(mimeType: "application/pdf"), maxCharacters: 1000)
        guard case .text(let text) = result else { throw AttachmentError("Expected text") }
        return text
    }

    @Test func extractsTextPageByPage() async throws {
        let file = RepoPaths.fixtures.appending(path: "attachment/one-page.pdf")
        let one = try await convert(try Data(contentsOf: file))
        #expect(one.text == "--- Page 1 ---\nInvoice 42 total 99 GBP")
        #expect(one.pages == 1 && one.format == .pdfText && !one.truncated && one.note == nil)

        let three = try await convert(PDF.make(pages: ["One", "", "Three"]))
        #expect(three.text == "--- Page 1 ---\nOne\n\n--- Page 2 ---\n\n\n--- Page 3 ---\nThree")
        #expect(three.pages == 3)
    }

    @Test func notesAPDFWithoutText() async throws {
        let scan = try await convert(PDF.make(pages: [""]))
        #expect(scan.note?.contains("no text layer") == true)
    }

    @Test func saysWhyAPDFCannotBeRead() async {
        let damaged = AttachmentError("The PDF could not be read: it looks damaged or is not really a PDF.")
        await #expect(throws: damaged) { try await convert(Data("not a pdf".utf8)) }
        // More than a pipe holds, to a program that gives up without reading it all.
        await #expect(throws: damaged) { try await convert(Data("%PDF-".utf8) + Data(count: 9_000_000)) }
        await #expect(
            throws: AttachmentError("The PDF is password protected, so its text could not be read.")
        ) {
            try await convert(PDF.locked)
        }
    }
}

/// What the converter does when the program itself misbehaves, using scripts in its place.
@Suite struct PDFProgramTests {
    func withProgram<T>(_ script: String, _ body: (String) async throws -> T) async throws -> T {
        let file = FileManager.default.temporaryDirectory.appending(path: "pdf-\(UUID().uuidString).sh")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await body(file.path)
    }

    func pages(
        _ script: String, input: Data = Data("x".utf8), timeLimit: Duration = .seconds(20),
        maxOutput: Int = 100_000
    ) async throws -> [String] {
        try await withProgram(script) {
            try await PDFTextExtractor(program: $0, timeLimit: timeLimit, maxOutputBytes: maxOutput).pages(
                of: input)
        }
    }

    @Test func stopsAProgramThatTakesTooLong() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: AttachmentError("The PDF is too complicated to read its text.")) {
            try await pages("exec sleep 30", timeLimit: .milliseconds(300))
        }
        #expect(clock.now - start < .seconds(10))
    }

    @Test func stopsAProgramThatWritesTooMuch() async {
        await #expect(throws: AttachmentError("The PDF holds too much text to read.")) {
            try await pages("exec yes")
        }
    }

    @Test func survivesAProgramThatEndsWithoutReading() async throws {
        #expect(try await pages("printf 'a\\014'", input: Data(count: 9_000_000)) == ["a"])
    }

    @Test func readsEverythingAProgramWroteBeforeItEnded() async throws {
        let text = try await pages("head -c 3000000 /dev/zero; printf '\\014'", maxOutput: 4_000_000)
        #expect(text.first?.utf8.count == 3_000_000)
    }

    @Test func survivesAFloodOfComplaints() async throws {
        #expect(try await pages("head -c 5000000 /dev/zero >&2; printf 'a\\014'") == ["a"])
    }

    @Test func aMissingProgramIsNotTheAttachmentsFault() async {
        await #expect(throws: PDFReaderMissing()) {
            try await PDFTextExtractor(program: "no-such-pdftotext").pages(of: Data())
        }
    }

    @Test func givesTheProgramNoSecretsOrOpenFiles() async throws {
        setenv("ATTACHMENT_TEST_SECRET", "hunter2", 1)
        // A descriptor that a program started carelessly would inherit.
        // Its number is one the shell doesn't use for files of its own, such as 3 and 255.
        let original = open("/dev/null", O_RDONLY)
        let descriptor = fcntl(original, F_DUPFD, 100)
        defer {
            close(original)
            close(descriptor)
        }
        try #require(descriptor >= 100)
        let output = try await pages("env; for f in /dev/fd/*; do echo \"$f\"; done; printf '\\014'")
        let text = try #require(output.first)
        #expect(text.contains("LC_ALL=C.UTF-8"))
        #expect(!text.contains("hunter2"))
        #expect(!text.split(separator: "\n").contains("/dev/fd/\(descriptor)"))
    }

    // macOS has no memory limit to set.
    #if os(Linux)
        @Test func limitsMemory() async throws {
            #expect(try await pages("ulimit -v; printf '\\014'").first?.hasPrefix("524288") == true)
        }
    #endif
}

/// Makes small PDFs.
enum PDF {
    static func make(pages: [String]) -> Data {
        var objects = [
            "<</Type/Catalog/Pages 2 0 R>>",
            "<</Type/Pages/Count \(pages.count)/Kids[\(pages.indices.map { "\(4 + $0 * 2) 0 R" }.joined(separator: " "))]>>",
            "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>",
        ]
        for (index, text) in pages.enumerated() {
            let content = text.isEmpty ? "" : "BT /F1 12 Tf 72 720 Td (\(text)) Tj ET"
            objects.append(
                "<</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Resources<</Font<</F1 3 0 R>>>>/Contents \(5 + index * 2) 0 R>>"
            )
            objects.append("<</Length \(content.utf8.count)>>stream\n\(content)\nendstream")
        }
        var file = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(file.utf8.count)
            file += "\(index + 1) 0 obj\(object)endobj\n"
        }
        let table = file.utf8.count
        file += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { file += String(format: "%010d 00000 n \n", offset) }
        file += "trailer<</Root 1 0 R/Size \(objects.count + 1)>>\nstartxref\n\(table)\n%%EOF"
        return Data(file.utf8)
    }

    /// Needs a password to open.
    static let locked = Data(base64Encoded: lockedBase64) ?? Data()
    private static let lockedBase64 = """
        JVBERi0xLjQKJeLjz9MKMSAwIG9iago8PAovUHJvZHVjZXIgPGE3YmJmMjZkMWE+Cj4+CmVuZG9iagoyIDAgb2JqCjw8Ci9UeXBl\
        IC9QYWdlcwovQ291bnQgMQovS2lkcyBbIDQgMCBSIF0KPj4KZW5kb2JqCjMgMCBvYmoKPDwKL1R5cGUgL0NhdGFsb2cKL1BhZ2Vz\
        IDIgMCBSCi9PdXRsaW5lcyA3IDAgUgo+PgplbmRvYmoKNCAwIG9iago8PAovVHlwZSAvUGFnZQovTWVkaWFCb3ggWyAwIDAgMzAw\
        IDE0NCBdCi9Db250ZW50cyA1IDAgUgovUmVzb3VyY2VzIDw8Ci9Gb250IDw8Ci9GMSA2IDAgUgo+Pgo+PgovUGFyZW50IDIgMCBS\
        Cj4+CmVuZG9iago1IDAgb2JqCjw8Ci9MZW5ndGggNTQKPj4Kc3RyZWFtCpQbIr39pgUZvzxjZ4AO9jfOXRMpVSbGmSIfo5t4ojsw\
        2g+BIKb1XbKQAqhwa9JUL92nHy+DVQplbmRzdHJlYW0KZW5kb2JqCjYgMCBvYmoKPDwKL1R5cGUgL0ZvbnQKL1N1YnR5cGUgL1R5\
        cGUxCi9CYXNlRm9udCAvSGVsdmV0aWNhCj4+CmVuZG9iago3IDAgb2JqCjw8Cj4+CmVuZG9iago4IDAgb2JqCjw8Ci9WIDIKL1Ig\
        MwovTGVuZ3RoIDEyOAovUCA0Mjk0OTY3MjkyCi9GaWx0ZXIgL1N0YW5kYXJkCi9PIDw1M2VlM2FmNjExMmY1MmFmMTZlMTExOWFk\
        ZTBkODMyODgyZDY4ZGJjZjRjYjQzMjUzODE0NWM1N2E0MTNkMGMwPgovVSA8NjlmNGE4MGEzOGMxYjM4NDA5NmJlZmVmMTBmZmY0\
        OGYyOGJmNGU1ZTRlNzU4YTQxNjQwMDRlNTZmZmZhMDEwOD4KPj4KZW5kb2JqCnhyZWYKMCA5CjAwMDAwMDAwMDAgNjU1MzUgZiAK\
        MDAwMDAwMDAxNSAwMDAwMCBuIAowMDAwMDAwMDU5IDAwMDAwIG4gCjAwMDAwMDAxMTggMDAwMDAgbiAKMDAwMDAwMDE4MyAwMDAw\
        MCBuIAowMDAwMDAwMzExIDAwMDAwIG4gCjAwMDAwMDA0MTUgMDAwMDAgbiAKMDAwMDAwMDQ4NSAwMDAwMCBuIAowMDAwMDAwNTA2\
        IDAwMDAwIG4gCnRyYWlsZXIKPDwKL1NpemUgOQovUm9vdCAzIDAgUgovSW5mbyAxIDAgUgovSUQgWyA8MzkzNTMwNjU2MTMxMzkz\
        NTY1MzAzMzY0Mzc2NjM5NjQ2NTYxMzY2MjM2NjE2MTYxNjUzOTM0MzQzMjYyNjU2Mz4gPDM5MzUzMDY1NjEzMTM5MzU2NTMwMzM2\
        NDM3NjYzOTY0NjU2MTM2NjIzNjYxNjE2MTY1MzkzNDM0MzI2MjY1NjM+IF0KL0VuY3J5cHQgOCAwIFIKPj4Kc3RhcnR4cmVmCjcy\
        MQolJUVPRgo=
        """
}
