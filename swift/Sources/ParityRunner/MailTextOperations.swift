import HTMLText

let mailTextOperations: [Operation] = [
    Operation("mail.html") { (input: HTMLInput) in
        HTMLAnswer(
            text: PlainText.fromHTML(input.html), stripped: PlainText.strippingHiddenMarkup(input.html))
    },
    Operation("mail.tidy") { (input: TextValue) in TextValue(text: PlainText.tidy(input.text)) },
]

private struct HTMLInput: Decodable {
    let html: String
}

private struct HTMLAnswer: Encodable {
    let text: String
    let stripped: String
}

private struct TextValue: Codable {
    let text: String
}
