import Foundation

public struct NavigationHistory: Equatable, Sendable {
    public static let defaultMaxCapacity: Int = 100
    public static let sameLocationEpsilon: Double = 2.0

    public let maxCapacity: Int
    public private(set) var backStack: [NavigationLocation]
    public private(set) var forwardStack: [NavigationLocation]

    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }

    public init(maxCapacity: Int = defaultMaxCapacity) throws {
        guard maxCapacity >= 1 else {
            throw SkraError.invalidInput(
                field: "maxCapacity",
                reason: "maxCapacity must be at least 1"
            )
        }
        self.maxCapacity = maxCapacity
        self.backStack = []
        self.forwardStack = []
    }

    @discardableResult
    public mutating func recordJump(
        from origin: NavigationLocation,
        to destination: NavigationLocation
    ) throws -> Bool {
        try Self.validateLocation(origin)
        try Self.validateLocation(destination)

        if Self.isSameLocation(origin, destination) {
            return false
        }

        forwardStack.removeAll(keepingCapacity: true)

        if let last = backStack.last, Self.isSameLocation(last, origin) {
            return true
        }

        backStack.append(origin)
        if backStack.count > maxCapacity {
            backStack.removeFirst(backStack.count - maxCapacity)
        }
        return true
    }

    public mutating func goBack(from current: NavigationLocation) throws -> NavigationLocation? {
        try Self.validateLocation(current)
        guard let target = backStack.popLast() else {
            return nil
        }
        forwardStack.append(current)
        if forwardStack.count > maxCapacity {
            forwardStack.removeFirst(forwardStack.count - maxCapacity)
        }
        return target
    }

    public mutating func goForward(from current: NavigationLocation) throws -> NavigationLocation? {
        try Self.validateLocation(current)
        guard let target = forwardStack.popLast() else {
            return nil
        }
        backStack.append(current)
        if backStack.count > maxCapacity {
            backStack.removeFirst(backStack.count - maxCapacity)
        }
        return target
    }

    public mutating func pruneOutOfRange(pageCount: Int) {
        if pageCount <= 0 {
            clear()
            return
        }
        backStack.removeAll { $0.pageIndex >= pageCount }
        forwardStack.removeAll { $0.pageIndex >= pageCount }
    }

    public mutating func clear() {
        backStack.removeAll()
        forwardStack.removeAll()
    }

    private static func validateLocation(_ location: NavigationLocation) throws {
        guard location.pageIndex >= 0 else {
            throw SkraError.invalidInput(
                field: "pageIndex",
                reason: "pageIndex must be non-negative"
            )
        }
        guard location.pointX.isFinite else {
            throw SkraError.invalidInput(
                field: "pointX",
                reason: "pointX must be finite"
            )
        }
        guard location.pointY.isFinite else {
            throw SkraError.invalidInput(
                field: "pointY",
                reason: "pointY must be finite"
            )
        }
    }

    private static func isSameLocation(
        _ lhs: NavigationLocation,
        _ rhs: NavigationLocation
    ) -> Bool {
        lhs.pageIndex == rhs.pageIndex
            && abs(lhs.pointX - rhs.pointX) <= sameLocationEpsilon
            && abs(lhs.pointY - rhs.pointY) <= sameLocationEpsilon
    }
}
