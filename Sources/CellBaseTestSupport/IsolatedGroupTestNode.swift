// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import CellBase

// The rig a group entity test stands on, for any package that tests against
// CellBase: stored bytes kept in memory, a node anchor directory of the
// test's own, and processes that share nothing in memory. A restart is a new
// isolated resolver and a new test host on the same stored bytes and the
// same node anchor, so whatever a restarted group holds it read from
// storage. It does not import XCTest and sets no process default: the
// shared resolver, the default identity vault and the typed-cell utility are
// left as the test found them.

/// One node of a test: its storage, clock, node owner and node anchor
/// directory, and the resolver and host of its current process.
public final class IsolatedGroupTestNode: @unchecked Sendable {
    private let lock = NSLock()
    private var currentStorage: InMemoryCellStorage
    private var currentResolver: CellResolver?
    /// Weak, as an application that lets its host object go: what a group
    /// needs lives with the resolver, and the rig must not keep a host
    /// alive that the test let go.
    private weak var currentHost: GroupEntityHost?

    public let identityVault: IdentityVaultProtocol
    public let nodeOwner: Identity
    public let clock: GroupTestClock
    /// Where the node anchor of this node is kept. A restart keeps it.
    public let anchorDirectory: URL

    /// - Parameters:
    ///   - identityVault: The vault every host of this node signs through.
    ///   - nodeOwner: The node owner every host of this node is made with.
    ///   - clock: Read by every host of this node.
    ///   - storage: The stored bytes. A restart keeps them.
    ///   - anchorDirectory: Where the node anchor is kept. A new directory
    ///     under the temporary directory when nil; `removeAnchorDirectory`
    ///     takes it away.
    public init(
        identityVault: IdentityVaultProtocol,
        nodeOwner: Identity,
        clock: GroupTestClock,
        storage: InMemoryCellStorage = InMemoryCellStorage(),
        anchorDirectory: URL? = nil
    ) {
        self.identityVault = identityVault
        self.nodeOwner = nodeOwner
        self.clock = clock
        self.currentStorage = storage
        self.anchorDirectory = anchorDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("isolated-group-node-\(UUID().uuidString)", isDirectory: true)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// The stored bytes of this node. Replacing them is what a node with
    /// another disk would see at its next restart.
    public var storage: InMemoryCellStorage {
        get { locked { currentStorage } }
        set { locked { currentStorage = newValue } }
    }

    /// The resolver of the current process, nil before the first one.
    public var resolver: CellResolver? { locked { currentResolver } }

    /// The host of the current process while someone holds it, nil before
    /// the first `restart`. The rig does not keep it alive.
    public var host: GroupEntityHost? { locked { currentHost } }

    // MARK: Processes

    /// A resolver that shares nothing in memory with any other, reading and
    /// writing `storage` and nothing else.
    public static func makeIsolatedResolver(on storage: CellStorage) -> CellResolver {
        let resolver = CellResolver.makeIsolatedForTestSupport()
        resolver.tcUtility = TypedCellUtility(storage: storage)
        return resolver
    }

    /// A new process with no host: a new isolated resolver on this node's
    /// storage, seen through `front` when one is given. With
    /// `keepingNamedCells` the previous resolver's name mapping is carried
    /// over, as an orchestrator that restores its named cells at boot does;
    /// without it the new resolver knows no stored cell by name.
    @discardableResult
    public func restartResolver(
        keepingNamedCells: Bool = false,
        front: ((InMemoryCellStorage) -> CellStorage)? = nil
    ) async -> CellResolver {
        let previous = resolver
        let storage = self.storage
        let next = Self.makeIsolatedResolver(on: front?(storage) ?? storage)
        if keepingNamedCells, let previous {
            let named = await previous.namedCells(requester: nodeOwner)
            await next.setNamedCells(named, requester: nodeOwner)
        }
        locked {
            currentResolver = next
            currentHost = nil
        }
        return next
    }

    /// A new process: a new isolated resolver on this node's storage, seen
    /// through `front` when one is given, and a test host on it. Nothing in
    /// memory is carried over; the host finds the node's groups through the
    /// node anchor and storage when it starts.
    @discardableResult
    public func restart(
        adapters: GroupHostAdapters,
        heartbeat: TimeInterval = GroupEntityHost.heartbeatInterval,
        front: ((InMemoryCellStorage) -> CellStorage)? = nil
    ) async throws -> GroupEntityHost {
        let next = await restartResolver(keepingNamedCells: false, front: front)
        let made = try await GroupEntityHost(
            testing: next,
            identityVault: identityVault,
            nodeOwner: nodeOwner,
            adapters: adapters,
            clock: clock,
            heartbeat: heartbeat
        )
        locked { currentHost = made }
        return made
    }

    /// `restart`, then `start` with `definitions`.
    @discardableResult
    public func start(
        _ definitions: [GroupDefinition],
        adapters: GroupHostAdapters,
        options: GroupStartOptions = GroupStartOptions(),
        heartbeat: TimeInterval = GroupEntityHost.heartbeatInterval,
        front: ((InMemoryCellStorage) -> CellStorage)? = nil
    ) async throws -> GroupRegistrationReport {
        let made = try await restart(adapters: adapters, heartbeat: heartbeat, front: front)
        return try await made.start(declared: definitions, options: options)
    }

    /// Host adapters for this node: the node anchor in `anchorDirectory`,
    /// the ledger pinned on the same disk, and creation closed unless
    /// `creation` says otherwise.
    public func adapters(
        custody: any OrganizationKeyCustodyProviding,
        freshAuth: any GroupApprovalFreshAuthVerifying = RefusingFreshAuthVerifier(),
        recipients: any GroupRecipientResolving = NoRecipientDirectory(),
        ledgerAnchoring: GroupLedgerAnchoring = .sameNode(acknowledging: .pinOnSameDisk),
        creation: GroupCreationPolicy = .closed,
        delivery: any GroupCredentialDelivering = HolderFetchOnly()
    ) -> GroupHostAdapters {
        GroupHostAdapters(
            freshAuth: freshAuth,
            recipients: recipients,
            custody: custody,
            nodeAnchor: FileGroupNodeAnchorStore(directory: anchorDirectory),
            ledgerAnchoring: ledgerAnchoring,
            creation: creation,
            delivery: delivery
        )
    }

    /// The cell registered under `name` on the current process, resolved by
    /// endpoint as a client asks for it.
    public func cell(named name: String, as requester: Identity) async throws -> Emit {
        guard let resolver else {
            throw IsolatedGroupTestNodeError.noProcess
        }
        return try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: requester)
    }

