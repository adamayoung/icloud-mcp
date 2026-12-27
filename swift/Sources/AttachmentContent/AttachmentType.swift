import Foundation

/// Works out what an attachment really is.
enum AttachmentType {
    static let images: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]

    /// The type to treat the data as. The bytes win for the formats that can be recognised, since
    /// senders often label a PDF or photo `application/octet-stream`; then the declared type; then
    /// the file extension.
    static func effective(_ data: Data, from source: AttachmentSource) -> String {
        if let recognised = recognise(data) { return recognised }
        let declared = source.mimeType?.lowercased().prefix { $0 != ";" }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let declared, !declared.isEmpty, !generic.contains(declared) {
            // A declared PDF or image that doesn't look like one is broken; say so rather than guess.
            return declared == "image/jpg" ? "image/jpeg" : declared
        }
        let name = source.filename?.lowercased() ?? ""
        guard let dot = name.lastIndex(of: ".") else { return "application/octet-stream" }
        return byExtension[String(name[name.index(after: dot)...])] ?? "application/octet-stream"
    }

    static func isText(_ type: String) -> Bool {
        type.hasPrefix("text/") || text.contains(type) || type.hasSuffix("+xml") || type.hasSuffix("+json")
    }

    static func isHTML(_ type: String) -> Bool {
        type == "text/html" || type == "application/xhtml+xml"
    }

    private static func recognise(_ data: Data) -> String? {
        if data.starts(with: "%PDF-".utf8) { return "application/pdf" }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if data.starts(with: "GIF8".utf8) { return "image/gif" }
        if data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WEBP".utf8) { return "image/webp" }
        return nil
    }

    private static let generic: Set<String> = [
        "application/octet-stream", "application/x-download", "binary/octet-stream",
    ]

    private static let text: Set<String> = [
        "application/json", "application/xml", "application/javascript", "application/x-yaml",
        "application/yaml", "application/x-sh", "application/sql", "application/rtf", "image/svg+xml",
    ]

    private static let byExtension: [String: String] = [
        "pdf": "application/pdf",
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "heic": "image/heic",
        "heif": "image/heif",
        "tif": "image/tiff",
        "tiff": "image/tiff",
        "txt": "text/plain",
        "md": "text/markdown",
        "csv": "text/csv",
        "tsv": "text/tab-separated-values",
        "html": "text/html",
        "htm": "text/html",
        "ics": "text/calendar",
        "vcf": "text/vcard",
        "json": "application/json",
        "xml": "application/xml",
        "yaml": "application/yaml",
        "yml": "application/yaml",
        "log": "text/plain",
        "svg": "image/svg+xml",
        "eml": "message/rfc822",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "zip": "application/zip",
    ]
}
