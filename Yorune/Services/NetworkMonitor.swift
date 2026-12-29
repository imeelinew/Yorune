import Combine
import Foundation
import Network
import OSLog

#if os(macOS)
import AppKit
#endif

private let networkLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yorune",
    category: "NetworkMonitor"
)

struct NetworkStatusSnapshot: Sendable, Equatable {
    let isConnected: Bool
    let isExpensive: Bool
    let isConstrained: Bool
    let isSystemAsleep: Bool
    let pathGeneration: UInt64

    static let initial = NetworkStatusSnapshot(
        isConnected: true,
        isExpensive: false,
        isConstrained: false,
        isSystemAsleep: false,
        pathGeneration: 0
    )
}

/// Shared network reachability, path-change, and macOS sleep/wake coordinator.
/// Safe to read from any thread via `currentSnapshot`; publishes updates on `@MainActor`.
final class NetworkMonitor: ObservableObject, @unchecked Sendable {
    static let shared = NetworkMonitor()

    @MainActor @Published private(set) var isConnected = true
    @MainActor @Published private(set) var isExpensive = false
    @MainActor @Published private(set) var isConstrained = false
    @MainActor @Published private(set) var isSystemAsleep = false
    @MainActor @Published private(set) var pathGeneration: UInt64 = 0

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "Yorune.NetworkMonitor", qos: .utility)
    private let lock = NSLock()
    private var snapshot = NetworkStatusSnapshot.initial
    private var observers: [UUID: @Sendable (NetworkStatusSnapshot) -> Void] = [:]
    private var lastSignature: String?
#if os(macOS)
    private var workspaceObservers: [NSObjectProtocol] = []
#endif

    var currentSnapshot: NetworkStatusSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(path)
        }
        monitor.start(queue: monitorQueue)
#if os(macOS)
        registerWorkspaceObservers()
#endif
    }

    deinit {
        monitor.cancel()
#if os(macOS)
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach(center.removeObserver)
#endif
    }

    /// Registers a thread-safe callback invoked whenever connectivity, route, or wake state changes.
    /// Returns an opaque token that removes the observer when passed to `removeObserver(_:)`.
    @discardableResult
    func addObserver(_ handler: @escaping @Sendable (NetworkStatusSnapshot) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = handler
        lock.unlock()
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    private func handlePathUpdate(_ path: NWPath) {
        let connected = path.status == .satisfied
        let expensive = path.isExpensive
        let constrained = path.isConstrained
        let interfaceSignature = path.availableInterfaces
            .map { "\($0.type):\($0.name)" }
            .sorted()
            .joined(separator: ",")
        let signature = "\(connected)|\(expensive)|\(constrained)|\(interfaceSignature)"

        let updated: NetworkStatusSnapshot
        let callbacks: [@Sendable (NetworkStatusSnapshot) -> Void]

        lock.lock()
        let changedRoute = lastSignature != nil && lastSignature != signature
        lastSignature = signature
        let nextGeneration = changedRoute ? snapshot.pathGeneration &+ 1 : snapshot.pathGeneration
        updated = NetworkStatusSnapshot(
            isConnected: connected,
            isExpensive: expensive,
            isConstrained: constrained,
            isSystemAsleep: snapshot.isSystemAsleep,
            pathGeneration: nextGeneration
        )
        let changed = updated != snapshot
        snapshot = updated
        callbacks = changed ? Array(observers.values) : []
        lock.unlock()

        guard changed else { return }
        networkLogger.info(
            "Network path updated: connected=\(connected, privacy: .public) expensive=\(expensive, privacy: .public) constrained=\(constrained, privacy: .public) gen=\(nextGeneration, privacy: .public)"
        )
        publish(updated, callbacks: callbacks)
    }

#if os(macOS)
    private func registerWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let sleepObserver = center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleSleepChange(asleep: true)
        }
        let wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleSleepChange(asleep: false)
        }
        workspaceObservers = [sleepObserver, wakeObserver]
    }

    private func handleSleepChange(asleep: Bool) {
        let updated: NetworkStatusSnapshot
        let callbacks: [@Sendable (NetworkStatusSnapshot) -> Void]

        lock.lock()
        let nextGen = asleep ? snapshot.pathGeneration : snapshot.pathGeneration &+ 1
        updated = NetworkStatusSnapshot(
            isConnected: snapshot.isConnected,
            isExpensive: snapshot.isExpensive,
            isConstrained: snapshot.isConstrained,
            isSystemAsleep: asleep,
            pathGeneration: nextGen
        )
        snapshot = updated
        callbacks = Array(observers.values)
        lock.unlock()

        networkLogger.info("macOS sleep state changed: asleep=\(asleep, privacy: .public) gen=\(nextGen, privacy: .public)")
        publish(updated, callbacks: callbacks)
    }
#endif

    private func publish(
        _ updated: NetworkStatusSnapshot,
        callbacks: [@Sendable (NetworkStatusSnapshot) -> Void]
    ) {
        for callback in callbacks {
            callback(updated)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isConnected = updated.isConnected
            self.isExpensive = updated.isExpensive
            self.isConstrained = updated.isConstrained
            self.isSystemAsleep = updated.isSystemAsleep
            self.pathGeneration = updated.pathGeneration
        }
    }
}
