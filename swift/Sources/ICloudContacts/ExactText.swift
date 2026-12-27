import ContentLineKit

/// Text compared and trimmed scalar by scalar.
///
/// Swift's `==` calls "é" and "e" plus a combining accent equal, and joins a line break into one
/// character. A card holds bytes, so whether an edit changes anything has to be decided on those.
struct ExactText: Equatable {
    /// Values in a fixed order, so two of them compare position by position.
    var values: [String?]

    init(_ values: [String?]) { self.values = values }

    static func == (left: ExactText, right: ExactText) -> Bool {
        left.values.elementsEqual(right.values) { $0.hasSameText(as: $1) }
    }
}

extension String {
    func hasSameText(as other: String) -> Bool { utf8.elementsEqual(other.utf8) }

    /// Without white space at either end, or nil when nothing is left.
    var trimmedOrNil: String? {
        let scalars = unicodeScalars
        guard let first = scalars.firstIndex(where: { !$0.isJavaScriptWhitespace }),
            let last = scalars.lastIndex(where: { !$0.isJavaScriptWhitespace })
        else { return nil }
        return String(scalars[first...last])
    }
}

extension String? {
    func hasSameText(as other: String?) -> Bool {
        switch (self, other) {
        case (nil, nil): true
        case (let left?, let right?): left.hasSameText(as: right)
        default: false
        }
    }
}
