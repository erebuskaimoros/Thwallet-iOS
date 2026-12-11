import Alamofire
import Foundation
import HsExtensions
import HsToolKit
import MarketKit
import ObjectMapper

class MultiSwapProviderManager {
    private let expiration: TimeInterval = 60 * 60

    private let storage: SwapProviderStorage
    private let api: USwapMultiSwapApi

    @PostPublished private(set) var providers: [String] = []
    /// Scoped asset/chain/pair suspensions, indexed by provider id. Applied by `MultiSwapViewModel`
    /// when it decides which providers can serve the current pair.
    @PostPublished private(set) var suspensions = SwapSuspensionIndex()
    /// `executionType` per provider id, as published by `/v3/providers`. Written on the main actor
    /// but read from swap builders off it, so every access goes through `executionTypesLock`.
    private var _executionTypes = [String: String]()
    private let executionTypesLock = NSLock()
    /// `amlPolicy` per provider id, as published by `/v3/providers`. Read by the swap views through
    /// `USwapMultiSwapProvider.type`; guarded like `_executionTypes` because reads are not confined to main.
    private var _amlPolicies = [String: SwapProviderType]()
    private let amlPoliciesLock = NSLock()
    /// `exactOutput` per provider id, as published by `/v3/providers`.
    private var _exactOutputProviders = Set<String>()
    private let exactOutputLock = NSLock()
    /// Ids of the providers flagged `splitSwaps` by the backend: the only ones quoted on the Private
    /// (split) swap tab. Assigned before `providers`, which is the signal subscribers react to.
    @PostPublished private(set) var splitProviders: [String] = []

    init(storage: SwapProviderStorage, api: USwapMultiSwapApi) {
        self.storage = storage
        self.api = api

        apply(records: (try? storage.providers()) ?? [])
        sync()
    }

    convenience init(storage: SwapProviderStorage, networkManager: NetworkManager, apiKey: String?) {
        let baseURL = URL(string: "\(AppConfig.swapApiUrl)/v3")!
        let api = USwapMultiSwapApi(baseURL: baseURL, apiKey: apiKey, networkManager: networkManager)
        self.init(storage: storage, api: api)
    }

    /// The provider's AML policy as published by the backend; nil when the server has not rated it
    /// (or no sync has ever succeeded). Safe to call off-main.
    func amlPolicy(providerId: String) -> SwapProviderType? {
        amlPoliciesLock.withLock { _amlPolicies[providerId] }
    }

    /// Whether `/v3/providers` advertises `exactOutput: true` for this provider. Safe to call off-main.
    func supportsExactOutput(providerId: String) -> Bool {
        exactOutputLock.withLock { _exactOutputProviders.contains(providerId) }
    }

    /// Whether a swap selling `tokenIn` through this provider can pay its ZEC output to a shielded /
    /// unified receiver. Prefers route-level `addressRules.destination` from `/v3/rate` or `/v3/preview`
    /// when available; otherwise uses the TC Aggregator v3 provider policy (THORCHAIN /
    /// THORCHAIN_MEMOLESS / HOUDINI_PRIVATE are transparent-only; MAYACHAIN supports unified unless
    /// the sell chain's memo rides OP_RETURN such as BTC/BCH/LTC/DASH/DOGE; NEAR supports unified
    /// Orchard|transparent). Safe to call off-main.
    func deliversShieldedZcash(
        providerId: String,
        tokenIn: Token,
        addressRules: USwapMultiSwapApi.AddressRules? = nil
    ) -> Bool {
        Self.deliversShieldedZcash(providerId: providerId, tokenIn: tokenIn, addressRules: addressRules)
    }

    static func deliversShieldedZcash(
        providerId: String,
        tokenIn: Token,
        addressRules: USwapMultiSwapApi.AddressRules? = nil
    ) -> Bool {
        if let destinationRule = addressRules?.destination {
            return destinationRule.prefersUnified
        }

        switch providerId.uppercased() {
        case USwapProviderInfo.maya.id:
            return !tokenIn.blockchainType.memoRidesOpReturn
        case USwapProviderInfo.near.id:
            return true
        case USwapProviderInfo.thorChain.id, USwapProviderInfo.thorChainMemoless.id, USwapProviderInfo.houdiniPrivate.id:
            return false
        default:
            return false
        }
    }

