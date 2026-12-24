import Foundation

// MARK: - Generic Persistent Conversation Tree Primitives

/// Implemented by any immutable node stored in a branching conversation tree
/// (both `SessionEventEnvelope` and `PureChatMessage`).
public protocol ConversationTreeNode: Identifiable, Sendable where ID == UUID {
    var parentID: UUID? { get }
    var sequence: Int64 { get }
}

/// Specifies where a newly appended node attaches in the conversation tree.
public enum TreeParentTarget: Sendable, Equatable, Hashable {
    /// Attach beneath the conversation's current `activeLeafID` (normal linear append).
    case activeLeaf
    /// Attach explicitly beneath a specific parent node (`nil` creates a new root-level sibling).
    case explicit(UUID?)
}

/// Sibling navigation metadata at a single branch point along the active conversation path.
public struct BranchSiblingInfo: Sendable, Equatable, Hashable {
    /// Parent node whose children form this sibling group (`nil` for root-level branches).
    public let parentID: UUID?
    /// Currently selected child node ID at this branch point.
    public let activeChildID: UUID
    /// All sibling child node IDs ordered strictly by `sequence ASC`.
    public let siblingIDs: [UUID]
    /// 0-based index of `activeChildID` inside `siblingIDs`.
    public let activeIndex: Int

    public init(
        parentID: UUID?,
        activeChildID: UUID,
        siblingIDs: [UUID],
        activeIndex: Int
    ) {
        self.parentID = parentID
        self.activeChildID = activeChildID
        self.siblingIDs = siblingIDs
        self.activeIndex = activeIndex
    }

    public var totalCount: Int { siblingIDs.count }
    public var displayIndex: Int { activeIndex + 1 }
    public var hasPrevious: Bool { activeIndex > 0 }
    public var hasNext: Bool { activeIndex + 1 < siblingIDs.count }
    public var previousSiblingID: UUID? { hasPrevious ? siblingIDs[activeIndex - 1] : nil }
    public var nextSiblingID: UUID? { hasNext ? siblingIDs[activeIndex + 1] : nil }
}

/// Minimal persisted sticky-selection upsert emitted when switching branches.
public struct BranchSelectionUpdate: Sendable, Equatable, Hashable {
    public let parentID: UUID?
    public let childID: UUID

    public init(parentID: UUID?, childID: UUID) {
        self.parentID = parentID
        self.childID = childID
    }
}

/// Deterministic plan computed for switching the active path to `targetNodeID`.
public struct BranchSwitchPlan: Sendable, Equatable, Hashable {
    public let targetNodeID: UUID
    public let resolvedLeafID: UUID
    public let selectionUpdates: [BranchSelectionUpdate]

    public init(
        targetNodeID: UUID,
        resolvedLeafID: UUID,
        selectionUpdates: [BranchSelectionUpdate]
    ) {
        self.targetNodeID = targetNodeID
        self.resolvedLeafID = resolvedLeafID
        self.selectionUpdates = selectionUpdates
    }
}

// MARK: - Immutable Indexed Conversation Tree

/// Immutable, `O(N)` indexed representation of a branching conversation forest with sticky branch memory.
///
/// Structural invariants:
/// 1. Append-only rooted forest: every edge `(parent -> child)` satisfies `parent.sequence < child.sequence`,
///    making cycles structurally impossible.
/// 2. Deterministic sibling ordering: children of any parent (including root `nil`) are ordered strictly
///    by `sequence ASC`.
/// 3. Sticky branch memory: switching to any node `X` descends via `preferredChildByParentID`
///    (falling back to the latest child by `sequence`) to restore the deepest previously viewed leaf.
public struct ConversationTree<Node: ConversationTreeNode>: Sendable {
    public static var rootSelectionKey: String { "__root__" }

    public let nodesByID: [UUID: Node]
    public let rootIDs: [UUID]
    public let childrenByParentID: [UUID: [UUID]]
    public let preferredChildByParentID: [UUID?: UUID]
    public let activeLeafID: UUID?

    public init(
        nodes: [Node],
        activeLeafID: UUID?,
        preferredChildByParentID: [UUID?: UUID] = [:]
    ) {
        // O(N) fast-path check: SQLite queries already return rows ordered by `sequence ASC`.
        let ordered: [Node]
        var alreadySorted = true
        if nodes.count > 1 {
            for idx in 1..<nodes.count where nodes[idx - 1].sequence > nodes[idx].sequence {
                alreadySorted = false
                break
            }
        }
        ordered = alreadySorted ? nodes : nodes.sorted { $0.sequence < $1.sequence }

        var byID: [UUID: Node] = [:]
        byID.reserveCapacity(ordered.count)
        for node in ordered {
            byID[node.id] = node
        }

        var roots: [UUID] = []
        var children: [UUID: [UUID]] = [:]
        for node in ordered {
            if let parentID = node.parentID, byID[parentID] != nil {
                children[parentID, default: []].append(node.id)
            } else {
                roots.append(node.id)
            }
        }

        self.nodesByID = byID
        self.rootIDs = roots
        self.childrenByParentID = children
        self.preferredChildByParentID = preferredChildByParentID
        if let activeLeafID, byID[activeLeafID] != nil {
            self.activeLeafID = activeLeafID
        } else {
            self.activeLeafID = nil
        }
    }

