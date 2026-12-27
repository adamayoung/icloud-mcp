public import Foundation

/// What to look for across every folder in scope.
public struct AllFoldersSearch: Sendable, Equatable {
    public var since: Date?
    public var before: Date?
    public var from: String?
    public var to: String?
    public var subject: String?
    public var text: String?
    public var unreadOnly: Bool
    public var flaggedOnly: Bool
    public var limit: Int
    public var offset: Int
    /// Only search these folder paths. Overrides the default Trash and Junk exclusion.
    public var folders: [String]?
    /// Skip these folders and everything under them.
    public var excludeFolders: [String]
    public var includeTrashAndJunk: Bool
    /// Stop starting new folders after this long and return what was found so far.
    public var timeBudget: Duration

    /// Most IMAP connections one search uses, the caller's own included (approved by Adam).
    public static let maxConnections = 10
    /// Long enough for a slow day at iCloud, with room left before MCP clients give up at 60 seconds.
    public static let defaultTimeBudgetSeconds = 40
    /// Most matches merged from one folder; a folder with more reports only its newest.
    public static let maxMatchesPerFolder = 500

    public init(
        since: Date? = nil,
        before: Date? = nil,
        from: String? = nil,
        to: String? = nil,
        subject: String? = nil,
        text: String? = nil,
        unreadOnly: Bool = false,
        flaggedOnly: Bool = false,
        limit: Int,
        offset: Int = 0,
        folders: [String]? = nil,
        excludeFolders: [String] = [],
        includeTrashAndJunk: Bool = false,
        timeBudget: Duration = .seconds(AllFoldersSearch.defaultTimeBudgetSeconds)
    ) {
        self.since = since
        self.before = before
        self.from = from
        self.to = to
        self.subject = subject
        self.text = text
        self.unreadOnly = unreadOnly
        self.flaggedOnly = flaggedOnly
        self.limit = limit
        self.offset = offset
        self.folders = folders
        self.excludeFolders = excludeFolders
        self.includeTrashAndJunk = includeTrashAndJunk
        self.timeBudget = timeBudget
    }
}

/// A message and the folder it was found in.
public struct FolderMessage: Sendable, Equatable {
    public var folder: String
    public var summary: MessageSummary

    public init(
        folder: String,
        summary: MessageSummary
    ) {
        self.folder = folder
        self.summary = summary
    }
}

/// A page of matches across folders, with what was and was not searched.
public struct AllFoldersSearchResult: Sendable, Equatable {
    /// Matches across every folder searched (a lower bound when `complete` is false).
    public var total: Int
    public var offset: Int
    public var limit: Int
    public var nextOffset: Int?
    public var messages: [FolderMessage]
    /// True when every folder in scope was searched and nothing was capped.
    public var complete: Bool
    public var foldersSearched: Int
    /// Folders in scope that had nothing that could match, so were not opened.
    public var foldersSkippedEmpty: Int
    /// In scope but not reached before the time budget ran out.
    public var foldersNotSearched: NotSearched
    /// Folders whose search failed.
    public var failedFolders: [String]
    /// Paths given in `folders` that do not exist or cannot hold messages.
    public var unknownFolders: [String]
    /// Folders with more matches than were merged.
    public var cappedFolders: [CappedFolder]
    /// IMAP connections that searched folders.
    public var connections: Int
    public var elapsed: Duration
    public var note: String?

    public struct NotSearched: Sendable, Equatable {
        public var count: Int
        /// How many, grouped by top-level folder.
        public var topLevel: [TopLevel]

        public struct TopLevel: Sendable, Equatable {
            public var folder: String
            public var count: Int

            public init(folder: String, count: Int) {
                self.folder = folder
                self.count = count
            }
        }

        public init(count: Int = 0, topLevel: [TopLevel] = []) {
            self.count = count
            self.topLevel = topLevel
        }
    }

    public struct CappedFolder: Sendable, Equatable {
        public var folder: String
        public var matches: Int

        public init(folder: String, matches: Int) {
            self.folder = folder
            self.matches = matches
        }
    }

    public init(
        total: Int,
        offset: Int,
        limit: Int,
        nextOffset: Int? = nil,
        messages: [FolderMessage],
        complete: Bool,
        foldersSearched: Int,
        foldersSkippedEmpty: Int,
        foldersNotSearched: NotSearched,
        failedFolders: [String],
        unknownFolders: [String],
        cappedFolders: [CappedFolder],
        connections: Int,
        elapsed: Duration,
        note: String? = nil
    ) {
        self.total = total
        self.offset = offset
        self.limit = limit
        self.nextOffset = nextOffset
        self.messages = messages
        self.complete = complete
        self.foldersSearched = foldersSearched
        self.foldersSkippedEmpty = foldersSkippedEmpty
        self.foldersNotSearched = foldersNotSearched
        self.failedFolders = failedFolders
        self.unknownFolders = unknownFolders
        self.cappedFolders = cappedFolders
        self.connections = connections
        self.elapsed = elapsed
        self.note = note
    }
}
