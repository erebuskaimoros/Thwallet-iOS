import Foundation
import HsToolKit
import MarketKit

public protocol ISwapProviderResolver {
    static func providerInfo(id: String) -> USwapProviderInfo?
    static func provider(id: String) -> IMultiSwapProvider?
}

public extension ISwapProviderResolver {
    static func providerInfo(id _: String) -> USwapProviderInfo? {
        nil
    }
}

public class SwapProviderFactory {
    private static var resolvers: [ISwapProviderResolver.Type] = []

    public static func register(_ resolvers: [ISwapProviderResolver.Type]) {
        self.resolvers.append(contentsOf: resolvers)
    }

    public static func prepend(_ resolver: ISwapProviderResolver.Type) {
        resolvers.insert(resolver, at: 0)
    }

    public static func provider(id: String) -> IMultiSwapProvider? {
        for resolver in resolvers {
            if let provider = resolver.provider(id: id) {
                return provider
            }
        }

        return nil
    }

    public static func providerInfo(id: String) -> USwapProviderInfo? {
        for resolver in resolvers {
            if let info = resolver.providerInfo(id: id) {
                return info
            }
        }

        return nil
    }

    /// History-only providers whose ids are no longer active on TC Aggregator v3.
    private static let retiredProviderIds: Set<String> = []

    /// History only: swaps made through former client-quoted or removed Unstoppable-backend providers.
    /// These ids resolve to no provider, so they are never quoted; the name keeps old records readable.
    private static let retiredProviderNames: [String: String] = [
        "UNISWAP_V3": "Uniswap",
        "PANCAKESWAP": "PancakeSwap",
        "ALLBRIDGE": "AllBridge",
        "uniswap": "Uniswap",
        "pancake": "PancakeSwap",
        "quickswap": "QuickSwap",
        "NEAR_CONFIDENTIAL": "Near Confidential",
        "QUICKEX": "QuickEx",
        "LETSEXCHANGE": "LetsExchange",
        "STEALTHEX": "StealthEX",
        "SWAPUZ": "Swapuz",
        "EXOLIX": "Exolix",
        "CCE": "CCE Cash",
        "SOROSWAP": "Soroswap",
        "AQUARIUS": "Aquarius",
        "STELLARBROKER": "StellarBroker",
        "PEGASUS": "PegasusSwap",
        "LIZEX": "Lizex",
        "BITANIA": "Bitania",
        "XSWAP": "XSwap",
    ]

    // The ordinary swap screen must never offer a retired provider. Not automatic: a registered
    // entry resolves through `provider(id:)` (which tracking needs). Confidential providers are
    // offered alongside the others while the Private swap tab is hidden; `confidential` stays on
    // the info so the exclusion can be restored here.
    public static func swappableProviders(ids: [String]) -> [IMultiSwapProvider] {
        ids
            .filter { !retiredProviderIds.contains($0) }
            .compactMap { provider(id: $0) }
    }

    public static func providerName(id: String) -> String? {
        providerInfo(id: id)?.name ?? retiredProviderNames[id]
    }

    // test seam: registry is global mutable state
    static func reset() {
        resolvers = []
    }
}

public enum SwapProviderResolver: ISwapProviderResolver {
    public struct Entry {
        public let info: USwapProviderInfo
        public let makeProvider: () -> IMultiSwapProvider

        public init(info: USwapProviderInfo, makeProvider: @escaping () -> IMultiSwapProvider) {
            self.info = info
            self.makeProvider = makeProvider
        }
    }

    private static let entries: [String: Entry] = Dictionary(
        uniqueKeysWithValues: [
            thorChainUSwapEntry(info: .thorChain),
            thorChainMemolessUSwapEntry(info: .thorChainMemoless),
            thorChainUSwapEntry(info: .maya),
            defaultUSwapEntry(info: .near),
            lifiUSwapEntry(info: .lifi),
            defaultUSwapEntry(info: .circle),
            jupiterUSwapEntry(info: .jupiter),
            oneInchUSwapEntry(info: .oneInch),
            barterUSwapEntry(info: .barter),
            uniswapUSwapEntry(info: .uniswap),
            pancakeSwapUSwapEntry(info: .pancakeSwap),
            stellarUSwapEntry(info: .stellarDex),
            axelarUSwapEntry(info: .axelarIts),
            houdiniPrivateUSwapEntry(info: .houdiniPrivate),
        ].map { entry in
            (entry.info.id, entry)
        }
    )

