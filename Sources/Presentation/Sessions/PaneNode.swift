import SwiftUI
import Contract

/// Identity for one tile of the session pane tree — minted fresh at launch
/// and on every split; stable across a pane's own lifetime otherwise.
/// SwiftUI view identity (`PaneTreeView`), the
/// `startComposers` cache key, and `SessionsViewModel.focusedPaneID` all key
/// off this.
package struct PaneID: Hashable {
    let raw = UUID()

    package init() {}
}

/// Which edge of a pane a drag-and-drop split targets (the gesture is wired
/// in `SessionPaneView`). The edge decides two things: the split `Axis`
/// (`.top`/`.bottom` → `.vertical`, stacked in a `VSplitView`; `.left`/
/// `.right` → `.horizontal`, side-by-side in an `HSplitView`) and which child
/// slot the freshly created pane takes — chosen for a consistent
/// left-to-right / top-to-bottom reading order: `.left`/`.top` put the NEW
/// pane first (leading), `.right`/`.bottom` put it second (trailing).
package enum DropEdge {
    case top, bottom, left, right

    var axis: Axis {
        switch self {
        case .top, .bottom: .vertical
        case .left, .right: .horizontal
        }
    }

    /// Whether the freshly split-in pane becomes the tree's leading
    /// (first-listed) child — see the type's doc comment for the ordering
    /// rule.
    var newPaneLeads: Bool {
        switch self {
        case .top, .left: true
        case .bottom, .right: false
        }
    }
}

/// One pane's own tab set (VSCode's "editor group") — each leaf of the pane
/// tree owns its own tab strip instead of the app owning one global strip.
/// `active == nil` is
/// the group's "+" (new-session) mode: the strip's fixed trailing "+" tab is
/// showing, whatever `tabs` it still holds stay open behind it.
///
/// Invariant (maintained by `SessionsViewModel`'s group mutations, checked by
/// tests): `active` is either `nil` or a member of `tabs`; `tabs` holds no
/// duplicates. `openTabs` is *derived* as the union of every group's `tabs`,
/// so "every visible session's id belongs to openTabs" holds structurally.
package struct TabGroup: Equatable {
    package var tabs: [SessionID]
    package var active: SessionID?

    package init(tabs: [SessionID] = [], active: SessionID? = nil) {
        self.tabs = tabs
        self.active = active
    }

    /// A fresh pane's group: no tabs, "+" mode showing.
    package static let empty = TabGroup()
}

/// The binary tree of visible session panes. A `.leaf` is one tile: its
/// `TabGroup` is that tile's own tab strip +
/// which tab is showing (`active == nil` = the "+" new-session setup card).
/// A `.split` divides one tile into two along `Axis`.
///
/// Deliberately no stored divider ratio: `HSplitView`/`VSplitView` on macOS
/// expose no API to read or write divider position, and every split/collapse
/// rebuilds the affected subtree (SwiftUI loses that subtree's view identity
/// regardless), so a stored ratio could never be honored — the divider always
/// resets to the default 50:50 after a mutation, and that is accepted rather
/// than worked around.
package indirect enum PaneNode: Equatable {
    case leaf(PaneID, TabGroup)
    case split(Axis, PaneNode, PaneNode)
}

