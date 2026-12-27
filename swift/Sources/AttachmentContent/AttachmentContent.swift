public import Foundation

/// What is known about an attachment before converting it.
public struct AttachmentSource: Sendable, Equatable {
    public var filename: String?
    /// The MIME type the sender declared, lower case, without parameters.
    public var mimeType: String?
    /// The charset declared for a text attachment, if any.
    public var charset: String?

    public init(
        filename: String? = nil,
        mimeType: String? = nil,
        charset: String? = nil
    ) {
        self.filename = filename
        self.mimeType = mimeType
        self.charset = charset
    }
}

/// The limits on attachment content.
public enum AttachmentLimits {
    /// Most bytes of one attachment that are downloaded or converted.
    public static let maxBytes = 10 * 1024 * 1024
    /// Most bytes of an image that can be shown to a model.
    public static let maxImageBytes = 5 * 1024 * 1024
    public static let defaultCharacters = 50_000
    public static let maxCharacters = 200_000
}

/// An attachment in a form a model can read. The content is untrusted sender data.
public enum ConvertedAttachment: Sendable, Equatable {
    /// A PNG, JPEG, GIF or WebP image, as it is.
    case image(Image)
    /// Text from a text format, HTML or a PDF's text layer.
    case text(Text)

    public struct Image: Sendable, Equatable {
        /// The type the bytes were recognised as, which wins over what the sender declared.
        public var mimeType: String
        public var data: Data

        public init(mimeType: String, data: Data) {
            self.mimeType = mimeType
            self.data = data
        }
    }

    public struct Text: Sendable, Equatable {
        public enum Format: String, Sendable, Equatable {
            case text
            case pdfText = "pdf-text"
        }

        public var mimeType: String
        public var format: Format
        /// The text, cut at the character limit.
        public var text: String
        /// Length of the whole text before it was cut.
        public var characters: Int
        public var truncated: Bool
        /// Pages of a PDF.
        public var pages: Int?
        /// Something the reader should know, such as a PDF having no text layer.
        public var note: String?

        public init(
            mimeType: String,
            format: Format,
            text: String,
            characters: Int,
            truncated: Bool,
            pages: Int? = nil,
            note: String? = nil
        ) {
            self.mimeType = mimeType
            self.format = format
            self.text = text
            self.characters = characters
            self.truncated = truncated
            self.pages = pages
            self.note = note
        }
    }
}

/// An attachment cannot be read: too big, or a format that is not supported. The message is safe
/// to show.
public struct AttachmentError: Error, Sendable, Equatable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// Turns attachment bytes into an image or text. Mail and calendar only hand over bytes.
public protocol AttachmentConverting: Sendable {
    /// Throws ``AttachmentError`` for content over ``AttachmentLimits`` or in an unsupported format.
    func convert(
        _ data: Data,
        from source: AttachmentSource,
        maxCharacters: Int
    ) async throws -> ConvertedAttachment
}
