public import Foundation

/// Where things are in the checkout, for tests that read files shared with the TypeScript tests.
public enum RepoPaths {
    /// The Swift package folder, `swift/`.
    public static let package: URL = URL(filePath: #filePath)
        .deletingLastPathComponent()  // Tests/TestSupport
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // swift

    /// The repository root, which holds both `src/` and `swift/`.
    public static let repoRoot: URL = package.deletingLastPathComponent()

    /// Fixtures shared by the TypeScript and Swift tests: `test/fixtures/` at the repository root.
    public static let fixtures: URL = repoRoot.appending(path: "test/fixtures", directoryHint: .isDirectory)

    /// The package's `Sources/` folder.
    public static let sources: URL = package.appending(path: "Sources", directoryHint: .isDirectory)
}
