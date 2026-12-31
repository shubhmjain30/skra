import Foundation
import SkraCore
import Testing

@Suite("NavigationHistory Tests")
struct NavigationHistoryTests {
    private func expectInvalidInput(
        field expectedField: String,
        _ operation: () throws -> some Any
    ) {
        do {
            _ = try operation()
            Issue.record("Expected SkraError.invalidInput(field: \(expectedField)), but operation succeeded")
        } catch let error as SkraError {
            if case .invalidInput(let field, let reason) = error {
                #expect(field == expectedField)
                #expect(!reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Issue.record("Expected SkraError.invalidInput(field: \(expectedField)), got \(error)")
            }
        } catch {
            Issue.record("Expected SkraError, got unexpected error: \(error)")
        }
    }

    @Test("Constants, init defaults, and maxCapacity validation")
    func constantsAndInitValidation() throws {
        #expect(NavigationHistory.defaultMaxCapacity == 100)
        #expect(NavigationHistory.sameLocationEpsilon == 2.0)

        let defaultHistory = try NavigationHistory()
        #expect(defaultHistory.maxCapacity == 100)
        #expect(defaultHistory.backStack.isEmpty)
        #expect(defaultHistory.forwardStack.isEmpty)
        #expect(!defaultHistory.canGoBack)
        #expect(!defaultHistory.canGoForward)

        let capOne = try NavigationHistory(maxCapacity: 1)
        #expect(capOne.maxCapacity == 1)

        for badCap in [0, -1, -50] {
            expectInvalidInput(field: "maxCapacity") {
                _ = try NavigationHistory(maxCapacity: badCap)
            }
        }
    }

    @Test("Validation rejects negative pageIndex and non-finite pointX/pointY without mutating stacks")
    func locationValidationAcrossAllOperations() throws {
        var history = try NavigationHistory()
        let validA = NavigationLocation(pageIndex: 0, pointX: 10, pointY: 20)
        let validB = NavigationLocation(pageIndex: 5, pointX: 30, pointY: 40)

        // Validate current even when backStack / forwardStack are empty
        expectInvalidInput(field: "pageIndex") {
            _ = try history.goBack(from: NavigationLocation(pageIndex: -1, pointX: 0, pointY: 0))
        }
        expectInvalidInput(field: "pointX") {
            _ = try history.goBack(from: NavigationLocation(pageIndex: 0, pointX: .nan, pointY: 0))
        }
        expectInvalidInput(field: "pointY") {
            _ = try history.goForward(from: NavigationLocation(pageIndex: 0, pointX: 0, pointY: .infinity))
        }

        // Seed valid state
        #expect(try history.recordJump(from: validA, to: validB) == true)
        let snapshotBefore = history

        // Invalid origin
        expectInvalidInput(field: "pageIndex") {
            _ = try history.recordJump(from: NavigationLocation(pageIndex: -1, pointX: 0, pointY: 0), to: validB)
        }
        for bad in [Double.nan, Double.infinity, -Double.infinity] {
            expectInvalidInput(field: "pointX") {
                _ = try history.recordJump(from: NavigationLocation(pageIndex: 0, pointX: bad, pointY: 0), to: validB)
            }
            expectInvalidInput(field: "pointY") {
                _ = try history.recordJump(from: NavigationLocation(pageIndex: 0, pointX: 0, pointY: bad), to: validB)
            }
        }

        // Invalid destination
        expectInvalidInput(field: "pageIndex") {
            _ = try history.recordJump(from: validA, to: NavigationLocation(pageIndex: -2, pointX: 0, pointY: 0))
        }
        for bad in [Double.nan, Double.infinity, -Double.infinity] {
            expectInvalidInput(field: "pointX") {
                _ = try history.recordJump(from: validA, to: NavigationLocation(pageIndex: 1, pointX: bad, pointY: 0))
            }
            expectInvalidInput(field: "pointY") {
                _ = try history.recordJump(from: validA, to: NavigationLocation(pageIndex: 1, pointX: 0, pointY: bad))
            }
        }

        #expect(history == snapshotBefore)
    }

