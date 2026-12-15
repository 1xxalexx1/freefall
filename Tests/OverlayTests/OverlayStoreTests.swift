import XCTest
import FreefallCore
@testable import Overlay

@MainActor
final class OverlayStoreTests: XCTestCase {
    /// Deterministic clock: fires scheduled actions only when advanced.
    final class FakeScheduler: OverlayScheduler, @unchecked Sendable {
        private struct Scheduled: Sendable {
            let id: UUID
            let deadline: TimeInterval
            let action: @MainActor @Sendable () -> Void
            var fired: Bool
            var cancelled: Bool
        }

        private let lock = NSLock()
        private var tasks: [Scheduled] = []
        private var current: TimeInterval = 100

        func now() -> TimeInterval {
            lock.lock(); defer { lock.unlock() }
            return current
        }

        func schedule(
            after delay: TimeInterval,
            action: @escaping @MainActor @Sendable () -> Void
        ) -> OverlayCancellable {
            lock.lock(); defer { lock.unlock() }
            let id = UUID()
            tasks.append(Scheduled(id: id, deadline: current + delay, action: action, fired: false, cancelled: false))
            return OverlayCancellable(cancelAction: { [weak self] in
                guard let self else { return }
                self.lock.lock()
                if let index = self.tasks.firstIndex(where: { $0.id == id }) {
                    self.tasks[index].cancelled = true
                }
                self.lock.unlock()
            })
        }

        var pendingCount: Int {
            lock.lock(); defer { lock.unlock() }
            return tasks.filter { !$0.fired && !$0.cancelled }.count
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            current += seconds
            let target = current
            lock.unlock()
            while true {
                let next: Scheduled?
                lock.lock()
                next = tasks
                    .filter { !$0.fired && !$0.cancelled && $0.deadline <= target }
                    .min { $0.deadline < $1.deadline }
                if let n = next, let index = tasks.firstIndex(where: { $0.id == n.id }) {
                    tasks[index].fired = true
                }
                lock.unlock()
                guard let n = next else { return }
                MainActor.assumeIsolated {
                    n.action()
                }
            }
        }
    }

    private func makeItem(_ id: String? = nil, kind: OverlayKind = .box) -> OverlayItem {
        OverlayItem(id: id, kind: kind, rect: Rect(x: 10, y: 10, width: 50, height: 50))
    }

    func testAddAssignsUniqueIDsAndStoresItems() {
        let store = OverlayStore(scheduler: FakeScheduler())
        let added = store.add([makeItem(), OverlayItem(kind: .label, text: "hello")])
        XCTAssertEqual(added.count, 2)
        XCTAssertFalse(added.contains { $0.id == nil })
        XCTAssertEqual(Set(added.compactMap(\.id)).count, 2)
        XCTAssertEqual(store.items, added)
    }

    func testAddWithExistingIDUpserts() {
        let store = OverlayStore(scheduler: FakeScheduler())
        store.add([makeItem("x", kind: .box)])
        let updated = OverlayItem(id: "x", kind: .label, text: "updated")
        store.add([updated])
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items, [updated])
    }

    func testRemoveByID() {
        let store = OverlayStore(scheduler: FakeScheduler())
        store.add([makeItem("a"), makeItem("b")])
        XCTAssertTrue(store.remove(id: "a"))
        XCTAssertEqual(store.items.map(\.id), ["b"])
        XCTAssertFalse(store.remove(id: "missing"))
    }

    func testClearRemovesAllItemsAndCancelsExpiry() {
        let fake = FakeScheduler()
        let store = OverlayStore(scheduler: fake)
        store.add([makeItem("a"), makeItem("b")], duration: 5)
        XCTAssertEqual(fake.pendingCount, 2)
        store.clear()
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(fake.pendingCount, 0)
        fake.advance(by: 10)
        XCTAssertTrue(store.items.isEmpty)
    }

    func testTTLExpiryFiresAtDeadline() {
        let fake = FakeScheduler()
        let store = OverlayStore(scheduler: fake)
        store.add([makeItem("temp")], duration: 2)
        XCTAssertEqual(store.items.count, 1)
        fake.advance(by: 1.9)
        XCTAssertEqual(store.items.count, 1)
        fake.advance(by: 0.2)
        XCTAssertTrue(store.items.isEmpty)
    }

    func testItemsGetIndependentTTLs() {
        let fake = FakeScheduler()
        let store = OverlayStore(scheduler: fake)
        store.add([makeItem("short")], duration: 1)
        store.add([makeItem("long")], duration: 3)
        fake.advance(by: 1.1)
        XCTAssertEqual(store.items.map(\.id), ["long"])
        fake.advance(by: 2)
        XCTAssertTrue(store.items.isEmpty)
    }

    func testItemsWithoutDurationPersist() {
        let fake = FakeScheduler()
        let store = OverlayStore(scheduler: fake)
        store.add([makeItem("forever")])
        fake.advance(by: 50)
        XCTAssertEqual(store.items.map(\.id), ["forever"])
    }

    func testReAddResetsExpiry() {
        let fake = FakeScheduler()
        let store = OverlayStore(scheduler: fake)
        store.add([makeItem("x")], duration: 1)
        fake.advance(by: 0.9)
        XCTAssertEqual(store.items.count, 1)
        store.add([makeItem("x", kind: .label)], duration: 2)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(fake.pendingCount, 1)
        fake.advance(by: 1.1)
        XCTAssertEqual(store.items.count, 1, "old expiry must not remove the re-added item")
        fake.advance(by: 1)
        XCTAssertTrue(store.items.isEmpty)
    }

    func testRemoveCancelsPendingExpiry() {
        let fake = FakeScheduler()
        let store = OverlayStore(scheduler: fake)
        store.add([makeItem("x")], duration: 2)
        XCTAssertEqual(fake.pendingCount, 1)
        XCTAssertTrue(store.remove(id: "x"))
        XCTAssertEqual(fake.pendingCount, 0)
        fake.advance(by: 5)
        XCTAssertTrue(store.items.isEmpty)
    }
}
