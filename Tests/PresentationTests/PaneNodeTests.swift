import SwiftUI
import Testing
import Contract
@testable import Presentation

// The pure `PaneNode` tree logic — no kernel, no VM, same style as
// `ComposerKeymapTests.swift`: build a tree by hand, assert the pure
// decision. Each leaf holds a per-pane `TabGroup`.

/// A one-tab group showing that tab — the hand-built trees' common leaf
/// payload.
private func showing(_ id: SessionID) -> TabGroup {
    TabGroup(tabs: [id], active: id)
}

@Test func leavesWalksTheTreeInReadingOrder() {
    let a = PaneID()
    let b = PaneID()
    let c = PaneID()
    let tree = PaneNode.split(
        .horizontal,
        .leaf(a, showing("s1")),
        .split(.vertical, .leaf(b, .empty), .leaf(c, showing("s3")))
    )
    let ids = tree.leaves.map(\.0)
    #expect(ids == [a, b, c])
    #expect(tree.leaves.map(\.1) == [showing("s1"), .empty, showing("s3")])
}

@Test func groupOfDistinguishesNotFoundFromFoundInPlusMode() {
    let a = PaneID()
    let b = PaneID()
    let missing = PaneID()
    let tree = PaneNode.split(.horizontal, .leaf(a, showing("s1")), .leaf(b, .empty))
    #expect(tree.group(of: a) == showing("s1"))
    #expect(tree.group(of: b) == .empty) // found, "+" mode
    #expect(tree.group(of: missing) == nil) // not in the tree at all
}

@Test func updatingGroupTransformsOnlyTheNamedLeafAndIsANoOpWhenThePaneIDIsAbsent() {
    let a = PaneID()
    let b = PaneID()
    let missing = PaneID()
    let tree = PaneNode.split(.horizontal, .leaf(a, showing("s1")), .leaf(b, .empty))

    let updated = tree.updatingGroup(b) { group in
        var group = group
        group.tabs.append("s2")
        group.active = "s2"
        return group
    }
    #expect(updated.group(of: a) == showing("s1")) // untouched
    #expect(updated.group(of: b) == showing("s2"))

    let untouched = tree.updatingGroup(missing) { _ in showing("s9") }
    #expect(untouched == tree)
}

@Test func requiredSizeSumsWidthsAcrossAHorizontalSplitAndTakesTheTallerHeight() {
    let tree = PaneNode.split(.horizontal, .leaf(PaneID(), showing("s1")), .leaf(PaneID(), showing("s2")))
    let size = tree.requiredSize
    #expect(size.width == PaneNode.leafMinSize.width * 2 + PaneNode.dividerThickness)
    #expect(size.height == PaneNode.leafMinSize.height)
}

@Test func requiredSizeSumsHeightsAcrossAVerticalSplitAndTakesTheWiderWidth() {
    let tree = PaneNode.split(.vertical, .leaf(PaneID(), showing("s1")), .leaf(PaneID(), showing("s2")))
    let size = tree.requiredSize
    #expect(size.width == PaneNode.leafMinSize.width)
    #expect(size.height == PaneNode.leafMinSize.height * 2 + PaneNode.dividerThickness)
}

@Test func requiredSizeComposesAcrossNestedSplits() {
    // A horizontal split whose right child is itself a vertical split of two
    // leaves: overall width is the left leaf plus the (single, widest) right
    // column, height is the taller of (left leaf) vs. (the right column's
    // summed height).
    let tree = PaneNode.split(
        .horizontal,
        .leaf(PaneID(), showing("s1")),
        .split(.vertical, .leaf(PaneID(), showing("s2")), .leaf(PaneID(), showing("s3")))
    )
    let rightColumn = CGSize(
        width: PaneNode.leafMinSize.width,
        height: PaneNode.leafMinSize.height * 2 + PaneNode.dividerThickness
    )
    let expected = CGSize(
        width: PaneNode.leafMinSize.width + rightColumn.width + PaneNode.dividerThickness,
        height: max(PaneNode.leafMinSize.height, rightColumn.height)
    )
    #expect(tree.requiredSize == expected)
}

// MARK: - Splitting: axis derivation, ordering, fresh identity

@Test func splittingATopEdgeGoesVerticalAndPutsTheNewPaneFirst() {
    let leaf = PaneID()
    let tree = PaneNode.leaf(leaf, showing("s1"))
    let result = tree.splitting(leaf, edge: .top)
    guard case .split(.vertical, .leaf(let firstID, let firstGroup), .leaf(let secondID, let secondGroup)) = result?.tree else {
        Issue.record("expected a vertical split")
        return
    }
    #expect(firstID == result?.newPaneID) // new pane leads
    #expect(firstGroup == .empty) // the new pane opens in "+" mode
    #expect(secondID == leaf) // the original pane keeps its identity…
    #expect(secondGroup == showing("s1")) // …and its whole tab group
}

@Test func splittingABottomEdgeGoesVerticalAndPutsTheNewPaneSecond() {
    let leaf = PaneID()
    let tree = PaneNode.leaf(leaf, showing("s1"))
    let result = tree.splitting(leaf, edge: .bottom)
    guard case .split(.vertical, .leaf(let firstID, let firstGroup), .leaf(let secondID, let secondGroup)) = result?.tree else {
        Issue.record("expected a vertical split")
        return
    }
    #expect(firstID == leaf)
    #expect(firstGroup == showing("s1"))
    #expect(secondID == result?.newPaneID)
    #expect(secondGroup == .empty)
}

