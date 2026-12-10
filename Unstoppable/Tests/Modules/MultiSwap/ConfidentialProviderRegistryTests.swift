import Foundation
import GRDB
import HsToolKit
import Testing
@testable import WalletCore

// The server's confidential list is stored whole; only ids with a registered, confidential USwapProviderInfo are offered.
// Default fallbackIds is empty (no hardcoded NEAR_CONFIDENTIAL) so PrivateSend disables cleanly without 404s
// until /v3/providers publishes a privacy=="basic" + exactOutput==true + transfer provider.
struct ConfidentialProviderRegistryTests {
    @Test func defaultFallbackIsEmpty() throws {
        let storage = try Self.storage(providerIds: [])
        let api = USwapMultiSwapApi(baseURL: URL(string: "http://127.0.0.1:1/v3")!, apiKey: nil, networkManager: NetworkManager())
        let registry = ConfidentialProviderRegistry(api: api, storage: storage, isUsableProvider: { _ in true })

        #expect(registry.providerIds.isEmpty)
    }

    @Test func unknownIdsAreHiddenOnRead() throws {
        let storage = try Self.storage(providerIds: ["HOUDINI_PRIVATE", "UNKNOWN_PRIVATE"])
        let registry = Self.registry(storage: storage, isUsableProvider: { $0 == "HOUDINI_PRIVATE" })

        #expect(registry.providerIds == ["HOUDINI_PRIVATE"])
        #expect(try storage.providerIds().sorted() == ["HOUDINI_PRIVATE", "UNKNOWN_PRIVATE"])
    }

    @Test func knownIdsPassThrough() throws {
        let storage = try Self.storage(providerIds: ["HOUDINI_PRIVATE", "CUSTOM_PRIVATE"])
        let registry = Self.registry(storage: storage, isUsableProvider: { _ in true })

        #expect(registry.providerIds == ["HOUDINI_PRIVATE", "CUSTOM_PRIVATE"])
    }

    @Test func fallbackIsFilteredToo() throws {
        let storage = try Self.storage(providerIds: [])
        let registry = Self.registry(storage: storage, fallbackIds: ["A", "B"], isUsableProvider: { $0 == "B" })

        #expect(registry.providerIds == ["B"])
    }

    @Test func eligibleProviderIdsRequiresBasicPrivacyExactOutputTransferQuotesAndUnsuspended() {
        let descriptors: [USwapMultiSwapApi.ProviderDescriptor] = [
            // HOUDINI_PRIVATE has exactOutput == false -> NOT eligible for PrivateSend
            .init(id: "HOUDINI_PRIVATE", executionType: "transfer", privacy: "basic", confidential: true, suspended: false, amlPolicy: nil, supportedChainIds: [], quotes: true, exactOutput: false),
            // Public exact-output provider (NEAR) -> NOT eligible
            .init(id: "NEAR", executionType: "transfer", privacy: "none", confidential: false, suspended: false, amlPolicy: nil, supportedChainIds: [], quotes: true, exactOutput: true),
            // Suspended confidential exact-output provider -> NOT eligible
            .init(id: "SUSPENDED_PRIV", executionType: "transfer", privacy: "basic", confidential: true, suspended: true, amlPolicy: nil, supportedChainIds: [], quotes: true, exactOutput: true),
            // quotes == false -> NOT eligible
            .init(id: "NO_QUOTES_PRIV", executionType: "transfer", privacy: "basic", confidential: true, suspended: false, amlPolicy: nil, supportedChainIds: [], quotes: false, exactOutput: true),
            // Non-transfer executionType -> NOT eligible
            .init(id: "SIGNED_PRIV", executionType: "signed_transaction", privacy: "basic", confidential: true, suspended: false, amlPolicy: nil, supportedChainIds: [], quotes: true, exactOutput: true),
            // Fully eligible exact-output confidential transfer provider
            .init(id: "FUTURE_PRIV", executionType: "transfer", privacy: "basic", confidential: true, suspended: false, amlPolicy: nil, supportedChainIds: [], quotes: true, exactOutput: true),
        ]

        #expect(ConfidentialProviderRegistry.eligibleProviderIds(from: descriptors) == ["FUTURE_PRIV"])
    }

    // An empty storage leaves the registry unsynced, so `init` fires a sync; the API points at a closed
    // local port so it fails fast and keeps the seed instead of reaching the live server.
    static func registry(
        storage: ConfidentialProviderStorage,
        fallbackIds: [String] = [],
        isUsableProvider: ((String) -> Bool)? = nil
    ) -> ConfidentialProviderRegistry {
        let api = USwapMultiSwapApi(baseURL: URL(string: "http://127.0.0.1:1/v3")!, apiKey: nil, networkManager: NetworkManager())

        if let isUsableProvider {
            return ConfidentialProviderRegistry(api: api, storage: storage, fallbackIds: fallbackIds, isUsableProvider: isUsableProvider)
        }

        return ConfidentialProviderRegistry(api: api, storage: storage, fallbackIds: fallbackIds)
    }

    // The table as StorageMigrator leaves it; the migrator itself touches the app keychain, so it is not run here.
    // Seeded with a fresh timestamp so the registry's TTL skips the sync.
    static func storage(providerIds: [String]) throws -> ConfidentialProviderStorage {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("confidential-provider-registry-tests-\(UUID().uuidString).sqlite").path
        let dbPool = try DatabasePool(path: path)

        try dbPool.write { db in
            try db.create(table: ConfidentialProviderRecord.databaseTableName) { t in
                t.column(ConfidentialProviderRecord.Columns.providerId.name, .text).notNull().primaryKey(onConflict: .replace)
                t.column(ConfidentialProviderRecord.Columns.executionType.name, .text).notNull()
                t.column(ConfidentialProviderRecord.Columns.lastSyncTimestamp.name, .double).notNull()
            }
        }

        let storage = ConfidentialProviderStorage(dbPool: dbPool)
        try storage.save(
            providerIds: providerIds,
            executionTypes: Dictionary(uniqueKeysWithValues: providerIds.map { ($0, "transfer") }),
            lastSyncTimestamp: Date().timeIntervalSince1970
        )
        return storage
    }
}

// Lives in the serialized SwapProviderFactoryTests suite (whose init resets the factory) because
// SwapProviderFactory is global mutable state that a parallel suite would race on.
extension SwapProviderFactoryTests {
    // NEAR is registered but not confidential locally; UNKNOWN_PRIVATE is not registered;
    // HOUDINI_PRIVATE is registered with confidential == true.
    @Test func confidentialRegistryDefaultCheckRequiresLocalConfidentialFlag() throws {
        SwapProviderFactory.register([SwapProviderResolver.self])
        defer { SwapProviderFactory.reset() }

        let storage = try ConfidentialProviderRegistryTests.storage(providerIds: [])
        let registry = ConfidentialProviderRegistryTests.registry(
            storage: storage,
            fallbackIds: ["HOUDINI_PRIVATE", "NEAR", "UNKNOWN_PRIVATE"]
        )

        #expect(registry.providerIds == ["HOUDINI_PRIVATE"])
    }
}
