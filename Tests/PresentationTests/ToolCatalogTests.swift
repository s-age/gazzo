import Foundation
import Testing
import Contract

// MARK: - ToolCatalog.effective (the settings tools tab's derivation)
//
// A pure Contract function, `ModelCatalog.effective`'s tools twin — testable
// with hand-built user-tool lists, no store or kernel.

@Test func effectiveWithNoUserToolsIsTheBuiltinList() {
    #expect(ToolCatalog.effective(userTools: []) == ToolCatalog.builtin)
}

@Test func effectiveAppendsUserToolsAfterTheBuiltinsInStoredOrder() {
    let catalog = ToolCatalog.effective(
        userTools: ["mcp__gazzo__ask_permission", "Bash(git *)"]
    )

    #expect(Array(catalog.prefix(ToolCatalog.builtin.count)) == ToolCatalog.builtin)
    #expect(Array(catalog.suffix(2)) == ["mcp__gazzo__ask_permission", "Bash(git *)"])
}

@Test func effectiveDropsDuplicatesFirstOccurrenceWinning() {
    // A user entry naming a builtin must not double its completion row, and
    // a user list with its own repeats keeps only the first.
    let catalog = ToolCatalog.effective(
        userTools: ["Bash", "mcp__gazzo__ask_choice", "mcp__gazzo__ask_choice"]
    )

    #expect(catalog == ToolCatalog.builtin + ["mcp__gazzo__ask_choice"])
    #expect(catalog.filter { $0 == "Bash" }.count == 1)
}