    // Accessible so Core and the app can build a single shared USwap API instance for all swap,
    // provider-manager, refund-contact, private-send, and cross-pay callers.
    public static func uSwapApi(networkManager: NetworkManager) -> USwapMultiSwapApi {
        guard let baseURL = URL(string: "\(AppConfig.swapApiUrl)/v3") else {
            preconditionFailure("Invalid Swap API URL: \(AppConfig.swapApiUrl)")
        }

        return USwapMultiSwapApi(
            baseURL: baseURL,
            apiKey: AppConfig.uswapApiKey,
            networkManager: networkManager
        )
    }

    private static var sharedApi: USwapMultiSwapApi {
        Core.shared.uSwapApi
    }

    private static func defaultUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { defaultUSwapProvider(info: info) })
    }

    private static func jupiterUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { jupiterUSwapProvider(info: info) })
    }

    private static func barterUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { barterUSwapProvider(info: info) })
    }

    private static func stellarUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { stellarUSwapProvider(info: info) })
    }

    private static func oneInchUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { oneInchUSwapProvider(info: info) })
    }

    private static func uniswapUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { uniswapUSwapProvider(info: info) })
    }

    private static func pancakeSwapUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { pancakeSwapUSwapProvider(info: info) })
    }

    private static func lifiUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { lifiUSwapProvider(info: info) })
    }

    private static func axelarUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { axelarUSwapProvider(info: info) })
    }

    private static func thorChainUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { thorChainUSwapProvider(info: info) })
    }

    private static func thorChainMemolessUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { thorChainMemolessUSwapProvider(info: info) })
    }

    private static func houdiniPrivateUSwapEntry(info: USwapProviderInfo) -> Entry {
        Entry(info: info, makeProvider: { houdiniPrivateUSwapProvider(info: info) })
    }

    private static func defaultUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let subProvider = defaultUSwapSubProvider(info: info, api: sharedApi)
        return uSwapProvider(subProvider: subProvider)
    }

    private static func jupiterUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = JupiterUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: nil,
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
            tracker: uSwapTracker(api: api)
        )

        return uSwapProvider(subProvider: subProvider)
    }

    private static func barterUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = BarterUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: nil,
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
            tracker: uSwapTracker(api: api)
        )

        return uSwapProvider(subProvider: subProvider)
    }

    private static func stellarUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = StellarUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: nil,
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
            tracker: uSwapTracker(api: api)
        )

        return uSwapProvider(subProvider: subProvider)
    }

    private static func oneInchUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = OneInchUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: nil,
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
            tracker: uSwapTracker(api: api)
        )

        return uSwapProvider(subProvider: subProvider)
    }

    private static func uniswapUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = UniswapUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: nil,
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
            tracker: uSwapTracker(api: api)
        )

        return uSwapProvider(subProvider: subProvider)
    }

    private static func pancakeSwapUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = PancakeSwapUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: nil,
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
            tracker: uSwapTracker(api: api)
        )

        return uSwapProvider(subProvider: subProvider)
    }

    private static func lifiUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = LifiUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: nil,
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
            tracker: uSwapTracker(api: api)
        )

        return uSwapProvider(subProvider: subProvider)
    }

    private static func houdiniPrivateUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = HoudiniPrivateUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: USwapAssetRepository(
                providerId: info.id,
                api: api,
                storage: Core.shared.swapAssetStorage
            ),
            commitRequestBuilder: USwapCommitRequestBuilder(
                providerId: info.id,
                shouldIncludeSourceAddress: { _ in false }
            ),
            tracker: uSwapTracker(api: api)
        )

        return uSwapProvider(subProvider: subProvider)
    }

    private static func axelarUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = DefaultUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: USwapAssetRepository(
                providerId: info.id,
                api: api,
                storage: Core.shared.swapAssetStorage
            ),
            commitRequestBuilder: USwapCommitRequestBuilder(
                providerId: info.id,
                shouldIncludeSourceAddress: { token in
                    token.blockchain.type.isEvm ||
                        token.blockchainType == .tron ||
                        token.blockchainType == .ton ||
                        token.blockchainType == .solana ||
                        token.blockchainType == .stellar
                }
            ),
            tracker: uSwapTracker(api: api)
        )

        return uSwapProvider(subProvider: subProvider)
    }

    // Shared by vault-deposit (`thorchain_deposit`) providers (`THORCHAIN`, `MAYACHAIN`).
    private static func thorChainUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = DefaultUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: USwapAssetRepository(
                providerId: info.id,
                api: api,
                storage: Core.shared.swapAssetStorage
            ),
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
            tracker: uSwapTracker(api: api),
            supportsSourceToken: { supportsThorChainDeposit(token: $0, providerId: info.id) }
        )

        return uSwapProvider(subProvider: subProvider)
    }

    // Scoped strictly to native ZEC sells (`transfer` execution encoding the swap reference in the
    // last 5 zatoshi digits): ZEC sells cannot use direct THORChain transparent OP_RETURN on iOS,
    // while non-ZEC chains already route through `THORCHAIN` (`thorchain_deposit`).
    // `shouldIncludeSourceAddress: { _ in false }` ensures `/v3/preview` sends transparent
    // `refundAddress` without `sourceAddress` even when `/v3/rate` publishes `addressRules.source`.
    private static func thorChainMemolessUSwapProvider(info: USwapProviderInfo) -> IMultiSwapProvider {
        let api = sharedApi
        let subProvider = DefaultUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: USwapAssetRepository(
                providerId: info.id,
                api: api,
                storage: Core.shared.swapAssetStorage
            ),
            commitRequestBuilder: USwapCommitRequestBuilder(
                providerId: info.id,
                shouldIncludeSourceAddress: { _ in false }
            ),
            tracker: uSwapTracker(api: api),
            supportsSourceToken: { supportsThorChainMemoless(token: $0) }
        )

        return uSwapProvider(subProvider: subProvider)
    }

    static func supportsThorChainMemoless(token: Token) -> Bool {
        token.blockchainType == .zcash && token.type.isNative
    }

    // A vault deposit needs the swap memo to reach the vault. iOS builders can carry it on:
    // - EVM chains (`evm_contract_call` -> router `depositWithExpiry` calldata)
    // - UTXO chains (`utxo_op_return`: BTC, BCH, ECASH, LTC, DASH, DOGE)
    // - Settlement chains (`cosmos_memo`: THORChain RUNE/TCY/RUJI/Secured Assets, MayaChain CACAO)
    // - Native Cosmos Hub on THORCHAIN (`cosmos_memo` with `inboundAddress` -> Cosmos bank `MsgSend`
    //   carrying `TxBody.memo`; never `MsgDeposit`)
    // - TRON on THORCHAIN (validated server-built `TransferContract` / TRC-20 `TriggerSmartContract`
    //   carrying the swap memo in `raw_data.data` or router `depositWithExpiry` calldata)
    // - Native SOL on THORCHAIN (locally built & validated Legacy SystemProgram Transfer + SPL Memo v2)
    // - Native XRP on THORCHAIN (local `XrpKit.sendXrp` carrying the swap memo in XRPL `Memos`)
    // - Zcash on MAYACHAIN ONLY (via Maya's `delivery.shieldedMemoAddress`); THORChain ZEC sells
    //   require transparent OP_RETURN which ZcashAdapter cannot build, so ZEC sell is excluded for
    //   THORCHAIN (buying ZEC remains supported with transparent/TEX destinations).
    // TON, Stellar, Monero, Zano, and Near (plus non-native SOL/XRP/Cosmos tokens) are excluded as sell chains
    // so users never hit confirmation errors.
    static func supportsThorChainDeposit(token: Token, providerId: String) -> Bool {
        let blockchainType = token.blockchainType
        if blockchainType.isEvm {
            return true
        }

        let normalizedProviderId = providerId.uppercased()

        switch blockchainType {
        case .bitcoin, .bitcoinCash, .ecash, .litecoin, .dash, .dogecoin, .thorChain, .mayaChain:
            return true
        case .tron:
            guard normalizedProviderId == USwapProviderInfo.thorChain.id else {
                return false
            }
            switch token.type {
            case .native, .eip20:
                return true
            default:
                return false
            }
        case .solana, .xrp, .cosmos:
            return normalizedProviderId == USwapProviderInfo.thorChain.id && token.type.isNative
        case .zcash:
            return normalizedProviderId == USwapProviderInfo.maya.id
        default:
            return false
        }
    }

    private static func defaultUSwapSubProvider(info: USwapProviderInfo, api: USwapMultiSwapApi) -> DefaultUSwapSubProvider {
        DefaultUSwapSubProvider(
            info: info,
            api: api,
            assetRepository: USwapAssetRepository(
                providerId: info.id,
                api: api,
                storage: Core.shared.swapAssetStorage
            ),
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
            tracker: uSwapTracker(api: api)
        )
    }

    private static func uSwapProvider(subProvider: USwapSubProvider) -> IMultiSwapProvider {
        USwapMultiSwapProvider(
            subProvider: subProvider,
            rateQuoteFactory: uSwapRateQuoteFactory(),
            finalQuoteFactory: uSwapFinalQuoteFactory()
        )
    }

    private static func uSwapRateQuoteFactory() -> USwapRateQuoteFactory {
        USwapRateQuoteFactory(
            builders: [
                USwapAllowanceRateQuoteBuilder(allowanceHelper: MultiSwapAllowanceHelper()),
                USwapPlainRateQuoteBuilder(),
            ]
        )
    }

    private static func uSwapFinalQuoteFactory() -> USwapFinalQuoteFactory {
        let adapterManager = Core.shared.adapterManager

        return USwapFinalQuoteFactory(
            builders: [
                USwapEvmFinalQuoteBuilder(
                    evmBlockchainManager: Core.shared.evmBlockchainManager,
                    evmFeeEstimator: EvmFeeEstimator(),
                    adapterManager: adapterManager
                ),
                USwapUtxoFinalQuoteBuilder(adapterManager: adapterManager),
                USwapTronFinalQuoteBuilder(
                    tronKitManager: Core.shared.tronAccountManager.tronKitManager,
                    adapterManager: adapterManager
                ),
                USwapZcashFinalQuoteBuilder(adapterManager: adapterManager),
                USwapTonFinalQuoteBuilder(accountManager: Core.shared.accountManager, adapterManager: adapterManager),
                USwapStellarFinalQuoteBuilder(adapterManager: adapterManager),
                USwapMoneroFinalQuoteBuilder(adapterManager: adapterManager),
                USwapZanoFinalQuoteBuilder(adapterManager: adapterManager),
                USwapSolanaFinalQuoteBuilder(adapterManager: adapterManager, solanaKitManager: Core.shared.solanaKitManager),
                USwapXrpFinalQuoteBuilder(adapterManager: adapterManager),
                USwapThorChainFinalQuoteBuilder(adapterManager: adapterManager),
                USwapNearFinalQuoteBuilder(adapterManager: adapterManager),
            ]
        )
    }

    private static func uSwapTracker(api: USwapMultiSwapApi) -> USwapTracker {
        USwapTracker(
            api: api,
            shouldSimulateFailure: {
                AppConfig.showDevTools && Core.shared.localStorage.simulateFailSwap == .server
            }
        )
    }

    public static func providerInfo(id: String) -> USwapProviderInfo? {
        entries[id]?.info
    }

    public static func provider(id: String) -> IMultiSwapProvider? {
        entries[id]?.makeProvider()
    }
}
