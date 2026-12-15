import Foundation
import Observation
import FreefallCore

/// Main-actor source of truth for on-screen annotation items.
/// Items without an explicit `id` get one assigned on add, so every stored
/// item is individually addressable (expiry, removal, accessibility).
@MainActor
@Observable
public final class OverlayStore {
    public private(set) var items: [OverlayItem] = []

    private let scheduler: OverlayScheduler
    private var expiryDeadlines: [String: TimeInterval] = [:]
    private var expiryCancellables: [String: OverlayCancellable] = [:]

    public init(scheduler: OverlayScheduler = DefaultOverlayScheduler()) {
        self.scheduler = scheduler
    }

    /// Adds items (upserting by id) with an optional per-item time-to-live in
    /// seconds. Returns the stored items with ids assigned.
    @discardableResult
    public func add(_ newItems: [OverlayItem], duration: TimeInterval? = nil) -> [OverlayItem] {
        var stored: [OverlayItem] = []
        stored.reserveCapacity(newItems.count)
        for var item in newItems {
            let id = item.id ?? UUID().uuidString
            item.id = id
            cancelExpiry(id: id)
            if let index = items.firstIndex(where: { $0.id == id }) {
                items[index] = item
            } else {
                items.append(item)
            }
            if let duration {
                let deadline = scheduler.now() + duration
                expiryDeadlines[id] = deadline
                expiryCancellables[id] = scheduler.schedule(after: duration) { [weak self] in
                    self?.expire(id: id, at: deadline)
                }
            }
            stored.append(item)
        }
        return stored
    }

    @discardableResult
    public func remove(id: String) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        items.remove(at: index)
        cancelExpiry(id: id)
        return true
    }

    public func clear() {
        items.removeAll()
        let cancellables = expiryCancellables
        expiryCancellables.removeAll()
        expiryDeadlines.removeAll()
        cancellables.values.forEach { $0.cancel() }
    }

    private func expire(id: String, at deadline: TimeInterval) {
        guard expiryDeadlines[id] == deadline else { return }
        items.removeAll { $0.id == id }
        cancelExpiry(id: id)
    }

    private func cancelExpiry(id: String) {
        expiryDeadlines[id] = nil
        expiryCancellables.removeValue(forKey: id)?.cancel()
    }
}
