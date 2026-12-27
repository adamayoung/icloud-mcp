import HTMLText

extension MailText {
    /// The real text functions, from `HTMLText`.
    static let live = MailText(
        fromHTML: { PlainText.fromHTML($0) },
        tidy: { PlainText.tidy($0) },
        strippingHiddenMarkup: { PlainText.strippingHiddenMarkup($0) }
    )
}
