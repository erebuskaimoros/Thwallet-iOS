import Combine
import Foundation
import MarketKit
import ThorChainKit

public final class USwapAssetRepository {
    public static let blockchainTypeMap: [String: BlockchainType] = [
        "bitcoin": .bitcoin,
        "bitcoincash": .bitcoinCash,
        "ecash": .ecash,
        "litecoin": .litecoin,
        "dash": .dash,
        "dogecoin": .dogecoin,
        "zcash": .zcash,
        "monero": .monero,
        "1": .ethereum,
        "56": .binanceSmartChain,
        "137": .polygon,
        "43114": .avalanche,
        "10": .optimism,
        "42161": .arbitrumOne,
        "100": .gnosis,
        "250": .fantom,
        "728126428": .tron,
        "solana": .solana,
        "ton": .ton,
        "8453": .base,
        "324": .zkSync,
        "4663": .robinhood,
        "5042": .arc,
        "25": .cronos,
        "81457": .blast,
        "5000": .mantle,
        "1329": .seiEvm,
        "999": .hyperEvm,
        "stellar": .stellar,
        "ripple": .xrp,
        "near": .near,
        "zano": .zano,
        "thorchain-1": .thorChain,
        "mayachain-mainnet-v1": .mayaChain,
        "cosmoshub-4": .cosmos,
    ]

    // TC Aggregator v3 `execution.chain` uses chain codes ("ETH", "BTC", "SOL", "BSC", …)
    // rather than request `chainId` strings ("1", "bitcoin", "solana", "56").
    public static let chainCodeBlockchainTypeMap: [String: BlockchainType] = [
        "BTC": .bitcoin,
        "BCH": .bitcoinCash,
        "XEC": .ecash,
        "LTC": .litecoin,
        "DASH": .dash,
        "DOGE": .dogecoin,
        "ZEC": .zcash,
        "XMR": .monero,
        "ETH": .ethereum,
        "BSC": .binanceSmartChain,
        "POL": .polygon,
        "MATIC": .polygon,
        "AVAX": .avalanche,
        "OP": .optimism,
        "ARB": .arbitrumOne,
        "GNO": .gnosis,
        "FTM": .fantom,
        "TRON": .tron,
        "SOL": .solana,
        "TON": .ton,
        "BASE": .base,
        "ZKSYNC": .zkSync,
        "ROBINHOOD": .robinhood,
        "ARC": .arc,
        "CRO": .cronos,
        "BLAST": .blast,
        "MANTLE": .mantle,
        "SEI": .seiEvm,
        "HYPEREVM": .hyperEvm,
        "XLM": .stellar,
        "XRP": .xrp,
        "NEAR": .near,
        "ZANO": .zano,
        "THOR": .thorChain,
        "MAYA": .mayaChain,
        "GAIA": .cosmos,
    ]

    public static func blockchainType(forChain chain: String) -> BlockchainType? {
        let trimmed = chain.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return blockchainTypeMap[trimmed]
            ?? blockchainTypeMap[trimmed.lowercased()]
            ?? chainCodeBlockchainTypeMap[trimmed.uppercased()]
    }

    private static let expiration: TimeInterval = 60 * 60

    private let providerId: String
    private let api: USwapMultiSwapApi
    private let storage: SwapAssetStorage
    private let includeAsset: @Sendable (String) -> Bool
    private let syncSubject = PassthroughSubject<Void, Never>()
    private let stateLock = NSLock()
    private var state: State

    public init(
        providerId: String,
        api: USwapMultiSwapApi,
        storage: SwapAssetStorage,
        includeAsset: @escaping @Sendable (String) -> Bool = { _ in true }
    ) {
        self.providerId = providerId
        self.api = api
        self.storage = storage
        self.includeAsset = includeAsset

        do {
            let storedAssetMap = try storage.swapAssetMap(provider: providerId, as: String.self)
            let normalizedStored = Self.normalizeStoredAssetMap(storedAssetMap)
            let assetMap = normalizedStored.filter { includeAsset($0.value) }
            let lastSyncTimestamp: TimeInterval?

            if assetMap.count == normalizedStored.count {
                lastSyncTimestamp = try? storage.lastSyncTimetamp(provider: providerId)
            } else {
                lastSyncTimestamp = nil
            }

            state = State(assetMap: assetMap, lastSyncTimestamp: lastSyncTimestamp)
        } catch {
            state = State(assetMap: [:], lastSyncTimestamp: nil)
        }

        sync()
    }