    /// Takes the node anchor directory away.
    public func removeAnchorDirectory() {
        try? FileManager.default.removeItem(at: anchorDirectory)
    }
}

public enum IsolatedGroupTestNodeError: Error, Equatable, Sendable {
    /// Nothing has been started on the node yet.
    case noProcess
}

// MARK: Time limits

/// A body that did not return within the time a test gave it.
public struct GroupTestTimeout: Error, Equatable, CustomStringConvertible, Sendable {
    public var what: String

    public init(what: String) {
        self.what = what
    }

    public var description: String { "timed out: \(what)" }
}

/// The value of `body`, or `GroupTestTimeout` when it has not returned after
/// `seconds`. The body runs in a task of its own and is not waited for once
/// the time is up, so a body that is stuck for good and ignores
/// cancellation still gives a timeout instead of a test that hangs.
public func withGroupTestTimeout<T: Sendable>(
    seconds: Double,
    _ what: String,
    _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = GroupTestTimeoutRace<T>()
    let work = Task {
        do {
            race.finish(.success(try await body()))
        } catch {
            race.finish(.failure(error))
        }
    }
    let timer = Task {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        if Task.isCancelled == false {
            race.finish(.failure(GroupTestTimeout(what: what)))
        }
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    return try await race.value()
}

/// The first result handed in wins; later ones are dropped.
final class GroupTestTimeoutRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var continuation: CheckedContinuation<T, Error>?

    func finish(_ outcome: Result<T, Error>) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = outcome
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: outcome)
    }

    func value() async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}
