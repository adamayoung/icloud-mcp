import AttachmentContent
import Foundation
import Testing

struct FakeConverter: AttachmentConverting {
    func convert(_ data: Data, from source: AttachmentSource, maxCharacters: Int) async throws
        -> ConvertedAttachment
    {
        guard data.count <= AttachmentLimits.maxBytes else { throw AttachmentError("Too big") }
        let text = String(decoding: data, as: UTF8.self)
        return .text(
            .init(
                mimeType: source.mimeType ?? "text/plain", format: .text,
                text: String(text.prefix(maxCharacters)),
                characters: text.count, truncated: text.count > maxCharacters))
    }
}

@Test func aConverterReturnsTextCutAtTheLimit() async throws {
    let converter: any AttachmentConverting = FakeConverter()
    let source = AttachmentSource(filename: "notes.txt", mimeType: "text/plain")
    let result = try await converter.convert(Data("hello world".utf8), from: source, maxCharacters: 5)
    guard case .text(let text) = result else {
        Issue.record("Expected text")
        return
    }
    #expect(text.text == "hello")
    #expect(text.truncated && text.characters == 11)
    #expect(AttachmentLimits.maxBytes == 10 * 1024 * 1024)
    #expect(AttachmentLimits.maxImageBytes == 5 * 1024 * 1024)
}