    /// Resolves the effective list of quotable provider IDs from cached/synced `SwapProviderRecord`s.
    /// Every active provider (including aggregator-routed `THORCHAIN`) follows `/v3/providers`
    /// consistently and is omitted whenever `/v3/providers` has not synced, omits it, or marks it
    /// `suspended: true`.
    static func effectiveProviderIds(records: [SwapProviderRecord]) -> [String] {
        records
            .filter { !$0.suspended && !$0.providerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map(\.providerId)
    }

    func sync() {
        if let lastSyncTimestamp = try? storage.lastSyncTimestamp(), Date().timeIntervalSince1970 - lastSyncTimestamp < expiration {
            return
        }

        Task { [weak self, api, storage] in
            do {
                let descriptors = try await api.providers()
                let timestamp = Date().timeIntervalSince1970

                // Ignore `quotes: false` entries per TC Aggregator v3 (#5 §3F). Keep `suspended: true`
                // rows in storage so `effectiveProviderIds` filters suspended providers cleanly.
                let records = descriptors
                    .filter { $0.quotes && !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .enumerated()
                    .map { position, descriptor in
                        Self.record(descriptor: descriptor, position: position, timestamp: timestamp)
                    }

                try storage.save(providers: records)

                await MainActor.run { [weak self] in
                    self?.apply(records: records)
                }
            } catch {
                // Logged because an install that has never held a list waits for a successful sync
                // before offering aggregator providers.
                print("[MultiSwapProviderManager] provider sync failed: \(error)")
            }
        }
    }

    private func apply(records: [SwapProviderRecord]) {
        var suspensionsByProvider = [String: [SwapSuspension]]()
        var executionTypes = [String: String]()
        var amlPolicies = [String: SwapProviderType]()
        var exactOutputProviders = Set<String>()

        for record in records where !record.suspended {
            let rules = Self.decode(suspensions: record.suspensions)
            if !rules.isEmpty {
                suspensionsByProvider[record.providerId] = rules
            }

            if let executionType = record.executionType, !executionType.isEmpty {
                executionTypes[record.providerId] = executionType
            }

            if let amlPolicy = record.amlPolicy, let type = SwapProviderType(rawValue: amlPolicy.lowercased()) {
                amlPolicies[record.providerId] = type
            }

            if record.exactOutput {
                exactOutputProviders.insert(record.providerId)
            }
        }

        executionTypesLock.withLock { _executionTypes = executionTypes }
        amlPoliciesLock.withLock { _amlPolicies = amlPolicies }
        exactOutputLock.withLock { _exactOutputProviders = exactOutputProviders }
        suspensions = SwapSuspensionIndex(byProvider: suspensionsByProvider)
        splitProviders = records.filter { !$0.suspended && $0.split }.map(\.providerId)
        providers = Self.effectiveProviderIds(records: records)
    }

    private static func record(descriptor: USwapMultiSwapApi.ProviderDescriptor, position: Int, timestamp: TimeInterval) -> SwapProviderRecord {
        SwapProviderRecord(
            providerId: descriptor.id,
            position: position,
            executionType: descriptor.executionType.isEmpty ? nil : descriptor.executionType,
            amlPolicy: descriptor.amlPolicy,
            split: descriptor.splitSwaps,
            suspended: descriptor.suspended,
            exactOutput: descriptor.exactOutput,
            suspensions: encode(suspensions: descriptor.suspensions),
            lastSyncTimestamp: timestamp
        )
    }

    private static func encode(suspensions: [SwapSuspension]) -> String? {
        guard !suspensions.isEmpty else { return nil }

        let json: [[String: Any]] = suspensions.map { rule in
            var dict: [String: Any] = ["kind": rule.kind.rawValue, "side": rule.side.rawValue]
            if let asset = rule.asset { dict["asset"] = asset }
            if let chain = rule.chain { dict["chain"] = chain }
            if let sellAsset = rule.sellAsset { dict["sellAsset"] = sellAsset }
            if let buyAsset = rule.buyAsset { dict["buyAsset"] = buyAsset }
            if let expiresAt = rule.expiresAt { dict["expiresAt"] = ISO8601DateFormatter().string(from: expiresAt) }
            return dict
        }

        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decode(suspensions: String?) -> [SwapSuspension] {
        guard let suspensions, let data = suspensions.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        else {
            return []
        }

        return json.compactMap { try? SwapSuspension(JSON: $0) }
    }
}

extension MultiSwapProviderManager {
    struct ProviderResponse: ImmutableMappable {
        let provider: String
        /// Whether this provider returns swap quotes (`quotes: false` entries are ignored for swaps).
        let quotes: Bool
        /// Whether the provider supports `buyAmount` (exact-output) quotes.
        let exactOutput: Bool
        /// Whole-provider kill switch.
        let suspended: Bool
        let suspensions: [SwapSuspension]
        /// How the provider settles (`thorchain_deposit`, `signed_transaction`, `transfer`).
        let executionType: String?
        /// `excellent` | `good` | `fair`; mapped to `SwapProviderType` when the stored list is applied.
        let amlPolicy: String?
        /// Whether the provider serves the `/v3/split/*` endpoints.
        let split: Bool

        init(map: Map) throws {
            provider = try map.value("provider")
            quotes = (try? map.value("quotes")) ?? true
            exactOutput = (try? map.value("exactOutput")) ?? false
            suspended = (try? map.value("suspended")) ?? false
            suspensions = (try? map.value("suspensions")) ?? []
            executionType = try? map.value("executionType")
            amlPolicy = try? map.value("amlPolicy")
            split = (try? map.value("splitSwaps")) ?? false
        }
    }
}