    deinit {
        stateLock.lock()
        let refreshTask = state.refreshTask
        state.refreshTask = nil
        stateLock.unlock()

        refreshTask?.cancel()
    }

    public var syncPublisher: AnyPublisher<Void, Never> {
        syncSubject.eraseToAnyPublisher()
    }

    public func asset(token: Token) -> String? {
        let key = Self.catalogKey(tokenQuery: token.tokenQuery)
        return withState { state in
            state.assetMap[key]
        }
    }

    public func sync() {
        let api = api
        let providerId = providerId
        let storage = storage
        let includeAsset = includeAsset

        withState { state in
            guard state.refreshTask == nil else {
                return
            }

            if let lastSyncTimestamp = state.lastSyncTimestamp,
               Date().timeIntervalSince1970 - lastSyncTimestamp < Self.expiration
            {
                return
            }

            state.refreshTask = Task { [weak self] in
                do {
                    try Task.checkCancellation()
                    let tokens = try await api.tokens(providerId: providerId)
                    try Task.checkCancellation()
                    let assetMap = Self.assetMap(tokens: tokens, includeAsset: includeAsset)
                    try Task.checkCancellation()

                    let timestamp = Date().timeIntervalSince1970
                    try? storage.save(swapAssetMap: assetMap, provider: providerId)
                    try? storage.save(lastSyncTimestamp: timestamp, provider: providerId)

                    await MainActor.run { [weak self] in
                        self?.finishSync(assetMap: assetMap, timestamp: timestamp)
                    }
                } catch {
                    self?.finishSync()
                }
            }
        }
    }
}

private extension USwapAssetRepository {
    struct State {
        var assetMap: [String: String]
        var lastSyncTimestamp: TimeInterval?
        var refreshTask: Task<Void, Never>?
    }

    func withState<T>(_ action: (inout State) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return action(&state)
    }

