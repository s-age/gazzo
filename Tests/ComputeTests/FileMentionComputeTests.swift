import Foundation
import Testing
import Contract
import Compute

// MARK: - Fixture listing
//
// A small synthetic workspace listing — no fixture files on disk needed,
// `FileMentionCompute.score` is a pure function of `[WorkspaceFile]`.

private func file(_ relativePath: String, isDirectory: Bool = false) -> WorkspaceFile {
    WorkspaceFile(relativePath: relativePath, isDirectory: isDirectory)
}

private let workspace: [WorkspaceFile] = [
    file("Sources"),
    file("Sources", isDirectory: true),
    file("Sources/App"),
    file("Sources/App", isDirectory: true),
    file("Sources/App/GazzoApp.swift"),
    file("Sources/Compute", isDirectory: true),
    file("Sources/Compute/HistoryCompute.swift"),
    file("Sources/Compute/FileMentionCompute.swift"),
    file("Tests", isDirectory: true),
    file("Tests/ComputeTests", isDirectory: true),
    file("Tests/ComputeTests/HistoryComputeTests.swift"),
    file("README.md"),
    file("Package.swift"),
]

private func score(_ query: String, in files: [WorkspaceFile] = workspace) -> [FileMentionMatch] {
    FileMentionCompute().score(FileMentionQueryPayload(files: files, query: query))
}

// MARK: - Empty / top-level query

@Test func emptyQueryReturnsOnlyTopLevelEntriesDirectoriesFirst() {
    let matches = score("")
    // Top-level-only: no "Sources/App/…" or "Tests/ComputeTests/…" entries.
    #expect(matches.allSatisfy { !$0.file.relativePath.contains("/") })
    #expect(Set(matches.map(\.file.relativePath)) == ["Sources", "Tests", "README.md", "Package.swift"])
    // Directories before files.
    let directoryFlags = matches.map(\.file.isDirectory)
    let firstFileIndex = directoryFlags.firstIndex(of: false) ?? directoryFlags.count
    #expect(directoryFlags[..<firstFileIndex].allSatisfy { $0 })
}

@Test func dotQueryIsTreatedTheSameAsAnEmptyQuery() {
    #expect(score(".").map(\.file.relativePath) == score("").map(\.file.relativePath))
    #expect(score("./").map(\.file.relativePath) == score("").map(\.file.relativePath))
}

@Test func topLevelListingIsCappedAtFifteenAndOrderedByDescendingScore() {
    let manyTopLevel = (0..<30).map { file("file\($0).txt") }
    let matches = score("", in: manyTopLevel)
    #expect(matches.count == 15)
    #expect(matches == matches.sorted { $0.score > $1.score })
}

// MARK: - Fuzzy matching

@Test func exactFilenameMatchScoresNearThePerfectTop() throws {
    let matches = score("HistoryCompute.swift")
    let top = try #require(matches.first)
    #expect(top.file.relativePath == "Sources/Compute/HistoryCompute.swift")
    #expect(top.score > 0.8)
}

@Test func nonContiguousSubsequenceStillMatches() {
    // "hcs" is a subsequence of "HistoryCompute.swift" (H..C..S..) but not of
    // "GazzoApp.swift" or "README.md".
    let matches = score("hcs")
    #expect(matches.contains { $0.file.relativePath == "Sources/Compute/HistoryCompute.swift" })
}

@Test func queryThatIsNotASubsequenceOfAnyPathMatchesNothing() {
    #expect(score("zzzznotpresentqqq").isEmpty)
}

@Test func matchesAreSortedByScoreDescending() throws {
    let matches = score("Compute")
    #expect(!matches.isEmpty)
    #expect(matches == matches.sorted { lhs, rhs in
        lhs.score == rhs.score
            ? lhs.file.relativePath < rhs.file.relativePath
            : lhs.score > rhs.score
    })
}

@Test func resultsAreCappedAtFifteen() {
    let manyFiles = (0..<50).map { file("src/module\($0)/target.swift") }
    let matches = score("target", in: manyFiles)
    #expect(matches.count == 15)
}

// MARK: - Smart case

@Test func lowercaseQueryMatchesCaseInsensitively() {
    let matches = score("gazzoapp")
    #expect(matches.contains { $0.file.relativePath == "Sources/App/GazzoApp.swift" })
}