    @Test("2.0pt same-page epsilon no-op preserves stacks, while >2.0pt or page change records and clears forwardStack")
    func epsilonNoOpAndForwardStackClearing() throws {
        var history = try NavigationHistory()
        let p0 = NavigationLocation(pageIndex: 0, pointX: 100, pointY: 500)
        let p3 = NavigationLocation(pageIndex: 3, pointX: 100, pointY: 500)
        let p7 = NavigationLocation(pageIndex: 7, pointX: 50, pointY: 200)

        #expect(try history.recordJump(from: p0, to: p3) == true)
        #expect(try history.recordJump(from: p3, to: p7) == true)
        // Step back once so forwardStack is non-empty ([p7])
        #expect(try history.goBack(from: p7) == p3)
        #expect(history.forwardStack == [p7])
        #expect(history.backStack == [p0])

        // Exact boundary <= 2.0 pt on same page -> returns false and does NOT clear forwardStack
        let noOpTargets = [
            NavigationLocation(pageIndex: 3, pointX: 100, pointY: 500),
            NavigationLocation(pageIndex: 3, pointX: 102.0, pointY: 500),
            NavigationLocation(pageIndex: 3, pointX: 98.0, pointY: 502.0),
            NavigationLocation(pageIndex: 3, pointX: 102.0, pointY: 498.0)
        ]
        #expect(!noOpTargets.isEmpty)
        for target in noOpTargets {
            #expect(try history.recordJump(from: p3, to: target) == false)
            #expect(history.backStack == [p0])
            #expect(history.forwardStack == [p7])
        }

        // Just over 2.0 pt on Y (same page) -> accepted, pushes p3, clears forwardStack
        let movedY = NavigationLocation(pageIndex: 3, pointX: 100, pointY: 502.01)
        #expect(try history.recordJump(from: p3, to: movedY) == true)
        #expect(history.backStack == [p0, p3])
        #expect(history.forwardStack.isEmpty)

        // Just over 2.0 pt on X (same page) -> accepted
        let movedX = NavigationLocation(pageIndex: 3, pointX: 97.99, pointY: 502.01)
        #expect(try history.recordJump(from: movedY, to: movedX) == true)
        #expect(history.backStack == [p0, p3, movedY])

        // Duplicate backStack.last within epsilon: clears forwardStack and returns true without duplicate push
        _ = try history.goBack(from: movedX)
        #expect(history.forwardStack == [movedX])
        let nearTop = NavigationLocation(pageIndex: 3, pointX: 101.0, pointY: 501.0) // within 2.0pt of p3 (backStack.last)
        let farDest = NavigationLocation(pageIndex: 9, pointX: 0, pointY: 0)
        #expect(try history.recordJump(from: nearTop, to: farDest) == true)
        #expect(history.backStack == [p0, p3])
        #expect(history.forwardStack.isEmpty)
    }

    @Test("Exact (pageIndex, pointX, pointY) preservation across repeated back/forward oscillations")
    func backForwardOscillation() throws {
        var history = try NavigationHistory()
        let locA = NavigationLocation(pageIndex: 0, pointX: 12.25, pointY: 710.5)
        let locB = NavigationLocation(pageIndex: 4, pointX: 48.75, pointY: 320.0)
        let locC = NavigationLocation(pageIndex: 4, pointX: 48.75, pointY: 110.25)
        let locD = NavigationLocation(pageIndex: 11, pointX: 0.0, pointY: 640.0)

        #expect(try history.goBack(from: locA) == nil)
        #expect(try history.goForward(from: locA) == nil)
        #expect(history.backStack.isEmpty && history.forwardStack.isEmpty)

        #expect(try history.recordJump(from: locA, to: locB) == true)
        #expect(try history.recordJump(from: locB, to: locC) == true)
        #expect(try history.recordJump(from: locC, to: locD) == true)

        // Walk all the way back
        var current = locD
        current = try #require(try history.goBack(from: current))
        #expect(current == locC)
        current = try #require(try history.goBack(from: current))
        #expect(current == locB)
        current = try #require(try history.goBack(from: current))
        #expect(current == locA)
        #expect(!history.canGoBack)
        #expect(try history.goBack(from: current) == nil)
        #expect(history.forwardStack == [locD, locC, locB])

        // Walk all the way forward
        current = try #require(try history.goForward(from: current))
        #expect(current == locB)
        current = try #require(try history.goForward(from: current))
        #expect(current == locC)
        current = try #require(try history.goForward(from: current))
        #expect(current == locD)
        #expect(!history.canGoForward)
        #expect(try history.goForward(from: current) == nil)
        #expect(history.backStack == [locA, locB, locC])

        // Oscillate at midpoint
        current = try #require(try history.goBack(from: current))
        #expect(current == locC)
        current = try #require(try history.goForward(from: current))
        #expect(current == locD)
        current = try #require(try history.goBack(from: current))
        #expect(current == locC)
        #expect(history.backStack == [locA, locB])
        #expect(history.forwardStack == [locD])
    }

