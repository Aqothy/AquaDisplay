import CoreGraphics
import Foundation

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

// Shared pooled overlay lifecycle host for macOS (DisplayDocumentView) and iOS (DisplayScrollView).
@MainActor
final class DisplayOverlayHost {
    private struct MountedOverlay {
        var slot: DisplayOverlaySlot
        let view: DisplayPlatformView
    }

    private let container: DisplayPlatformView
    private var mounted: [String: [MountedOverlay]] = [:]
    private var pool: [String: [DisplayPlatformView]] = [:]
    private(set) var provider: (any DisplayOverlayProvider)?
    #if os(macOS)
        // Overridable by tests, which can't turn it on.
        var isVoiceOverOn: @MainActor () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }
    #endif

    init(container: DisplayPlatformView) {
        self.container = container
    }

    // Returns true when the caller must invalidate mounter overlay tracking and re-layout.
    func setProvider(_ newProvider: (any DisplayOverlayProvider)?) -> Bool {
        let previous = provider
        provider = newProvider
        if let previous, let newProvider, previous === newProvider {
            reload()
            return false
        }
        tearDownAll(using: previous)
        drainPool()
        return newProvider != nil
    }

    func reload() {
        for (itemID, entries) in mounted { configure(entries, ofItem: itemID) }
    }

    /// The app's provider can change the list or scroll, which can give the views left to other items.
    private func configure(_ entries: [MountedOverlay], ofItem itemID: String) {
        for entry in entries {
            guard let current = mounted[itemID]?.first(where: { $0.view === entry.view }) else { continue }
            provider?.configureOverlayView(current.view, for: current.slot)
        }
    }

    func show(itemID: String, slots: [DisplayOverlaySlot], origin: CGPoint) {
        guard let provider else { return }
        var existing = mounted[itemID] ?? []
        var matched: [DisplayPlatformView?] = Array(repeating: nil, count: slots.count)
        for (index, slot) in slots.enumerated() {
            if let match = existing.firstIndex(where: {
                $0.slot.id == slot.id && $0.slot.reuseIdentifier == slot.reuseIdentifier
            }) {
                matched[index] = existing.remove(at: match).view
            }
        }
        for unused in existing {
            recycle(unused.view, reuseIdentifier: unused.slot.reuseIdentifier)
        }
        var next: [MountedOverlay] = []
        next.reserveCapacity(slots.count)
        for (index, slot) in slots.enumerated() {
            let view: DisplayPlatformView
            if let reused = matched[index] {
                view = reused
            } else {
                view =
                    pool[slot.reuseIdentifier]?.popLast()
                    ?? provider.makeOverlayView(reuseIdentifier: slot.reuseIdentifier)
                view.isHidden = false
            }
            if view.superview !== container { container.addSubview(view) }
            let frame = slot.frame.offsetBy(dx: origin.x, dy: origin.y)
            if view.frame != frame { view.frame = frame }
            next.append(MountedOverlay(slot: slot, view: view))
        }
        mounted[itemID] = next
        configure(next, ofItem: itemID)
    }

    func move(itemID: String, origin: CGPoint, bottom: CGFloat) {
        guard let entries = mounted[itemID] else { return }
        for entry in entries {
            var frame = entry.slot.frame.offsetBy(dx: origin.x, dy: origin.y)
            frame.origin.y = min(frame.minY, max(origin.y, bottom - frame.height))
            if entry.view.frame != frame { entry.view.frame = frame }
        }
    }

    func remove(itemID: String) {
        for entry in mounted.removeValue(forKey: itemID) ?? [] {
            recycle(entry.view, reuseIdentifier: entry.slot.reuseIdentifier)
        }
    }

    func drainPool() {
        for views in pool.values {
            for view in views { view.removeFromSuperview() }
        }
        pool.removeAll()
    }

    private func tearDownAll(using oldProvider: (any DisplayOverlayProvider)?) {
        for entry in mounted.values.joined() {
            oldProvider?.prepareOverlayViewForReuse(
                entry.view, reuseIdentifier: entry.slot.reuseIdentifier)
            entry.view.removeFromSuperview()
        }
        mounted.removeAll()
    }

    private static let maxPooledViewsPerIdentifier = 16

    // Keep pooled controls attached and hidden so scroll recycling does not trigger SwiftUI host re-layout.
    private func recycle(_ view: DisplayPlatformView, reuseIdentifier: String) {
        provider?.prepareOverlayViewForReuse(view, reuseIdentifier: reuseIdentifier)
        view.isHidden = true
        #if os(macOS)
            // VoiceOver stays on a view that is hidden, and would press another item's button once that has the view.
            // UIKit's moves on by itself.
            let canReuse = !isVoiceOverOn()
        #else
            let canReuse = true
        #endif
        if canReuse, pool[reuseIdentifier, default: []].count < Self.maxPooledViewsPerIdentifier {
            pool[reuseIdentifier, default: []].append(view)
        } else {
            view.removeFromSuperview()
        }
    }
}