@Test func queryWithUppercaseMatchesCaseSensitively() {
    // "GA" matches "GazzoApp.swift" (G, then a later A) case-sensitively...
    #expect(score("GA").contains { $0.file.relativePath == "Sources/App/GazzoApp.swift" })
    // ...but "ga" (no uppercase in the query — case-insensitive) still matches too.
    #expect(score("ga").contains { $0.file.relativePath == "Sources/App/GazzoApp.swift" })
    // A query whose case cannot appear in the exact positions required
    // case-sensitively (e.g. forcing a lowercase 'a' where only 'A' exists at
    // the relevant boundary) is still fine as long as *some* alignment works —
    // this asserts the smart-case rule doesn't accidentally ignore case for a
    // query that DOES contain uppercase.
    #expect(!score("GAZZOAPP").contains { $0.file.relativePath == "Sources/App/GazzoApp.swift" })
}

// MARK: - Boundary / camelCase bonuses

@Test func matchAtAPathSeparatorBoundaryOutscoresTheSameLettersMidWord() throws {
    let boundaryHit = try #require(score("App").first { $0.file.relativePath == "Sources/App" })
    let midWordHit = try #require(score("App", in: [file("Sources/wrApper.swift")]).first)
    // "App" lands right after a "/" in "Sources/App" (boundary bonus) vs.
    // mid-word in "wrApper.swift" (only a camelCase bonus, which is smaller)
    // — the boundary hit must score strictly higher for the same query.
    #expect(boundaryHit.score > midWordHit.score)
}

@Test func camelCaseTransitionBoostsAnAcronymStyleQuery() throws {
    // Both candidates contain 'H' and 'C' with a digit immediately before
    // each in the "plain" file (a digit triggers neither the boundary nor
    // the camelCase bonus) — only "HistoryCompute" has 'C' preceded by a
    // lowercase letter (the History|Compute camelCase transition).
    let camelFiles: [WorkspaceFile] = [file("Sources/HistoryCompute.swift"), file("Sources/x1H2C3zzz.swift")]
    let matches = score("HC", in: camelFiles)
    let camelScore = try #require(matches.first { $0.file.relativePath == "Sources/HistoryCompute.swift" }?.score)
    let plainScore = try #require(matches.first { $0.file.relativePath == "Sources/x1H2C3zzz.swift" }?.score)
    #expect(camelScore > plainScore)
}

// MARK: - Test-path penalty

@Test func anEquallyStrongMatchUnderATestDirectoryRanksBelowItsNonTestTwin() throws {
    let twins: [WorkspaceFile] = [
        file("Sources/Widget.swift"),
        file("Tests/Widget.swift"),
    ]
    let matches = score("Widget", in: twins)
    let sourceScore = try #require(matches.first { $0.file.relativePath == "Sources/Widget.swift" }?.score)
    let testScore = try #require(matches.first { $0.file.relativePath == "Tests/Widget.swift" }?.score)
    #expect(sourceScore > testScore)
}

// MARK: - Directory candidates

@Test func directoriesAreValidFuzzyCandidatesToo() {
    let matches = score("Compute")
    #expect(matches.contains { $0.file.relativePath == "Sources/Compute" && $0.file.isDirectory })
}

// MARK: - Non-ASCII filenames (Infrastructure's `git ls-files -z` handling)
//
// `Compute.FileMention.score` operates on whatever `relativePath` it is
// handed — this asserts the *scoring* half of "Japanese filenames are
// matchable" in isolation: given the real (unescaped) characters
// `WorkspaceFileStore` hands it, a query typed in the same script must
// fuzzy-match. `WorkspaceFileStoreTests` covers the other half (that the
// store hands out real characters, not a C-quoted/octal-escaped string).

@Test func aJapaneseQueryFuzzyMatchesAJapaneseFilename() {
    let matches = score("日本語", in: [file("日本語ファイル.txt"), file("別のファイル.txt")])
    #expect(matches.contains { $0.file.relativePath == "日本語ファイル.txt" })
    #expect(!matches.contains { $0.file.relativePath == "別のファイル.txt" })
}

@Test func scoresAreNormalizedToTheZeroToOneRange() {
    for match in score("Compute") {
        #expect(match.score >= 0 && match.score <= 1)
    }
    for match in score("") {
        #expect(match.score >= 0 && match.score <= 1)
    }
}

// MARK: - Navigation (`..`/absolute `@`-paths stepping outside the cwd)
//
// `@../sibling-project/.claude/rules/arch` must resolve to a file the ordinary
// within-cwd listing structurally can't see — `resolveNavigation` is the
// split that makes it possible. A fixed fake cwd throughout, built the same
// way `resolveNavigation`'s own payload-to-URL step does
// (`URL(fileURLWithPath:isDirectory:)`), so `deletingLastPathComponent`/
// `appendingPathComponent` chains compare structurally equal.

private let navCwd = URL(fileURLWithPath: "/Users/x/proj", isDirectory: true)

