import Testing

@testable import App

@Test func serverIsNamed() {
    #expect(App.name == "icloud-mcp")
}
