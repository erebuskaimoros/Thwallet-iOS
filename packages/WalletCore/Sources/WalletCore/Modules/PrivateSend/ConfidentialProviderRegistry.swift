import Combine
import Foundation

// The list of USwap providers that route through a confidential rail. The server decides which
// providers are confidential (`privacy` on GET /v3/providers); the app only offers those that are both
// registered locally (history tracking resolves swap rows through the same table) AND marked
// `confidential: true` on their USwapProviderInfo, so a server flipping `privacy` on a public provider
// cannot pull it into private send. `fallbackIds` only covers first launch and offline.
public final class ConfidentialProviderRegistry {
    private static let expiration: TimeInterval = 6 * 60 * 60

    // A confidential provider is only usable here if it executes as a plain transfer: anything
    // else (signed_transaction, thorchain_deposit, …) needs real transaction building and must
    // not silently join the private send flow.
    private static let supportedExecutionType = "transfer"

    private let api: USwapMultiSwapApi
    private let storage: ConfidentialProviderStorage
    private let fallbackIds: [String]
    private let isUsableProvider: (String) -> Bool
    private let syncSubject = PassthroughSubject<Void, Never>()
    private let stateLock = NSLock()
    private var state: State

    public init(
        api: USwapMultiSwapApi,
        storage: ConfidentialProviderStorage,
        fallbackIds: [String] = [],
        isUsableProvider: @escaping (String) -> Bool = { SwapProviderFactory.providerInfo(id: $0)?.confidential == true }
    ) {
        self.api = api
        self.storage = storage
        self.fallbackIds = fallbackIds
        self.isUsableProvider = isUsableProvider

        let storedIds = (try? storage.providerIds()) ?? []
        let lastSyncTimestamp = try? storage.lastSyncTimestamp()

        state = State(
            // The seed only covers first launch / offline. A successful sync always replaces it,
            // including removing a provider the server stops marking confidential.
            providerIds: storedIds.isEmpty ? fallbackIds : storedIds,
            synced: !storedIds.isEmpty,
            lastSyncTimestamp: lastSyncTimestamp
        )

        sync()
    }

    deinit {
        stateLock.lock()
        let refreshTask = state.refreshTask
        state.refreshTask = nil
        stateLock.unlock()

        refreshTask?.cancel()
    }

    // Filtered on read, not on sync: the server's full confidential list is persisted, so a release that
    // registers a provider the server already lists offers it at once instead of waiting out the TTL.
    public var providerIds: [String] {
        withState { $0.providerIds }.filter(isUsableProvider)
    }

    public var syncPublisher: AnyPublisher<Void, Never> {
        syncSubject.eraseToAnyPublisher()
    }

    // PrivateSend requires exact-output (`buyAmount`) plain transfers (`executionType == "transfer"`),
    // `privacy == "basic"`, `quotes == true`, and `!suspended`. On TC Aggregator v3 `HOUDINI_PRIVATE`
    // has `exactOutput == false`, so this cleanly yields `[]` (hiding the PrivateSend toggle without
    // 404s) until a compatible exact-output confidential provider is published.
    static func eligibleProviderIds(from descriptors: [USwapMultiSwapApi.ProviderDescriptor]) -> [String] {
        descriptors.filter {
            $0.privacy == "basic"
                && $0.exactOutput
                && $0.quotes
                && !$0.suspended
                && $0.executionType == Self.supportedExecutionType
        }.map(\.id)
    }

    public func sync() {
        let api = api
        let storage = storage

        withState { state in
            guard state.refreshTask == nil else {
                return
            }

            if state.synced,
               let lastSyncTimestamp = state.lastSyncTimestamp,
               Date().timeIntervalSince1970 - lastSyncTimestamp < Self.expiration
            {
                return
            }

            state.refreshTask = Task { [weak self] in
                do {
                    try Task.checkCancellation()
                    let descriptors = try await api.providers()
                    try Task.checkCancellation()

                    let providerIds = Self.eligibleProviderIds(from: descriptors)
                    let executionTypes = Dictionary(
                        providerIds.map { ($0, Self.supportedExecutionType) },
                        uniquingKeysWith: { first, _ in first }
                    )

                    let timestamp = Date().timeIntervalSince1970
                    try? storage.save(providerIds: providerIds, executionTypes: executionTypes, lastSyncTimestamp: timestamp)

                    await MainActor.run { [weak self] in
                        self?.finishSync(providerIds: providerIds, timestamp: timestamp)
                    }
                } catch {
                    self?.finishSync()
                }
            }
        }
    }
}

private extension ConfidentialProviderRegistry {
    struct State {
        var providerIds: [String]
        var synced: Bool
        var lastSyncTimestamp: TimeInterval?
        var refreshTask: Task<Void, Never>?
    }

    func withState<T>(_ action: (inout State) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return action(&state)
    }

    func finishSync(providerIds: [String], timestamp: TimeInterval) {
        withState { state in
            state.providerIds = providerIds
            state.synced = true
            state.lastSyncTimestamp = timestamp
            state.refreshTask = nil
        }

        syncSubject.send()
    }

    func finishSync() {
        withState { state in
            state.refreshTask = nil
        }
    }
}