@Test func splittingALeftEdgeGoesHorizontalAndPutsTheNewPaneFirst() {
    let leaf = PaneID()
    let tree = PaneNode.leaf(leaf, showing("s1"))
    let result = tree.splitting(leaf, edge: .left)
    guard case .split(.horizontal, .leaf(let firstID, _), .leaf(let secondID, _)) = result?.tree else {
        Issue.record("expected a horizontal split")
        return
    }
    #expect(firstID == result?.newPaneID)
    #expect(secondID == leaf)
}

@Test func splittingARightEdgeGoesHorizontalAndPutsTheNewPaneSecond() {
    let leaf = PaneID()
    let tree = PaneNode.leaf(leaf, showing("s1"))
    let result = tree.splitting(leaf, edge: .right)
    guard case .split(.horizontal, .leaf(let firstID, _), .leaf(let secondID, _)) = result?.tree else {
        Issue.record("expected a horizontal split")
        return
    }
    #expect(firstID == leaf)
    #expect(secondID == result?.newPaneID)
}

@Test func splittingMintsAFreshPaneIDDistinctFromEveryExistingOne() {
    let a = PaneID()
    let b = PaneID()
    let tree = PaneNode.split(.horizontal, .leaf(a, showing("s1")), .leaf(b, showing("s2")))
    let result = tree.splitting(a, edge: .right)
    #expect(result != nil)
    let newPaneID = result!.newPaneID
    #expect(newPaneID != a)
    #expect(newPaneID != b)
    // The split only touched `a`'s leaf — `b`'s leaf is untouched, the new
    // pane opens in "+" mode, and the old leaf keeps its own group.
    #expect(result!.tree.group(of: b) == showing("s2"))
    #expect(result!.tree.group(of: a) == showing("s1"))
    #expect(result!.tree.group(of: newPaneID) == .empty)
}

@Test func splittingAPaneIDNotInTheTreeReturnsNil() {
    let a = PaneID()
    let missing = PaneID()
    let tree = PaneNode.leaf(a, showing("s1"))
    #expect(tree.splitting(missing, edge: .right) == nil)
}

// MARK: - Collapsing: sibling promotion, nil on the sole root leaf

@Test func collapsingTheSoleRootLeafIsNil() {
    let tree = PaneNode.leaf(PaneID(), showing("s1"))
    #expect(tree.leaves.count == 1)
    #expect(tree.collapsing(tree.leaves[0].0) == nil)
}

@Test func collapsingOneOfTwoLeavesPromotesItsSibling() {
    let a = PaneID()
    let b = PaneID()
    let tree = PaneNode.split(.horizontal, .leaf(a, showing("s1")), .leaf(b, showing("s2")))
    let collapsedA = tree.collapsing(a)
    #expect(collapsedA == .leaf(b, showing("s2")))
    let collapsedB = tree.collapsing(b)
    #expect(collapsedB == .leaf(a, showing("s1")))
}

@Test func collapsingALeafDeepInAThreeLeafTreePromotesItsImmediateSiblingSubtree() {
    let a = PaneID()
    let b = PaneID()
    let c = PaneID()
    // a | (b / c) — a horizontal split whose right child is a vertical split
    // of b and c.
    let tree = PaneNode.split(
        .horizontal,
        .leaf(a, showing("s1")),
        .split(.vertical, .leaf(b, showing("s2")), .leaf(c, showing("s3")))
    )

    // Collapsing `b` promotes `c`'s leaf into the inner split's slot — the
    // outer split survives, now pairing `a` directly with `c`.
    let collapsedB = tree.collapsing(b)
    #expect(collapsedB == .split(.horizontal, .leaf(a, showing("s1")), .leaf(c, showing("s3"))))

    // Collapsing `a` promotes the WHOLE right subtree (the inner split of b
    // and c) into the outer split's slot — the outer split disappears
    // entirely, leaving just that inner subtree.
    let collapsedA = tree.collapsing(a)
    #expect(collapsedA == .split(.vertical, .leaf(b, showing("s2")), .leaf(c, showing("s3"))))
}

@Test func collapsingAPaneIDNotInTheTreeReturnsNil() {
    let a = PaneID()
    let missing = PaneID()
    let tree = PaneNode.split(.horizontal, .leaf(a, showing("s1")), .leaf(PaneID(), showing("s2")))
    #expect(tree.collapsing(missing) == nil)
}

// MARK: - canSplit: the pane-count cap and the size budget

@Test func canSplitRefusesPastThePaneCap() {
    // Build a tree at exactly `maxPaneCount` leaves, then confirm one more
    // split is refused purely on the count cap, independent of available
    // size.
    let a = PaneID()
    var tree = PaneNode.leaf(a, showing("s1"))
    var lastNewID = a
    for _ in 0..<(PaneNode.maxPaneCount - 1) {
        let result = tree.splitting(lastNewID, edge: .right)!
        tree = result.tree
        lastNewID = result.newPaneID
    }
    #expect(tree.leaves.count == PaneNode.maxPaneCount)
    #expect(!tree.canSplit(lastNewID, edge: .right, availableSize: CGSize(width: 100_000, height: 100_000)))
}

@Test func canSplitRefusesWhenTheResultWouldNotFitTheAvailableSize() {
    let a = PaneID()
    let tree = PaneNode.leaf(a, showing("s1"))
    // A horizontal split needs 2×320 + 6pt divider — anything narrower must
    // be refused.
    #expect(!tree.canSplit(a, edge: .right, availableSize: CGSize(width: 500, height: 400)))
    #expect(tree.canSplit(a, edge: .right, availableSize: CGSize(width: 646, height: 400)))
}