    @Test("maxCapacity evicts oldest entries on both backStack and forwardStack")
    func maxCapacityEviction() throws {
        var history = try NavigationHistory(maxCapacity: 3)
        let locs = (0...5).map { NavigationLocation(pageIndex: $0, pointX: Double($0), pointY: Double($0 * 10)) }

        for i in 0..<5 {
            #expect(try history.recordJump(from: locs[i], to: locs[i + 1]) == true)
        }
        // Pushed 0, 1, 2, 3, 4 -> oldest 0, 1 evicted -> [2, 3, 4]
        #expect(history.backStack == [locs[2], locs[3], locs[4]])

        // Cap forwardStack at maxCapacity = 2
        var small = try NavigationHistory(maxCapacity: 2)
        #expect(try small.recordJump(from: locs[0], to: locs[1]) == true)
        #expect(try small.recordJump(from: locs[1], to: locs[2]) == true)
        #expect(try small.recordJump(from: locs[2], to: locs[3]) == true)
        #expect(small.backStack == [locs[1], locs[2]])

        let back1 = try #require(try small.goBack(from: locs[3]))
        #expect(back1 == locs[2])
        let back2 = try #require(try small.goBack(from: locs[2]))
        #expect(back2 == locs[1])
        #expect(small.forwardStack == [locs[3], locs[2]])
        #expect(small.forwardStack.count == 2)

        // Single-entry capacity = 1
        var tiny = try NavigationHistory(maxCapacity: 1)
        #expect(try tiny.recordJump(from: locs[0], to: locs[1]) == true)
        #expect(try tiny.recordJump(from: locs[1], to: locs[2]) == true)
        #expect(tiny.backStack == [locs[1]])
        #expect(try tiny.goBack(from: locs[2]) == locs[1])
        #expect(tiny.forwardStack == [locs[2]])
    }

    @Test("pruneOutOfRange trims invalid pages from both stacks and clear empties all state")
    func pruneOutOfRangeAndClear() throws {
        var history = try NavigationHistory()
        let p1 = NavigationLocation(pageIndex: 1, pointX: 0, pointY: 10)
        let p8 = NavigationLocation(pageIndex: 8, pointX: 0, pointY: 20)
        let p3 = NavigationLocation(pageIndex: 3, pointX: 0, pointY: 30)
        let p9 = NavigationLocation(pageIndex: 9, pointX: 0, pointY: 40)
        let p2 = NavigationLocation(pageIndex: 2, pointX: 0, pointY: 50)
        let p7 = NavigationLocation(pageIndex: 7, pointX: 0, pointY: 60)

        try history.recordJump(from: p1, to: p8)
        try history.recordJump(from: p8, to: p3)
        try history.recordJump(from: p3, to: p9)
        try history.recordJump(from: p9, to: p2)
        try history.recordJump(from: p2, to: p7)

        // Pop two so forwardStack has [p7, p2] and backStack has [p1, p8, p3]
        _ = try history.goBack(from: p7)
        _ = try history.goBack(from: p2)
        #expect(history.backStack == [p1, p8, p3])
        #expect(history.forwardStack == [p7, p2])

        // Prune to pageCount == 5 (valid pages 0...4)
        history.pruneOutOfRange(pageCount: 5)
        #expect(history.backStack == [p1, p3])
        #expect(history.forwardStack == [p2])

        // Prune with pageCount == 0 or negative clears both stacks
        history.pruneOutOfRange(pageCount: 0)
        #expect(history.backStack.isEmpty)
        #expect(history.forwardStack.isEmpty)

        // Re-populate and test negative pageCount
        try history.recordJump(from: p1, to: p2)
        history.pruneOutOfRange(pageCount: -3)
        #expect(history.backStack.isEmpty)
        #expect(history.forwardStack.isEmpty)

        // Re-populate and test clear()
        try history.recordJump(from: p1, to: p3)
        _ = try history.goBack(from: p3)
        #expect(history.canGoForward)
        history.clear()
        #expect(history.backStack.isEmpty)
        #expect(history.forwardStack.isEmpty)
        #expect(!history.canGoBack)
        #expect(!history.canGoForward)
    }
}