private func navigation(_ rawQuery: String, cwd: URL = navCwd) -> FileMentionNavigation {
    FileMentionCompute().resolveNavigation(FileMentionRawQueryPayload(cwd: cwd.path, rawQuery: rawQuery))
}

@Test func emptyRawQueryStaysWithinCwd() {
    #expect(navigation("") == .withinCwd(query: ""))
}

@Test func dotAndDotSlashRawQueriesStayWithinCwdUnchanged() {
    #expect(navigation(".") == .withinCwd(query: "."))
    #expect(navigation("./") == .withinCwd(query: "./"))
}

@Test func anOrdinaryRelativeRawQueryStaysWithinCwd() {
    #expect(navigation("src/App") == .withinCwd(query: "src/App"))
}

@Test func aFilenameStartingWithDotDotButNotExactlyDotDotIsNeverMisdetectedAsNavigation() {
    // The regression case exact-component-equality (not `hasPrefix("..")`)
    // guards against: a real filename like "..hidden-file" must not be
    // treated as a `..`-hop.
    #expect(navigation("..foo") == .withinCwd(query: "..foo"))
}

@Test func bareDotDotNavigatesOneLevelUpWithAnEmptyFinalSegment() {
    let expected = FileMentionNavigation.navigated(
        root: navCwd.deletingLastPathComponent(), displayPrefix: "../", finalSegmentQuery: ""
    )
    #expect(navigation("..") == expected)
}

@Test func trailingSlashAfterDotDotIsEquivalentToBareDotDot() {
    #expect(navigation("../") == navigation(".."))
}

@Test func dotDotSlashDotDotNavigatesTwoLevelsUpWithAnEmptyFinalSegment() {
    let expected = FileMentionNavigation.navigated(
        root: navCwd.deletingLastPathComponent().deletingLastPathComponent(),
        displayPrefix: "../../", finalSegmentQuery: ""
    )
    #expect(navigation("../..") == expected)
}

@Test func dotDotSlashNameNavigatesOneLevelUpWithThatNameAsTheFinalSegmentQuery() {
    let expected = FileMentionNavigation.navigated(
        root: navCwd.deletingLastPathComponent(), displayPrefix: "../", finalSegmentQuery: "sibling"
    )
    #expect(navigation("../sibling") == expected)
}

@Test func dotDotSlashNameSlashConfirmsThatSegmentWithAnEmptyFinalSegmentQuery() {
    let expected = FileMentionNavigation.navigated(
        root: navCwd.deletingLastPathComponent().appendingPathComponent("sibling"),
        displayPrefix: "../sibling/", finalSegmentQuery: ""
    )
    #expect(navigation("../sibling/") == expected)
}

@Test func aDeeperDotDotPathConfirmsEveryIntermediateSegmentAndLeavesTheLastOneAsTheQuery() {
    let expected = FileMentionNavigation.navigated(
        root: navCwd.deletingLastPathComponent()
            .appendingPathComponent("sibling")
            .appendingPathComponent(".claude")
            .appendingPathComponent("rules"),
        displayPrefix: "../sibling/.claude/rules/", finalSegmentQuery: "arch"
    )
    #expect(navigation("../sibling/.claude/rules/arch") == expected)
}

@Test func anAbsolutePathNavigatesFromRootConfirmingIntermediateSegments() {
    let expected = FileMentionNavigation.navigated(
        root: URL(fileURLWithPath: "/").appendingPathComponent("Users"),
        displayPrefix: "/Users/", finalSegmentQuery: "s-age"
    )
    #expect(navigation("/Users/s-age") == expected)
}

@Test func aBareSlashNavigatesToRootWithAnEmptyFinalSegment() {
    let expected = FileMentionNavigation.navigated(
        root: URL(fileURLWithPath: "/"), displayPrefix: "/", finalSegmentQuery: ""
    )
    #expect(navigation("/") == expected)
}

// MARK: - applyDisplayPrefix

@Test func applyDisplayPrefixPrependsThePrefixAndPreservesScoreAndIsDirectory() {
    let matches = [
        FileMentionMatch(file: file("arch.md"), score: 0.9),
        FileMentionMatch(file: file("rules", isDirectory: true), score: 0.4),
    ]
    let prefixed = FileMentionCompute().applyDisplayPrefix(
        FileMentionPrefixPayload(matches: matches, prefix: "../sibling/.claude/rules/")
    )
    #expect(prefixed.map(\.file.relativePath) == [
        "../sibling/.claude/rules/arch.md",
        "../sibling/.claude/rules/rules",
    ])
    #expect(prefixed.map(\.score) == matches.map(\.score))
    #expect(prefixed.map(\.file.isDirectory) == matches.map(\.file.isDirectory))
}