    public static func selectionKey(for parentID: UUID?) -> String {
        parentID?.uuidString.lowercased() ?? rootSelectionKey
    }

    public static func parentID(fromSelectionKey key: String) -> UUID? {
        guard key != rootSelectionKey else { return nil }
        return UUID(uuidString: key)
    }

    public var isEmpty: Bool { nodesByID.isEmpty }
    public var nodeCount: Int { nodesByID.count }

    public func node(id: UUID) -> Node? {
        nodesByID[id]
    }

    /// Returns ordered child IDs under `parentID` (`nil` for root-level siblings).
    public func siblings(ofParent parentID: UUID?) -> [UUID] {
        if let parentID {
            return childrenByParentID[parentID] ?? []
        }
        return rootIDs
    }

    /// Returns the exact root-to-`nodeID` ancestor chain in root-to-leaf order in `O(depth)`.
    public func pathToNode(_ nodeID: UUID) -> [Node] {
        var reversed: [Node] = []
        var visited = Set<UUID>()
        var cursor: UUID? = nodeID

        while let currentID = cursor, let node = nodesByID[currentID] {
            guard visited.insert(currentID).inserted else { break }
            reversed.append(node)
            if let parentID = node.parentID, nodesByID[parentID] != nil {
                cursor = parentID
            } else {
                cursor = nil
            }
        }
        reversed.reverse()
        return reversed
    }

    /// Returns the active root-to-`activeLeafID` path, or `[]` when empty.
    public var activePath: [Node] {
        guard let activeLeafID else { return [] }
        return pathToNode(activeLeafID)
    }

    /// Returns sibling navigation metadata for `nodeID` if it exists in the tree.
    public func siblingInfo(for nodeID: UUID) -> BranchSiblingInfo? {
        guard let node = nodesByID[nodeID] else { return nil }
        let normalizedParent: UUID? = node.parentID.flatMap { nodesByID[$0] != nil ? $0 : nil }
        let sibs = siblings(ofParent: normalizedParent)
        guard let idx = sibs.firstIndex(of: nodeID) else { return nil }
        return BranchSiblingInfo(
            parentID: normalizedParent,
            activeChildID: nodeID,
            siblingIDs: sibs,
            activeIndex: idx
        )
    }

    /// Descends from `startNodeID` following `preferredChildByParentID` (falling back to the latest
    /// child by `sequence`) until reaching a leaf node.
    public func resolveStickyLeaf(from startNodeID: UUID) -> UUID {
        var current = startNodeID
        var visited: Set<UUID> = [startNodeID]

        while let kids = childrenByParentID[current], !kids.isEmpty {
            let next: UUID
            if let preferred = preferredChildByParentID[current], kids.contains(preferred) {
                next = preferred
            } else {
                next = kids.last!
            }
            guard visited.insert(next).inserted else { break }
            current = next
        }
        return current
    }

    /// Computes the target leaf and sticky branch preference updates required to switch to `targetNodeID`.
    public func switchPlan(to targetNodeID: UUID) -> BranchSwitchPlan? {
        guard nodesByID[targetNodeID] != nil else { return nil }

        let resolvedLeaf = resolveStickyLeaf(from: targetNodeID)
        let fullPath = pathToNode(resolvedLeaf)

        var updates: [BranchSelectionUpdate] = []
        updates.reserveCapacity(fullPath.count)
        for idx in 0..<fullPath.count {
            let parentID: UUID? = (idx == 0) ? nil : fullPath[idx - 1].id
            let childID = fullPath[idx].id
            if preferredChildByParentID[parentID] != childID {
                updates.append(BranchSelectionUpdate(parentID: parentID, childID: childID))
            }
        }

        return BranchSwitchPlan(
            targetNodeID: targetNodeID,
            resolvedLeafID: resolvedLeaf,
            selectionUpdates: updates
        )
    }

    /// Computes the exact linear `[root ... targetNodeID]` prefix for Fork.
    public func forkPrefix(through targetNodeID: UUID) -> [Node] {
        guard nodesByID[targetNodeID] != nil else { return [] }
        return pathToNode(targetNodeID)
    }
}

extension ConversationTree: Equatable where Node: Equatable {}