package extension PaneNode {
    /// Every leaf in the tree, in reading (left-to-right / top-to-bottom)
    /// order.
    var leaves: [(PaneID, TabGroup)] {
        switch self {
        case .leaf(let id, let group):
            [(id, group)]
        case .split(_, let a, let b):
            a.leaves + b.leaves
        }
    }

    /// `paneID`'s tab group — `nil` when `paneID` isn't a leaf of this tree.
    func group(of paneID: PaneID) -> TabGroup? {
        for (id, group) in leaves where id == paneID { return group }
        return nil
    }

    /// Pure group update: a new tree with `paneID`'s group replaced by
    /// `transform`'s result. A no-op (structurally unchanged) copy when
    /// `paneID` isn't in the tree.
    func updatingGroup(_ paneID: PaneID, _ transform: (TabGroup) -> TabGroup) -> PaneNode {
        switch self {
        case .leaf(let id, let group) where id == paneID:
            .leaf(id, transform(group))
        case .leaf:
            self
        case .split(let axis, let a, let b):
            .split(axis, a.updatingGroup(paneID, transform), b.updatingGroup(paneID, transform))
        }
    }

    /// The fixed floor every leaf must keep (design's own constant) — nothing
    /// else in this file hardcodes it.
    static let leafMinSize = CGSize(width: 320, height: 200)
    /// A stand-in for the divider's own footprint — macOS exposes no API to
    /// read `HSplitView`/`VSplitView`'s real divider width, so this is just
    /// enough slack to keep `requiredSize` from under-budgeting a fresh split.
    static let dividerThickness: CGFloat = 6
    /// The hard cap on simultaneously visible panes — raised from the
    /// original 4 to support tmux-style tiling (4x4 at the extreme; the
    /// 320×200 leaf floor via `requiredSize` is the practical limiter on
    /// ordinary windows, so the cap is a runaway backstop more than a
    /// day-to-day bound).
    static let maxPaneCount = 16

    /// This subtree's required minimum size — a leaf needs `leafMinSize`; a
    /// `.horizontal` split (its two children sit side-by-side in an
    /// `HSplitView`) needs their widths summed plus one divider, and the
    /// taller child's height; `.vertical` is the transpose (heights summed
    /// plus one divider; the wider child's width). Used to check whether a
    /// *hypothetical* post-split tree would still fit the window — a pure
    /// property, it mutates nothing.
    var requiredSize: CGSize {
        switch self {
        case .leaf:
            Self.leafMinSize
        case .split(.horizontal, let a, let b):
            CGSize(
                width: a.requiredSize.width + b.requiredSize.width + Self.dividerThickness,
                height: max(a.requiredSize.height, b.requiredSize.height)
            )
        case .split(.vertical, let a, let b):
            CGSize(
                width: max(a.requiredSize.width, b.requiredSize.width),
                height: a.requiredSize.height + b.requiredSize.height + Self.dividerThickness
            )
        @unknown default:
            Self.leafMinSize
        }
    }

    /// Split `paneID`'s leaf into two: it keeps its current `TabGroup` in
    /// one child, a freshly minted pane (an empty group — the "+" mode)
    /// becomes the other; the caller assigns the new group's content
    /// (`updatingGroup`) when the split carries a dropped session. `edge`
    /// picks both the split `Axis` and which child is which (see `DropEdge`).
    /// `nil` when `paneID` isn't anywhere in this tree.
    func splitting(_ paneID: PaneID, edge: DropEdge) -> (tree: PaneNode, newPaneID: PaneID)? {
        switch self {
        case .leaf(let id, let group) where id == paneID:
            let newPaneID = PaneID()
            let existing = PaneNode.leaf(id, group)
            let fresh = PaneNode.leaf(newPaneID, .empty)
            let children = edge.newPaneLeads ? (fresh, existing) : (existing, fresh)
            return (.split(edge.axis, children.0, children.1), newPaneID)
        case .leaf:
            return nil
        case .split(let axis, let a, let b):
            if let (newA, newPaneID) = a.splitting(paneID, edge: edge) {
                return (.split(axis, newA, b), newPaneID)
            }
            if let (newB, newPaneID) = b.splitting(paneID, edge: edge) {
                return (.split(axis, a, newB), newPaneID)
            }
            return nil
        }
    }

    /// Collapse `paneID` out of the tree, promoting its sibling into the
    /// parent's position. `nil` when `paneID` has no parent — either it isn't
    /// in this tree, or it's the sole root leaf (nothing to collapse).
    func collapsing(_ paneID: PaneID) -> PaneNode? {
        switch self {
        case .leaf:
            return nil
        case .split(let axis, let a, let b):
            if case .leaf(let id, _) = a, id == paneID { return b }
            if case .leaf(let id, _) = b, id == paneID { return a }
            if let newA = a.collapsing(paneID) { return .split(axis, newA, b) }
            if let newB = b.collapsing(paneID) { return .split(axis, a, newB) }
            return nil
        }
    }

    /// Whether splitting `paneID` along `edge` would stay within budget: at
    /// most `maxPaneCount` leaves total afterward, and the resulting tree's
    /// `requiredSize` must still fit `availableSize`. Pure — the actual
    /// arithmetic lives in `requiredSize`/`splitting(_:edge:)`; this just
    /// applies the pass/fail rule a caller (the VM) needs before committing
    /// to a mutation.
    func canSplit(_ paneID: PaneID, edge: DropEdge, availableSize: CGSize) -> Bool {
        guard leaves.count < Self.maxPaneCount else { return false }
        guard let (tree, _) = splitting(paneID, edge: edge) else { return false }
        let required = tree.requiredSize
        return required.width <= availableSize.width && required.height <= availableSize.height
    }
}
