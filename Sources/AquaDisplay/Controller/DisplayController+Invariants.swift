import CoreGraphics
import Foundation

#if DEBUG
    extension DisplayController {
        /// Verifies structural and cross-cache invariants on `DisplayController`.
        ///
        /// Called automatically at the exit of `updating(_:)` in DEBUG builds (full index scan for
        /// lists up to 512 items) and directly from tests and state-machine fuzzers.
        func checkInvariants(checkFullIndex: Bool = false) -> [String] {
            var violations: [String] = []
            let count = items.count
            if itemVersions.count != count {
                violations.append("itemVersions.count \(itemVersions.count) != items.count \(count)")
            }
            if itemIndex.count != count {
                violations.append("itemIndex.count \(itemIndex.count) != items.count \(count)")
            }
            if layout.count != count {
                violations.append("layout.count \(layout.count) != items.count \(count)")
            }
            guard violations.isEmpty else { return violations }

            // PreparedCache byte accounting and ownership.
            let expectedBytes = preparedCache.entries.values.reduce(0) {
                $0 + max(0, $1.content.retainedBytes)
            }
            if expectedBytes != preparedCache.bytes {
                violations.append("preparedCache.bytes \(preparedCache.bytes) != \(expectedBytes)")
            }
            for (id, entry) in preparedCache.entries {
                if entry.itemID != id {
                    violations.append("preparedCache[\(id)] stores entry for \(entry.itemID)")
                }
                if itemIndex.index(for: id) == nil {
                    violations.append("preparedCache holds orphaned entry for absent item \(id)")
                }
            }
            for id in measuredItemSizes.keys where itemIndex.index(for: id) == nil {
                violations.append("measuredItemSizes holds absent item \(id)")
            }
            for id in scrollableRegionOffsets.keys where itemIndex.index(for: id) == nil {
                violations.append("scrollableRegionOffsets holds absent item \(id)")
            }

            // Selection validity (including collapsed carets and endpoints on non-selectable items).
            if let selection {
                for endpoint in [selection.anchor, selection.focus] {
                    guard let idx = itemIndex.index(for: endpoint.itemID) else {
                        violations.append("selection endpoint \(endpoint.itemID) absent from items")
                        continue
                    }
                    if itemIndex.isSelectable(at: idx), let len = selectableLength(ofItemAt: idx),
                        endpoint.offset < 0 || endpoint.offset > len
                    {
                        violations.append(
                            "selection offset \(endpoint.offset) outside 0...\(len) in \(endpoint.itemID)"
                        )
                    }
                }
            }

            // Backfill lifecycle invariants.
            if isAwaitingInitialAlignment, backfill != .idle {
                violations.append("backfill is \(backfill) while isAwaitingInitialAlignment is true")
            }
            if !configuration.laysOutItems, backfill != .idle {
                violations.append("backfill is \(backfill) while configuration.laysOutItems is false")
            }

            // Frame-update sync invariant when attached.
            if host != nil, lastRequestedFrameUpdates != desiredFrameUpdates {
                violations.append(
                    "lastRequestedFrameUpdates (\(lastRequestedFrameUpdates)) != desiredFrameUpdates (\(desiredFrameUpdates))"
                )
            }

            if checkFullIndex || count <= 512 {
                let actualExpandables = items.count { $0 is any ExpandableDisplayItem }
                if expandableCount != actualExpandables {
                    violations.append("expandableCount \(expandableCount) != \(actualExpandables)")
                }
                var firstID: [String: Int] = [:]
                var firstGroup: [String: Int] = [:]
                firstID.reserveCapacity(count)
                firstGroup.reserveCapacity(count)
                for (i, item) in items.enumerated() {
                    if firstID[item.id] == nil { firstID[item.id] = i }
                    if firstGroup[item.groupID] == nil { firstGroup[item.groupID] = i }
                    if itemIndex.ids[i] != item.id {
                        violations.append("itemIndex.ids[\(i)] != items[\(i)].id")
                    }
                    if itemIndex.groupID(at: i) != item.groupID {
                        violations.append("itemIndex.groupID(at: \(i)) != items[\(i)].groupID")
                    }
                }
                if checkFullIndex {
                    for (id, expected) in firstID where itemIndex.index(for: id) != expected {
                        violations.append("itemIndex.index(for: \(id)) mismatch")
                    }
                    for (group, expected) in firstGroup where itemIndex.groupStart(for: group) != expected {
                        violations.append("itemIndex.groupStart(for: \(group)) mismatch")
                    }
                }
            }
            return violations
        }

        /// Projection of `DisplayController` onto the abstract state variables of
        /// `Specs/tla/ControllerQueue.tla` for trace validation and state-machine fuzzing.
        struct AbstractState: Equatable {
            let phase: String
            let hasItems: Bool
            let viewportPresent: Bool
            let itemWidthPositive: Bool
            let endJump: Bool
            let liveScroll: Bool
            let liveResizeWidth: Bool
            let selectionActive: Bool
            let activityFrames: Int
            let backfill: String
            let pendingInboxDrain: Bool
            let deferredBackfill: Int
            let urgentGen: Int
            let backfillGen: Int
            let needsFrameUpdates: Bool

            var tlaRecord: String {
                func b(_ value: Bool) -> String { value ? "TRUE" : "FALSE" }
                return """
                [phase |-> "\(phase)", hasItems |-> \(b(hasItems)), \
                viewportPresent |-> \(b(viewportPresent)), itemWidthPositive |-> \(b(itemWidthPositive)), \
                endJump |-> \(b(endJump)), liveScroll |-> \(b(liveScroll)), \
                liveResizeWidth |-> \(b(liveResizeWidth)), selectionActive |-> \(b(selectionActive)), \
                activityFrames |-> \(activityFrames), backfill |-> "\(backfill)", \
                pendingInboxDrain |-> \(b(pendingInboxDrain)), deferredBackfill |-> \(deferredBackfill), \
                urgentGen |-> \(urgentGen), backfillGen |-> \(backfillGen), \
                needsFrameUpdates |-> \(b(needsFrameUpdates))]
                """
            }
        }

        var abstractState: AbstractState {
            let activityFrames: Int =
                switch activity {
                case .idle: 0
                case .active(let remaining, _): remaining
                }
            let backfillName: String =
                switch backfill {
                case .idle: "idle"
                case .running: "running"
                case .needsRebuild: "needsRebuild"
                }
            return AbstractState(
                phase: isAwaitingInitialAlignment ? "awaitingReveal" : "active",
                hasItems: !items.isEmpty,
                viewportPresent: host?.viewport != nil,
                itemWidthPositive: itemWidth > 0,
                endJump: endJump != nil,
                liveScroll: isLiveScrolling,
                liveResizeWidth: isLiveWidthResizing,
                selectionActive: selection != nil,
                activityFrames: activityFrames,
                backfill: backfillName,
                pendingInboxDrain: hasPendingInboxDrain,
                deferredBackfill: deferredBackfillResults.isEmpty ? 0 : 1,
                urgentGen: urgentGeneration,
                backfillGen: backfillGeneration,
                needsFrameUpdates: lastRequestedFrameUpdates)
        }

        func assertInvariants() {
            let violations = checkInvariants()
            assert(
                violations.isEmpty,
                "DisplayController invariant violation:\n" + violations.joined(separator: "\n"))
        }
    }
#endif
