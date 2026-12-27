/// How mail text is made readable. The functions belong to `HTMLText`; they are passed in so that
/// tests can see exactly what reached them.
struct MailText: Sendable {
    /// HTML as tidied plain text.
    var fromHTML: @Sendable (String) -> String
    /// Normalises line endings and drops invisible padding and runs of blank lines.
    var tidy: @Sendable (String) -> String
    /// Drops comments, styles, scripts and embedded image data from HTML source.
    var strippingHiddenMarkup: @Sendable (String) -> String
}

extension String {
    /// Cuts to at most `max` UTF-16 units, which is how the limits have always been counted,
    /// without splitting a surrogate pair.
    func truncated(toUTF16 max: Int) -> (text: String, truncated: Bool) {
        let units = utf16
        guard units.count > max else { return (self, false) }
        var end = units.index(units.startIndex, offsetBy: Swift.max(0, max))
        // An index inside a surrogate pair has no place in the string: step back to the pair's start.
        while end > units.startIndex, end.samePosition(in: unicodeScalars) == nil {
            end = units.index(before: end)
        }
        return (String(self[..<end]), true)
    }
}
