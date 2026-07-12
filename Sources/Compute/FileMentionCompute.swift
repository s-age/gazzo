import Foundation
import Contract

// MARK: - FileMentionCompute — the composer's `@`-mention fuzzy scoring
//
// fzf-v2 / nucleo style non-contiguous ("subsequence") matching: the query's
// characters must appear in `relativePath` in order, but not necessarily
// adjacent. No I/O, no kernel — `Infrastructure.Files.listFiles` already read
// the listing this scores.
//
// Two paths:
//   - empty query (or "." / "./") → the top-level-listing special case: skip
//     fuzzy matching entirely and return the cwd's direct children (the
//     intended UX — bare "@" browses from the cwd rather than matching nothing).
//   - anything else → the DP subsequence matcher below, normalized to 0-1 and
//     capped at `maxResults`.

extension FileMentionCompute {
    /// The picker's hard cap — both paths respect it.
    static let maxResults = 15

    package func score(_ payload: FileMentionQueryPayload) -> [FileMentionMatch] {
        let trimmed = payload.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." || trimmed == "./" {
            return Self.topLevelListing(payload.files)
        }
        return Self.fuzzyMatches(payload.files, query: trimmed)
    }

    package func resolveNavigation(_ payload: FileMentionRawQueryPayload) -> FileMentionNavigation {
        Self.resolveNavigation(cwd: URL(fileURLWithPath: payload.cwd, isDirectory: true), rawQuery: payload.rawQuery)
    }

    package func applyDisplayPrefix(_ payload: FileMentionPrefixPayload) -> [FileMentionMatch] {
        payload.matches.map { match in
            FileMentionMatch(
                file: WorkspaceFile(relativePath: payload.prefix + match.file.relativePath, isDirectory: match.file.isDirectory),
                score: match.score
            )
        }
    }

    // MARK: - Navigation (`..`/absolute `@`-paths stepping outside the cwd)
    //
    // "@../other-repo/README" must mention a sibling repo's file even
    // though the ordinary within-cwd listing structurally can't see it — the
    // bug this unblocks. Split `rawQuery` on "/" (never trimmed — a leading/
    // trailing separator carries meaning here, unlike `score`'s whitespace
    // trim) and walk it component by component:
    //   - exact-equality check (`first == ".."`, never `hasPrefix("..")`) so a
    //     real filename like "..hidden-file" is never misdetected as
    //     navigation — only a component that IS ".." (or the empty component
    //     from a leading "/") triggers this path at all.
    //   - leading ".." components hop `root` up via `deletingLastPathComponent`
    //     (never string-manipulated — symlink-correct); a leading "/" instead
    //     starts `root` at "/" and drops the empty first component.
    //   - trailing ".."/"." components fold into MORE hops / are dropped,
    //     landing on an EMPTY final segment (browse mode) — shell-Tab-completion
    //     parity: "../.." must browse root's up-two-levels listing, not
    //     fuzzy-match the literal string ".." against it.
    //   - `displayPrefix` is reconstructed canonically (repeated "../", single
    //     "/" separators) rather than sliced verbatim out of `rawQuery` — it
    //     collapses redundant "//" but preserves whether the user typed a
    //     relative or absolute form (".." stays ".."-relative, "/" stays
    //     absolute — the two are never converted into each other).

    private static func resolveNavigation(cwd: URL, rawQuery: String) -> FileMentionNavigation {
        guard !rawQuery.isEmpty else { return .withinCwd(query: rawQuery) }

        let parts = rawQuery.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first, first == ".." || first.isEmpty else {
            return .withinCwd(query: rawQuery)
        }

        let absolute = first.isEmpty
        var root = absolute ? URL(fileURLWithPath: "/") : cwd
        var index = 0
        var hopCount = 0
        if absolute {
            index = 1
        } else {
            while index < parts.count, parts[index] == ".." {
                root = root.deletingLastPathComponent()
                hopCount += 1
                index += 1
            }
        }

        var remaining = Array(parts[index...])
        while let last = remaining.last, last == ".." || last == "." {
            if last == ".." {
                root = root.deletingLastPathComponent()
                hopCount += 1
            }
            remaining.removeLast()
        }

        let finalSegmentQuery = remaining.last ?? ""
        let confirmed = remaining.isEmpty ? [] : Array(remaining.dropLast())
        for segment in confirmed where !segment.isEmpty {
            root = root.appendingPathComponent(segment)
        }

        var displayPrefix = absolute ? "/" : String(repeating: "../", count: hopCount)
        if !confirmed.isEmpty {
            displayPrefix += confirmed.joined(separator: "/") + "/"
        }

        return .navigated(root: root, displayPrefix: displayPrefix, finalSegmentQuery: finalSegmentQuery)
    }

    // MARK: - Top-level listing (empty / "." query)

    /// Direct children of the cwd (no `/` in their relative path), directories
    /// first, then localized-alphabetical — the natural "browse from here"
    /// order for a bare `@`. `score` carries no real match strength here; it
    /// is filled with a stable, order-preserving value so a caller that always
    /// sorts by score descending renders the same order this function chose.
    private static func topLevelListing(_ files: [WorkspaceFile]) -> [FileMentionMatch] {
        let topLevel = files.filter { !$0.relativePath.contains("/") }
        let sorted = topLevel.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory && !rhs.isDirectory }
            return lhs.relativePath.localizedStandardCompare(rhs.relativePath) == .orderedAscending
        }
        let capped = Array(sorted.prefix(maxResults))
        let lastIndex = capped.count - 1
        return capped.enumerated().map { index, file in
            FileMentionMatch(file: file, score: lastIndex > 0 ? Double(lastIndex - index) / Double(lastIndex) : 1.0)
        }
    }

    // MARK: - Fuzzy subsequence matching

    private static func fuzzyMatches(_ files: [WorkspaceFile], query: String) -> [FileMentionMatch] {
        // Smart case: any uppercase character in the query makes the whole
        // match case-sensitive; an all-lowercase query ignores case.
        let smartCase = query.contains { $0.isUppercase }
        let needle = Array(smartCase ? query : query.lowercased())
        guard !needle.isEmpty else { return [] }
        let maxPossible = maxPossibleScore(needleCount: needle.count)
        guard maxPossible > 0 else { return [] }

        var matches: [FileMentionMatch] = []
        for file in files {
            let haystack = Array(smartCase ? file.relativePath : file.relativePath.lowercased())
            guard let raw = subsequenceScore(needle: needle, haystack: haystack) else { continue }
            var normalized = raw / maxPossible
            if isTestPath(file.relativePath) { normalized -= testPathPenalty }
            matches.append(FileMentionMatch(file: file, score: max(0, min(1, normalized))))
        }
        return Array(
            matches.sorted { lhs, rhs in
                lhs.score == rhs.score
                    ? lhs.file.relativePath.localizedStandardCompare(rhs.file.relativePath) == .orderedAscending
                    : lhs.score > rhs.score
            }
            .prefix(maxResults)
        )
    }

    // Scoring constants — fzf-v2 / nucleo inspired, not a byte-for-byte port.
    private static let matchWeight = 1.0
    private static let consecutiveBonus = 1.0
    private static let boundaryBonus = 0.8
    private static let camelCaseBonus = 0.7
    private static let firstCharBonus = 1.0
    /// Per-haystack-character decay applied while searching for the *next*
    /// needle character — the gap penalty: two matches separated by a long
    /// run of unmatched characters score lower than the same two matches
    /// adjacent to each other, all else equal.
    private static let gapDecay = 0.02
    private static let testPathPenalty = 0.08

    /// Best-alignment subsequence score (a small DP, the "fzy"/fzf-v2 shape):
    /// `matched[i][j]` = best score of matching `needle[0..<i]` against a
    /// prefix of `haystack` ending with `needle[i-1]` landing exactly on
    /// `haystack[j-1]`; `best[i][j]` = best score of matching `needle[0..<i]`
    /// somewhere within `haystack[0..<j]` (not required to land on `j-1`),
    /// decaying slightly per skipped haystack character while still placing
    /// needle characters (the gap penalty). The final score is the best
    /// `matched[n][j]` over every `j` — the needle can finish anywhere in the
    /// haystack; trailing characters after the last match must not keep
    /// decaying a score that has already finished matching. `nil` when
    /// `needle` is not a subsequence of `haystack` at all.
    private static func subsequenceScore(needle: [Character], haystack: [Character]) -> Double? {
        let n = needle.count, m = haystack.count
        guard n <= m, n > 0 else { return n == 0 ? 0 : nil }
        let unreachable = -Double.greatestFiniteMagnitude
        var matched = Array(repeating: Array(repeating: unreachable, count: m + 1), count: n + 1)
        var best = Array(repeating: Array(repeating: 0.0, count: m + 1), count: n + 1)
        for i in 1...n { best[i][0] = unreachable }

        var finished = unreachable
        for i in 1...n {
            for j in 1...m {
                if needle[i - 1] == haystack[j - 1] {
                    let bonus = positionBonus(haystack: haystack, at: j - 1)
                    let fresh = best[i - 1][j - 1] > unreachable ? best[i - 1][j - 1] + matchWeight + bonus : unreachable
                    let consecutive = matched[i - 1][j - 1] > unreachable
                        ? matched[i - 1][j - 1] + matchWeight + consecutiveBonus
                        : unreachable
                    matched[i][j] = max(fresh, consecutive)
                }
                best[i][j] = max(best[i][j - 1] - gapDecay, matched[i][j])
                if i == n { finished = max(finished, matched[i][j]) }
            }
        }
        return finished > unreachable ? finished : nil
    }

    /// The bonus for a haystack character landing at `index` (0-based),
    /// independent of which needle character it is: the very first character
    /// of the string (boundary + first-char), right after a path
    /// separator/word-boundary punctuation mark, or a camelCase transition
    /// (lowercase → uppercase). Consecutive-run scoring is handled by the
    /// caller (`matched` vs `best`), not here.
    private static func positionBonus(haystack: [Character], at index: Int) -> Double {
        if index == 0 { return boundaryBonus + firstCharBonus }
        let previous = haystack[index - 1]
        if isWordBoundary(previous) { return boundaryBonus }
        let current = haystack[index]
        if previous.isLowercase, current.isUppercase { return camelCaseBonus }
        return 0
    }

    private static func isWordBoundary(_ character: Character) -> Bool {
        "/_-. ".contains(character)
    }

    /// Upper bound of `subsequenceScore`: every needle character matches
    /// consecutively, starting at the haystack's very first position (the
    /// boundary + first-char bonus, then the per-character consecutive
    /// bonus for every character after the first).
    private static func maxPossibleScore(needleCount: Int) -> Double {
        guard needleCount > 0 else { return 0 }
        return matchWeight * Double(needleCount)
            + consecutiveBonus * Double(needleCount - 1)
            + boundaryBonus + firstCharBonus
    }

    /// Whether any path component names a test directory — a light penalty
    /// (not an exclusion) so an equally-strong match under `src/` still
    /// outranks its `tests/` mirror.
    private static func isTestPath(_ relativePath: String) -> Bool {
        let markers: Set<String> = ["test", "tests", "__tests__", "spec", "specs"]
        return relativePath.lowercased().split(separator: "/").contains { markers.contains(String($0)) }
    }
}
