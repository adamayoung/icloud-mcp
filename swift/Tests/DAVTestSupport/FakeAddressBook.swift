public import DAVKit
import Foundation
import Synchronization

/// A fake iCloud address book named `card`, with the addresses and answers the TypeScript tests use.
/// A PUT honours If-Match and If-None-Match as iCloud does, stores the card and changes its ETag.
public final class FakeAddressBook: Sendable {
    public static let root = "https://contacts.icloud.com/"
    public static let principal = "https://contacts.icloud.com/123456/principal/"
    public static let home = "https://p42-contacts.icloud.com/123456/carddav/"
    public static let book = home + "card/"

    public struct Card: Sendable, Equatable {
        public var data: String
        public var etag: String? = "\"etag-1\""
    }

    public let iCloud: FakeICloud
    private let state: State

    /// `routes` answer before the address book does.
    public init(_ cards: [String: String] = Cards.all, routes: [FakeICloud.Route] = []) {
        let state = State(cards.mapValues { Card(data: $0) })
        self.state = state
        iCloud = FakeICloud(
            routes: routes + [
                FakeICloud.route("PROPFIND", Self.root, FakeICloud.xml(Self.principalAnswer)),
                FakeICloud.route("PROPFIND", Self.principal, FakeICloud.xml(Self.homeAnswer)),
                FakeICloud.route("PROPFIND", Self.home, FakeICloud.xml(Self.booksAnswer)),
                { state.answer($0) },
            ])
    }

    public var requests: [DAVRequest] { iCloud.requests }
    public var puts: [DAVRequest] { requests.filter { $0.method == "PUT" } }

    public subscript(name: String) -> Card? {
        get { state.cards.withLock { $0[name] } }
        set { state.cards.withLock { $0[name] = newValue } }
    }

    private final class State: Sendable {
        let cards: Mutex<[String: Card]>

        init(_ cards: [String: Card]) { self.cards = Mutex(cards) }

        func answer(_ request: DAVRequest) -> DAVResponse? {
            let url = request.url.absoluteString
            guard url.hasPrefix(book) else { return nil }
            return cards.withLock { cards in
                switch request.method {
                case "PROPFIND": FakeICloud.xml(members(cards.keys.sorted()))
                case "REPORT": FakeICloud.xml(report(cards, FakeICloud.body(request)))
                case "PUT": Self.put(request, name: String(url.dropFirst(book.count)), in: &cards)
                default: nil
                }
            }
        }

        private static func put(
            _ request: DAVRequest, name: String, in cards: inout [String: Card]
        ) -> DAVResponse {
            let stored = cards[name]
            if let match = request.headers["If-Match"], match != stored?.etag {
                return DAVResponse(status: 412)
            }
            if request.headers["If-None-Match"] == "*", stored != nil { return DAVResponse(status: 412) }
            cards[name] = Card(data: FakeICloud.body(request), etag: "\"etag-2\"")
            return DAVResponse(status: stored == nil ? 201 : 204, headers: ["etag": "\"etag-2\""])
        }
    }

    // MARK: Answers

    private static func response(_ href: String, _ properties: String) -> String {
        "<response><href>\(href)</href>\(FakeICloud.ok(properties))</response>"
    }

    private static let principalAnswer = FakeICloud.multistatus(
        response("/", "<current-user-principal><href>/123456/principal/</href></current-user-principal>"))

    /// iCloud writes the home with an explicit port.
    private static let homeAnswer = FakeICloud.multistatus(
        response(
            "/123456/principal/",
            "<card:addressbook-home-set><href>https://p42-contacts.icloud.com:443/123456/carddav/</href>"
                + "</card:addressbook-home-set>"))

    private static let bookType = "<resourcetype><collection/><card:addressbook/></resourcetype>"

    private static let booksAnswer = FakeICloud.multistatus(
        response("/123456/carddav/", "<resourcetype><collection/></resourcetype>")
            + response("/123456/carddav/card/", bookType))

    private static func members(_ names: [String]) -> String {
        FakeICloud.multistatus(
            response("/123456/carddav/card/", bookType)
                + names.map { response("/123456/carddav/card/\($0)", "<resourcetype/>") }.joined())
    }

    private static func report(_ cards: [String: Card], _ body: String) -> String {
        FakeICloud.multistatus(
            cards.sorted { $0.key < $1.key }
                .filter { body.contains("<d:href>/123456/carddav/card/\($0.key)</d:href>") }
                .map { name, card in
                    response(
                        "/123456/carddav/card/\(name)",
                        (card.etag.map { "<getetag>\(escaped($0))</getetag>" } ?? "")
                            + "<card:address-data>\(escaped(card.data))</card:address-data>")
                }
                .joined())
    }

    /// As iCloud does it: markup characters, plus every CR as `&#13;`.
    private static func escaped(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\r": out += "&#13;"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
