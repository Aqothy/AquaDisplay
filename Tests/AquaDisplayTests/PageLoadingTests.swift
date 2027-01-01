import CoreGraphics
import Testing

@testable import AquaDisplay

/// A server whose answers wait until the test gives them.
@MainActor private final class Server {
    private(set) var requests = 0
    private var waiting: [CheckedContinuation<[any DisplayItem], any Error>] = []
    var isWaiting: Bool { !waiting.isEmpty }

    func page() async throws -> [any DisplayItem] {
        requests += 1
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }
    func answer(_ result: Result<[any DisplayItem], any Error>) { waiting.removeFirst().resume(with: result) }
}

private struct Offline: Error {}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PageLoadingTests {
    private let server = Server()
    private let host = FakeDisplayHost(viewport: DisplayViewport(size: CGSize(width: 600, height: 300)))
    private let controller = DisplayController(
        configuration: DisplayConfiguration(laysOutItems: false, scrollBehavior: .default))

    private func rows(_ ids: [String]) -> [any DisplayItem] { ids.map { PagedRow(id: $0) } }

    private func open(_ count: Int) {
        controller.setItems(rows((0..<count).map { "\($0)" }))
        controller.attach(host)
    }

    private func load(older: Bool, _ load: @escaping DisplayPageLoad) {
        if older { controller.loadOlder = load } else { controller.loadNewer = load }
    }

    private func scroll(from edge: CGFloat, older: Bool) {
        host.simulateReaderScroll(to: older ? edge : host.documentHeight - 300 - edge, controller: controller)
    }

    /// Lets every load that is due begin or end: they take a few turns of the main actor, and wait for nothing else.
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    /// Whatever the reader does and pages bring, there is one request at a time, as a simple model has it.
    @Test(arguments: [true, false], 0..<20 as Range<UInt64>)
    func pagesLoadOneAtATimeWhileTheEdgeIsNear(older: Bool, seed: UInt64) async throws {
        var rng = TestRNG(seed: seed)
        open(40)
        scroll(from: 850, older: older)
        load(older: older, server.page)
        var (ids, requests, isLoading, hasFailed, hasEnded) = ((0..<40).map { "\($0)" }, 0, false, false, false)
        for step in 0..<60 {
            var viewportMoved = false
            var distance: CGFloat { older ? host.viewportTop : host.documentHeight - 300 - host.viewportTop }
            if isLoading, rng.chance(40) {
                isLoading = false
                switch rng.int(in: 0..<12) {
                case 0:
                    server.answer(.success([]))
                    hasEnded = true
                case 1...3:
                    server.answer(.failure(Offline()))
                    hasFailed = distance < 300
                default:
                    let page = (0..<rng.pick([1, 5, 10, 40])).map { "\(step).\($0)" }
                    server.answer(.success(rows(page)))
                    ids = older ? page + ids : ids + page
                }
            } else {
                scroll(from: rng.pick([0, 20, 290, 310, 850]), older: older)
                viewportMoved = true
            }
            await settle()
            try await TestImageHelpers.waitUntil(timeout: .seconds(10)) { controller.items.map(\.id) == ids }
            if viewportMoved, distance >= 300 { hasFailed = false }
            if distance < 300, !isLoading, !hasFailed, !hasEnded {
                isLoading = true
                requests += 1
            }
            try await TestImageHelpers.waitUntil(timeout: .seconds(10)) { server.requests == requests }
            try #require(server.requests == requests, "step \(step)")
        }
    }

    /// Nobody can scroll a list that is shorter than the view.
    @Test func shortPagesFillTheView() async {
        open(1)
        var page = 0
        controller.loadNewer = {
            page += 1
            return [PagedRow(id: "page \(page)")]
        }
        for _ in 0..<20 { await settle() }
        // 300 points past the view, which is one screen.
        #expect(controller.layout.totalHeight == 600)
    }

    /// The row moves the edge away and back, which must not have a load that fails begin again forever.
    @Test(arguments: [true, false], [20, 280] as [CGFloat])
    func aLoadingRowComesAndGoes(older: Bool, distance: CGFloat) async {
        open(40)
        scroll(from: 850, older: older)
        load(older: older) { [controller, server] in
            let end = older ? 0 : controller.items.count
            controller.replaceItems(end..<end, with: [PagedRow(id: "loading")])
            defer {
                if controller.items[end].id == "loading" { controller.replaceItems(end..<end + 1, with: []) }
            }
            return try await server.page()
        }
        scroll(from: distance, older: older)
        await settle()
        #expect(controller.items.count == 41)
        server.answer(.failure(Offline()))
        await settle()
        #expect(server.requests == 1)
        #expect(controller.items.count == 40)

        scroll(from: 850, older: older)
        scroll(from: distance, older: older)
        await settle()
        server.answer(.success(rows((0..<20).map { "page \($0)" })))
        await settle()
        #expect(server.requests == 2)
        #expect(controller.items.count == 60)
        #expect((older ? controller.items.first : controller.items.last)?.id == (older ? "page 0" : "page 19"))
    }

    @Test(arguments: [true, false])
    func aLatePageStaysOutOfAnotherList(replacesLoad: Bool) async {
        open(40)
        controller.loadOlder = server.page
        await settle()
        #expect(server.requests == 1)
        controller.setItems(rows(["other"]))
        if replacesLoad { controller.loadOlder = { [] } }
        await settle()
        #expect(server.requests == (replacesLoad ? 1 : 2))
        server.answer(.success(rows(["late"])))
        await settle()
        #expect(controller.items.map(\.id) == ["other"])
        if server.isWaiting { server.answer(.success([])) }
    }

    @Test func settingTheLoadAgainStartsOver() async {
        open(1)
        controller.loadNewer = server.page
        await settle()
        server.answer(.failure(Offline()))
        await settle()
        #expect(server.requests == 1)
        controller.loadNewer = server.page
        await settle()
        #expect(server.requests == 2)
        server.answer(.success([]))
        await settle()
        controller.replaceItems(1..<1, with: rows(["new"]))
        await settle()
        #expect(server.requests == 2)
        controller.loadNewer = server.page
        await settle()
        #expect(server.requests == 3)
        server.answer(.success([]))
    }

    /// A load that never ends must not keep the list alive.
    @Test func aLoadDoesNotKeepTheListAlive() async {
        weak var list: DisplayController?
        do {
            let controller = DisplayController(configuration: DisplayConfiguration(laysOutItems: false))
            controller.setItems(rows(["a"]))
            controller.attach(host)
            controller.loadNewer = server.page
            await settle()
            #expect(server.requests == 1)
            controller.detach(host)
            list = controller
        }
        #expect(list == nil)
        server.answer(.success([]))
    }
}

private struct PagedRow: DisplayItem, Equatable {
    let id: String

    func estimatedSize(for constraint: DisplaySizeConstraint, context: DisplayContext) -> CGSize {
        CGSize(width: constraint.width, height: 50)
    }
    func prepare(
        for constraint: DisplaySizeConstraint, context: DisplayContext, previous: DisplayPreviousPrepared?
    ) -> any DisplayPreparedItem { EmptyPreparedItem(width: constraint.width, height: 50) }
}