    func finishSync(assetMap: [String: String], timestamp: TimeInterval) {
        withState { state in
            state.assetMap = assetMap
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

extension USwapAssetRepository {
    /// Canonical catalog key for a token query. EVM contract addresses are spelled checksummed by
    /// the server and lowercase by the coin database; lowercasing keeps storage and lookup aligned
    /// across both representations (and preserves compatibility with existing persisted rows).
    static func catalogKey(tokenQuery: TokenQuery) -> String {
        if tokenQuery.blockchainType.isEvm, case let .eip20(address) = tokenQuery.tokenType {
            return TokenQuery(blockchainType: tokenQuery.blockchainType, tokenType: .eip20(address: address.lowercased())).id.lowercased()
        }
        return tokenQuery.id.lowercased()
    }

    /// Re-keys stored catalog rows on load so rows persisted under checksummed EVM addresses before
    /// case-normalization are still found by wallet token lookups.
    static func normalizeStoredAssetMap(_ stored: [String: String]) -> [String: String] {
        var normalized = [String: String](minimumCapacity: stored.count)
        for (rawKey, value) in stored {
            let key = TokenQuery(id: rawKey).map(Self.catalogKey(tokenQuery:)) ?? rawKey.lowercased()
            normalized[key] = value
        }
        return normalized
    }

    static func assetMap(
        tokens: [USwapMultiSwapApi.Token],
        includeAsset: (String) -> Bool
    ) -> [String: String] {
        var assetMap = [String: String]()

        for token in tokens {
            guard includeAsset(token.identifier) else {
                continue
            }

            guard let blockchainType = blockchainTypeMap[token.chainId] else {
                continue
            }

            for tokenQuery in tokenQueries(
                blockchainType: blockchainType,
                identifier: token.identifier,
                address: token.address,
                ticker: token.ticker
            ) {
                assetMap[catalogKey(tokenQuery: tokenQuery)] = token.identifier
            }
        }

        return assetMap
    }
}

private extension USwapAssetRepository {
    static func tokenQueries(blockchainType: BlockchainType, identifier: String, address: String?, ticker: String?) -> [TokenQuery] {
        switch blockchainType {
        case .ethereum, .binanceSmartChain, .polygon, .avalanche, .optimism, .arbitrumOne, .gnosis, .fantom, .tron, .base, .zkSync, .robinhood, .arc,
             .cronos, .blast, .mantle, .seiEvm, .hyperEvm:
            let tokenType: TokenType

            if let address, !address.isEmpty {
                tokenType = .eip20(address: blockchainType.isEvm ? address.lowercased() : address)
            } else {
                tokenType = .native
            }

            return [TokenQuery(blockchainType: blockchainType, tokenType: tokenType)]

        case .ton:
            let tokenType: TokenType

            if let address, !address.isEmpty {
                tokenType = .jetton(address: address)
            } else {
                tokenType = .native
            }

            return [TokenQuery(blockchainType: blockchainType, tokenType: tokenType)]

        case .solana:
            let tokenType: TokenType

            if let address, !address.isEmpty {
                tokenType = .spl(address: address)
            } else {
                tokenType = .native
            }

            return [TokenQuery(blockchainType: blockchainType, tokenType: tokenType)]

        case .stellar:
            if let issuer = address, !issuer.isEmpty {
                guard let ticker else {
                    return []
                }

                return [
                    TokenQuery(
                        blockchainType: .stellar,
                        tokenType: .stellar(code: ticker, issuer: issuer)
                    ),
                ]
            }

            return blockchainType.nativeTokenQueries

        case .xrp:
            // Native XRP only: the server lists no XRPL issued currency, and a trust-line asset
            // has no canonical id, so it could not even be suspended (Android USwapProvider).
            guard address?.isEmpty ?? true else {
                return []
            }

            return blockchainType.nativeTokenQueries

        case .near:
            // `address` is the NEP-141 contract; native NEAR has none (the server routes it through
            // wrap.near itself, which is not the user's wNEAR token) - Android USwapProvider
            if let contractId = address, !contractId.isEmpty {
                return [TokenQuery(blockchainType: .near, tokenType: .nep141(contractId: contractId))]
            }

            return blockchainType.nativeTokenQueries

        case .bitcoin, .bitcoinCash, .ecash, .dash, .dogecoin, .zcash, .monero:
            return blockchainType.nativeTokenQueries

        case .zano:
            if let assetId = address, !assetId.isEmpty {
                return [TokenQuery(blockchainType: .zano, tokenType: .zanoAsset(id: assetId))]
            } else {
                return blockchainType.nativeTokenQueries
            }

        case .litecoin:
            let supportedDerivations: [TokenType.Derivation] = [.bip44, .bip49, .bip84]
            return supportedDerivations.map {
                TokenQuery(blockchainType: .litecoin, tokenType: .derived(derivation: $0))
            }

        case .thorChain:
            // THORChain-chain entries carry no address: the identifier IS the asset notation
            // (THOR.RUNE, THOR.TCY, THOR.RUJI, or a secured asset such as BTC-BTC / ETH-USDC-0X…).
            // The bank denom follows ThorChainKit's rules: "rune" is the native coin, everything
            // else is a thorChainAsset token ("tcy", "x/ruji", "btc-btc", "eth-usdc-0xa0b8…").
            guard let asset = try? ThorChainKit.Asset(notation: identifier) else {
                return []
            }

            let denom = ThorChainKit.Denom.denom(for: asset)
            return [TokenQuery(blockchainType: .thorChain, tokenType: denom == "rune" ? .native : .thorChainAsset(denom: denom))]

        case .mayaChain:
            // Only the settlement coin is served (MAYA.CACAO); Maya lists no secured assets.
            guard let asset = try? ThorChainKit.Asset(notation: identifier), asset == .cacao else {
                return []
            }

            return blockchainType.nativeTokenQueries

        case .cosmos:
            // Only native ATOM is supported on Cosmos Hub (GAIA.ATOM); ignore IBC/other denoms.
            guard let asset = try? ThorChainKit.Asset(notation: identifier), asset == .atom else {
                return []
            }

            return blockchainType.nativeTokenQueries

        default:
            return []
        }
    }
}
