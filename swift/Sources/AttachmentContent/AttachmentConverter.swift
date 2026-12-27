import Charsets
public import Foundation
import HTMLText

/// Shows images as they are, text formats and HTML as text, and PDFs as the text in them.
public struct AttachmentConverter: AttachmentConverting {
    private let pdfs: PDFTextExtractor

    public init() {
        self.init(pdfs: PDFTextExtractor())
    }

    init(pdfs: PDFTextExtractor) {
        self.pdfs = pdfs
    }

    public func convert(
        _ data: Data,
        from source: AttachmentSource,
        maxCharacters: Int
    ) async throws -> ConvertedAttachment {
        try AttachmentLimits.check(size: data.count)
        let type = AttachmentType.effective(data, from: source)

        if AttachmentType.images.contains(type) {
            guard data.count <= AttachmentLimits.maxImageBytes else {
                throw AttachmentError(
                    "The image is \(AttachmentLimits.describe(bytes: data.count)), over the "
                        + "\(AttachmentLimits.describe(bytes: AttachmentLimits.maxImageBytes)) "
                        + "that can be shown to a model.")
            }
            return .image(.init(mimeType: type, data: data))
        }
        if type == "application/pdf" {
            return .text(pdfText(try await pdfs.pages(of: data), maxCharacters: maxCharacters))
        }
        guard AttachmentType.isHTML(type) || AttachmentType.isText(type) else {
            throw AttachmentError(Self.unsupportedMessage(type: type, filename: source.filename))
        }
        let decoded = TextDecoder.decode(data, charset: source.charset)
        let text = AttachmentType.isHTML(type) ? PlainText.fromHTML(decoded) : PlainText.tidy(decoded)
        return .text(.init(mimeType: type, format: .text, whole: text, maxCharacters: maxCharacters))
    }

    private func pdfText(_ pages: [String], maxCharacters: Int) -> ConvertedAttachment.Text {
        let tidied = pages.map(PlainText.tidy)
        let whole = tidied.enumerated().map { "--- Page \($0.offset + 1) ---\n\($0.element)" }
            .joined(separator: "\n\n")
        var text = ConvertedAttachment.Text(
            mimeType: "application/pdf", format: .pdfText, whole: whole, maxCharacters: maxCharacters)
        text.pages = pages.count
        if tidied.allSatisfy(\.isEmpty) {
            text.note = "This PDF has no text layer (it is probably a scan), so there is no text to show."
        }
        return text
    }

    private static func unsupportedMessage(type: String, filename: String?) -> String {
        let name = filename.map { "\"\($0)\"" } ?? "This attachment"
        switch type {
        case "image/heic", "image/heif", "image/tiff":
            return "\(name) is a \(type) image, which can't be shown yet: only PNG, JPEG, GIF and WebP can."
        case "message/rfc822":
            return "\(name) is an attached email, which can't be read yet."
        default:
            return "\(name) is \(type), which can't be read yet. Supported: images (PNG, JPEG, GIF, WebP), "
                + "PDFs (as text) and text formats (plain text, HTML, CSV, JSON, XML, calendar and contact files)."
        }
    }
}

extension AttachmentLimits {
    /// Refuses an attachment over the limit. Call it with the declared size before downloading.
    public static func check(size: Int, limit: Int = maxBytes) throws(AttachmentError) {
        guard size > limit else { return }
        throw AttachmentError(
            "The attachment is at least \(describe(bytes: size)), over the \(describe(bytes: limit)) limit, "
                + "so it was not downloaded.")
    }

    /// Bytes as a size people read, such as "4.2 MB".
    public static func describe(bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let (size, unit) =
            bytes < 1024 * 1024
            ? (Double(bytes) / 1024, "KB") : (Double(bytes) / (1024 * 1024), "MB")
        return String(format: "%.1f %@", size, unit)
    }
}

extension ConvertedAttachment.Text {
    /// Cuts `whole` at the limit. Lengths count UTF-16 units, as the TypeScript server's do.
    init(mimeType: String, format: Format, whole: String, maxCharacters: Int) {
        let units = whole.utf16
        var end =
            units.index(units.startIndex, offsetBy: max(0, maxCharacters), limitedBy: units.endIndex)
            ?? units.endIndex
        // Never half of a character outside the basic plane.
        if end < units.endIndex, UTF16.isTrailSurrogate(units[end]) { end = units.index(before: end) }
        self.init(
            mimeType: mimeType,
            format: format,
            text: String(decoding: units[..<end], as: UTF16.self),
            characters: units.count,
            truncated: end < units.endIndex
        )
    }
}
