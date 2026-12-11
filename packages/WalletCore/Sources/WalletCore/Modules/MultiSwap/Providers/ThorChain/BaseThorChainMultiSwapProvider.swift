import Alamofire
import BigInt
import BitcoinCore
import Combine
import EvmKit
import Foundation
import HsToolKit
import MarketKit
import ObjectMapper
import SwiftUI
import ThorChainKit

// Thwallet keeps the native, THORNode-quoted THORChain provider (upstream serves THORChain through
// its USwap backend since 798917fa2). Quotes go straight to THORNode with no wallet affiliate; see
// ThorChainAffiliatePolicy. The Maya hooks below are inert: Thwallet routes Maya through USwap.
class BaseThorChainMultiSwapProvider: IMultiSwapProvider {
    private let assetMapExpiration: TimeInterval = 60 * 60

    let networkManager = Core.shared.networkManager
//    let networkManager = NetworkManager(logger: Logger(minLogLevel: .debug))
    private let tracker: USwapTracker
    let adapterManager = Core.shared.adapterManager
    private let evmBlockchainManager = Core.shared.evmBlockchainManager
    private let swapAssetStorage = Core.shared.swapAssetStorage
    private let allowanceHelper = MultiSwapAllowanceHelper()
    private let evmFeeEstimator = EvmFeeEstimator()
    private var assetMap = [String: String]()
    private let syncSubject = PassthroughSubject<Void, Never>()
    private var assetStorageId: String { "\(id)-assets-v2" }

    init(tracker: USwapTracker) {
        self.tracker = tracker
        assetMap = (try? swapAssetStorage.swapAssetMap(provider: assetStorageId, as: String.self)) ?? [:]
        syncAssets()
    }

    var baseUrl: String { fatalError("Must be overridden by subclass") }
    // THORChain exposes secured assets (BTC-BTC, ETH-ETH, …) via /securedassets and makes
    // them swappable through the standard `=:` memo. Maya has none, so it stays false.
    var securedAssetsSupported: Bool { false }
    var id: String { fatalError("Must be overridden by subclass") }
    var name: String { fatalError("Must be overridden by subclass") }
    var type: SwapProviderType? { fatalError("Must be overridden by subclass") }
    var icon: String { fatalError("Must be overridden by subclass") }

    var syncPublisher: AnyPublisher<Void, Never>? {
        syncSubject.eraseToAnyPublisher()
    }

    var affiliate: String? {
        nil
    }

    var affiliateBps: Int? {
        nil
    }

    var streamingInterval: Int { 1 }

    // The settlement coin backs every pool and is never listed among them: THOR.RUNE on
    // THORChain, MAYA.CACAO on Maya (where THOR.RUNE is an ordinary external pool).
    var settlementBlockchainType: BlockchainType { .thorChain }
    var settlementAsset: String { "THOR.RUNE" }

    // Base-unit scale the protocol quotes an amount in. Every pool asset is 1e8
    // regardless of its real decimals; the lone exception is the settlement chain's own
    // native coin, quoted in native decimals — 1e8 for RUNE, 1e10 for CACAO. Encoding
    // CACAO at 1e8 sends a 100x-too-small amount and the quote fails with
    // "not enough asset to pay for fees".
    func protocolDecimals(token: Token) -> Int {
        token.type == .native && token.blockchainType == settlementBlockchainType ? token.decimals : 8
    }

    func supports(tokenIn: Token, tokenOut: Token) -> Bool {
        assetMap[tokenIn.tokenQuery.id.lowercased()] != nil && assetMap[tokenOut.tokenQuery.id.lowercased()] != nil
    }

    func quote(tokenIn: Token, tokenOut: Token, amountIn: Decimal) async throws -> MultiSwapQuote {
        // Dry quote only: the account may be unable to receive tokenOut (external-recipient
        // swap), and a price can be quoted without a destination. Every confirmation path
        // resolves strictly — see swapQuote(allowMissingDestination:).
        let swapQuote = try await swapQuote(tokenIn: tokenIn, tokenOut: tokenOut, amountIn: amountIn, allowMissingDestination: true)

        let blockchainType = tokenIn.blockchainType

        switch blockchainType {
        case .arbitrumOne, .avalanche, .base, .binanceSmartChain, .ethereum:
            guard let router = swapQuote.router else {
                throw SwapError.noRouterAddress
            }

            return await EvmMultiSwapQuote(
                expectedBuyAmount: swapQuote.expectedAmountOut,
                allowanceState: allowanceHelper.allowanceState(spenderAddress: .init(raw: router), token: tokenIn, amount: amountIn),
                estimatedTime: estimatedTime(swapQuote, tokenOut: tokenOut)
            )
        case .bitcoin, .bitcoinCash, .dash, .dogecoin, .litecoin, .zcash:
            return ThorChainUtxoMultiSwapQuote(
                expectedBuyAmount: swapQuote.expectedAmountOut,
                estimatedTime: swapQuote.totalSwapSeconds,
                recommendedGasRate: swapQuote.recommendedGasRate,
                gasRateUnits: swapQuote.gasRateUnits,
                dustThreshold: swapQuote.dustThreshold
            )
        case .thorChain, .mayaChain, .cosmos:
            return MultiSwapQuote(expectedBuyAmount: swapQuote.expectedAmountOut, estimatedTime: swapQuote.totalSwapSeconds)
        default:
            throw SwapError.unsupportedTokenIn
        }
    }

    func confirmationQuote(multiSwapQuote _: MultiSwapQuote, tokenIn: Token, tokenOut: Token, amountIn: Decimal, slippage: Decimal, recipient: String?, transactionSettings: TransactionSettings?) async throws -> SwapFinalQuote {
        // Resolve the output recipient strictly, before any quote is requested: the same address is
        // sent to THORNode as `destination`, checked against the returned memo, and shown on the
        // confirmation screen. Dry quotes never reach this path.
        let toAddress = try await thorChainConfirmationDestination(recipient: recipient) {
            try await resolveDestination(recipient: nil, token: tokenOut)
        }
        try Self.validateDestination(toAddress, tokenOut: tokenOut)

        let swapQuote = try await swapQuote(tokenIn: tokenIn, tokenOut: tokenOut, amountIn: amountIn, slippage: slippage, recipient: toAddress)

        // Validate the node's memo before constructing any deposit transaction.
        let memo = try swapQuote.requiredMemo(expectedDestination: toAddress, blockchainType: tokenOut.blockchainType)

        let finalQuote: SwapFinalQuote
        switch tokenIn.blockchainType {
        case .arbitrumOne, .avalanche, .base, .binanceSmartChain, .ethereum:
            guard let router = swapQuote.router, !router.isEmpty else {
                throw SwapError.noRouterAddress
            }
            guard let inboundAddress = swapQuote.inboundAddress, !inboundAddress.isEmpty else {
                throw SwapError.noInboundAddress
            }

            // A vault deposit reaches the vault either directly (native coin, memo as calldata) or
            // through the router's depositWithExpiry (ERC-20). Both targets come from this quote.
            let transactionData: TransactionData

            switch tokenIn.type {
            case .native:
                transactionData = try TransactionData(
                    to: EvmKit.Address(hex: inboundAddress),
                    value: tokenIn.fractionalMonetaryValue(value: amountIn),
                    input: Data(memo.utf8)
                )
            case let .eip20(address):
                let method = try DepositWithExpiryMethod(
                    inboundAddress: EvmKit.Address(hex: inboundAddress),
                    asset: EvmKit.Address(hex: address),
                    amount: tokenIn.fractionalMonetaryValue(value: amountIn),
                    memo: memo,
                    expiry: BigUInt(UInt64(Date().timeIntervalSince1970) + 1 * 60 * 60)
                )

                transactionData = try TransactionData(
                    to: EvmKit.Address(hex: router),
                    value: 0,
                    input: method.encodedABI()
                )
            default:
                throw SwapError.invalidTokenInType
            }

            let blockchainType = tokenIn.blockchainType
            let gasPriceData = transactionSettings?.gasPriceData
            var evmFeeData: EvmFeeData?
            var transactionError: Error?

            guard let evmKitWrapper = try evmBlockchainManager.evmKitManager(blockchainType: blockchainType).evmKitWrapper else {
                throw SwapError.noEvmKit
            }

            if let gasPriceData {
                do {
                    let _evmFeeData = try await evmFeeEstimator.estimateFee(evmKitWrapper: evmKitWrapper, transactionData: transactionData, gasPriceData: gasPriceData)
                    evmFeeData = _evmFeeData

                    try Self.validateBalance(evmKitWrapper: evmKitWrapper, transactionData: transactionData, evmFeeData: _evmFeeData, gasPriceData: gasPriceData)
                } catch {
                    transactionError = error
                }
            }

            // router-approve intent: eip20 deposits pull via the router's transferFrom
            // (native deposits transfer directly to the inbound address and carry no approval)
            let approval = (try? EvmKit.Address(hex: router)).flatMap { SwapApproval.build(spender: $0, tokenIn: tokenIn, amountIn: amountIn) }

            finalQuote = EvmSwapFinalQuote(
                expectedBuyAmount: swapQuote.expectedAmountOut,
                transactionData: transactionData,
                transactionError: transactionError,
                slippage: slippage,
                recipient: recipient,
                estimatedTime: estimatedTime(swapQuote, tokenOut: tokenOut),
                gasPrice: gasPriceData?.userDefined,
                evmFeeData: evmFeeData,
                nonce: transactionSettings?.nonce,
                approval: approval,
                toAddress: toAddress
            )
        case .bitcoin, .bitcoinCash, .dash, .dogecoin, .litecoin:
            // A memo-less or vault-less UTXO transfer is unrecoverable: never build one.
            guard let inboundAddress = swapQuote.inboundAddress, !inboundAddress.isEmpty else {
                throw SwapError.noInboundAddress
            }

            var transactionError: Error?
            var sendInfo: SendInfo?
            var params: SendParameters?

            guard let adapter = adapterManager.adapter(for: tokenIn) as? BitcoinBaseAdapter else {
                throw SwapError.noAdapter
            }

            do {
                let policy = try thorChainUtxoSendPolicy(
                    tokenIn: tokenIn,
                    transactionSettings: transactionSettings,
                    recommendedGasRate: swapQuote.recommendedGasRate,
                    gasRateUnits: swapQuote.gasRateUnits,
                    dustThreshold: swapQuote.dustThreshold
                )

                let value = adapter.convertToSatoshi(value: amountIn)
                if value < policy.minimumSendValue {
                    throw BitcoinCoreErrors.SendValueErrors.dust(policy.minimumSendValue)
                }

                // The vault refunds to the transaction's first input and cannot pay a taproot
                // address, so only non-taproot UTXOs are spent and change returns to the first input.
                let _params = SendParameters(
                    address: inboundAddress,
                    value: value,
                    feeRate: policy.feeRate,
                    memo: memo,
                    utxoFilters: policy.utxoFilters,
                    changeToFirstInput: true
                )

                sendInfo = try adapter.sendInfo(params: _params)
                params = _params
            } catch {
                transactionError = error
            }

            finalQuote = UtxoSwapFinalQuote(
                expectedBuyAmount: swapQuote.expectedAmountOut,
                sendParameters: params,
                slippage: slippage,
                recipient: recipient,
                estimatedTime: swapQuote.totalSwapSeconds,
                transactionError: transactionError,
                fee: sendInfo?.fee,
                toAddress: toAddress
            )
        case .thorChain, .mayaChain, .cosmos:
            // A settlement-native input (RUNE, CACAO) has no vault to pay into and takes
            // a MsgDeposit; anything quoted with an inbound address (including Cosmos Hub ATOM)
            // is a plain bank transfer. Cosmos Hub has no MsgDeposit and MUST have an inbound vault.
            let network: ThorChainKit.Network
            switch tokenIn.blockchainType {
            case .mayaChain: network = .mayaMainnet
            case .cosmos: network = .cosmosMainnet
            default: network = .mainnet
            }

            let kind: ThorChainExecutable.Kind
            if let inboundAddress = swapQuote.inboundAddress, !inboundAddress.isEmpty {
                let recipient = try Self.validateCosmosFamilyInboundAddress(inboundAddress, network: network)
                kind = .send(recipient: recipient)
            } else {
                guard tokenIn.blockchainType != .cosmos else {
                    throw SwapError.noInboundAddress
                }
                guard let assetNotation = assetMap[tokenIn.tokenQuery.id.lowercased()] else {
                    throw SwapError.unsupportedTokenIn
                }
                kind = try .deposit(asset: ThorChainKit.Asset(notation: assetNotation))
            }

            let adapter = adapterManager.adapter(for: tokenIn) as? ThorChainAdapter
            let fee: Decimal?
            if let adapter {
                fee = await adapter.refreshFee()
            } else {
                fee = nil
            }
            // The fee is always paid in the chain's native coin, on top of the amount swapped.
            var transactionError: Error?
            if let adapter, let fee {
                let insufficient = adapter.isNativeCoin
                    ? amountIn + fee > adapter.availableBalance
                    : amountIn > adapter.availableBalance || fee > adapter.runeAvailableBalance
                if insufficient {
                    transactionError = ThorChainKit.SendError.insufficientBalance
                }
            }

            finalQuote = ThorChainSwapFinalQuote(
                amountIn: amountIn,
                expectedAmountOut: swapQuote.expectedAmountOut,
                recipient: recipient,
                slippage: slippage,
                estimatedTime: swapQuote.totalSwapSeconds,
                kind: kind,
                memo: memo,
                fee: fee,
                transactionError: transactionError,
                toAddress: toAddress
            )

        default:
            throw SwapError.unsupportedTokenIn
        }
        // Display metadata only; the executable keeps the address and memo it was built with.
        finalQuote.setDeposit(address: swapQuote.inboundAddress, memo: memo)
        return finalQuote
    }

    private func estimatedTime(_ swapQuote: SwapQuote, tokenOut: Token) -> TimeInterval {
        let inbound = swapQuote.inboundConfirmationSeconds ?? 0
        let swap = swapQuote.streamingSwapSeconds ?? 6
        let outbound = (swapQuote.outboundDelaySeconds ?? 6) + (tokenOut.blockchainType.blockTime ?? 6)
        return inbound + swap + outbound
    }

    func preSwapView(step: MultiSwapPreSwapStep, tokenIn: Token, tokenOut _: Token, amount: Decimal, isPresented: Binding<Bool>, onSuccess: @escaping () -> Void) -> AnyView {
        allowanceHelper.preSwapView(step: step, tokenIn: tokenIn, amount: amount, isPresented: isPresented, onSuccess: onSuccess)
    }

    func track(swap: Swap) async throws -> Swap {
        // A record carrying a backend order id (`uuid`) is tracked through POST /v3/track.
        if let providerSwapId = swap.providerSwapId, !providerSwapId.isEmpty {
            return try await tracker.track(swap: swap, request: .swap(uuid: providerSwapId, inboundTxHash: swap.txHash))
        }

        // Native direct THORChain swaps have no aggregator `uuid` -> track directly against
        // THORNode GET {baseUrl}/tx/status/{hash} (POST /v3/track/thorchain does not exist in v3).
        return await ThorNodeSwapTracker.track(
            swap: swap,
            baseUrl: baseUrl,
            networkManager: networkManager,
            expectedFromAsset: assetMap[swap.tokenIn.tokenQuery.id.lowercased()],
            expectedToAsset: assetMap[swap.tokenOut.tokenQuery.id.lowercased()]
        )
    }

    /// - Parameter allowMissingDestination: pass true ONLY for dry quotes. The account may be
    /// unable to receive tokenOut (external-recipient swap), and a price can be quoted without a
    /// destination — the node then answers without a memo, which a dry quote never reads. Every
    /// path that builds a signable transaction must leave this false: a quote whose destination
    /// silently failed to resolve carries no memo, and a memo-less inbound transfer is an
    /// unrecoverable donation to the vault.
    func swapQuote(tokenIn: Token, tokenOut: Token, amountIn: Decimal, slippage: Decimal? = nil, recipient: String? = nil, params: Parameters? = nil, allowMissingDestination: Bool = false) async throws -> SwapQuote {
        guard let assetIn = assetMap[tokenIn.tokenQuery.id.lowercased()] else {
            throw SwapError.unsupportedTokenIn
        }

        guard let assetOut = assetMap[tokenOut.tokenQuery.id.lowercased()] else {
            throw SwapError.unsupportedTokenOut
        }

        let amount = (amountIn * pow(10, protocolDecimals(token: tokenIn))).roundedDown(decimal: 0)

        let destination: String?
        if allowMissingDestination {
            destination = try? await resolveDestination(recipient: recipient, token: tokenOut)
        } else {
            destination = try await resolveDestination(recipient: recipient, token: tokenOut)
        }

        var parameters = Self.quoteParameters(
            assetIn: assetIn,
            assetOut: assetOut,
            amount: amount,
            destination: destination,
            streamingInterval: streamingInterval,
            slippage: slippage,
            affiliate: affiliate,
            affiliateBps: affiliateBps
        )

        if let params {
            parameters.merge(params) { _, custom in
                custom
            }
        }

        let quote: SwapQuote = try await networkManager.fetch(url: "\(baseUrl)/quote/swap", parameters: parameters)
        // The decoder normalizes at 1e8; a settlement-native output (and its fees, which
        // the node denominates in the output asset) arrives at native decimals instead.
        return quote.rescalingOutput(extraDecimals: protocolDecimals(token: tokenOut) - 8)
    }

    // The THORNode /quote/swap query. The affiliate pair is added only when BOTH are set;
    // ThorChainMultiSwapProvider supplies nil for both (ThorChainAffiliatePolicy), so a direct
    // THORChain quote carries neither `affiliate` nor `affiliate_bps`.
    static func quoteParameters(
        assetIn: String,
        assetOut: String,
        amount: Decimal,
        destination: String?,
        streamingInterval: Int,
        slippage: Decimal?,
        affiliate: String?,
        affiliateBps: Int?
    ) -> Parameters {
        var parameters: Parameters = [
            "from_asset": assetIn,
            "to_asset": assetOut,
            "amount": amount.description,
            "streaming_interval": streamingInterval,
            "streaming_quantity": 0,
        ]

        if let destination {
            parameters["destination"] = destination
        }

        if let slippage {
            parameters["liquidity_tolerance_bps"] = Int((slippage * 100).roundedDown(decimal: 0).description)
        }

        if let affiliate, let affiliateBps {
            parameters["affiliate"] = affiliate
            parameters["affiliate_bps"] = affiliateBps
        }

        return parameters
    }

    func resolveDestination(recipient: String?, token: Token) async throws -> String {
        if let recipient {
            return recipient
        }

        return try await DestinationHelper.resolveDestination(token: token).address
    }

    static func validateCosmosFamilyInboundAddress(
        _ inboundAddress: String,
        network: ThorChainKit.Network
    ) throws -> ThorChainKit.Address {
        guard !inboundAddress.isEmpty,
              inboundAddress == inboundAddress.trimmingCharacters(in: .whitespacesAndNewlines),
              inboundAddress == inboundAddress.lowercased()
        else {
            throw SwapError.noInboundAddress
        }
        let recipient = try ThorChainKit.Address(inboundAddress, network: network)
        guard recipient.raw == inboundAddress else {
            throw SwapError.noInboundAddress
        }
        return recipient
    }

    // THORChain pays ZEC only to a transparent address. The recipient screen may admit a unified
    // one when /v3/providers lists this id as vault-settled (MultiSwapProviderManager
    // .deliversShieldedZcash), so the native route refuses it here before quoting.
    static func validateDestination(_ destination: String, tokenOut: Token) throws {
        guard tokenOut.blockchainType == .zcash else {
            return
        }

        guard destination.hasPrefix("t1") || destination.hasPrefix("t3") else {
            throw SwapError.transparentZcashRequired
        }
    }

    private static func validateBalance(evmKitWrapper: EvmKitWrapper, transactionData: TransactionData, evmFeeData: EvmFeeData, gasPriceData: GasPriceData) throws {
        let evmBalance = evmKitWrapper.evmKit.accountState?.balance ?? 0
        let txAmount = transactionData.value
        let feeAmount = evmFeeData.totalFee(gasPrice: gasPriceData.userDefined)

        if txAmount + feeAmount > evmBalance {
            throw AppError.ethereum(reason: .insufficientBalanceWithFee)
        }
    }

    private func syncAssets() {
        let lastSyncTimetamp = try? swapAssetStorage.lastSyncTimetamp(provider: assetStorageId)

        if let lastSyncTimetamp, Date().timeIntervalSince1970 - lastSyncTimetamp < assetMapExpiration {
            return
        }

        Task { [weak self, networkManager, baseUrl, securedAssetsSupported] in
            let pools: [Pool] = try await networkManager.fetch(url: "\(baseUrl)/pools")

            // Secured assets live in x/bank, not /pools. Fetched defensively: a
            // /securedassets outage must not discard the pool-based map.
            var securedAssets = [SecuredAsset]()
            if securedAssetsSupported {
                securedAssets = await (try? networkManager.fetch(url: "\(baseUrl)/securedassets") as [SecuredAsset]) ?? []
            }

            self?.sync(pools: pools, securedAssets: securedAssets)
        }
    }

    private func sync(pools: [Pool], securedAssets: [SecuredAsset]) {
        var assetMap = [String: String]()

        let availablePools = pools.filter { $0.status.caseInsensitiveCompare("available") == .orderedSame }

        for pool in availablePools {
            let components = pool.asset.components(separatedBy: ".")

            guard let assetBlockchainId = components.first, let assetId = components.last else {
                continue
            }

            guard let blockchainType = blockchainType(assetBlockchainId: assetBlockchainId) else {
                continue
            }

            var tokenQueries: [TokenQuery] = []

            switch blockchainType {
            case .arbitrumOne, .avalanche, .base, .binanceSmartChain, .ethereum, .stellar:
                let components = assetId.components(separatedBy: "-")

                let tokenType: TokenType

                if components.count == 2 {
                    tokenType = .eip20(address: components[1])
                } else {
                    tokenType = .native
                }

                tokenQueries = [TokenQuery(blockchainType: blockchainType, tokenType: tokenType)]

            case .bitcoinCash, .bitcoin, .dash, .dogecoin, .zcash:
                tokenQueries = blockchainType.nativeTokenQueries

            case .thorChain:
                guard let asset = try? ThorChainKit.Asset(notation: pool.asset) else { continue }
                let denom = ThorChainKit.Denom.denom(for: asset)
                tokenQueries = [TokenQuery(blockchainType: .thorChain, tokenType: denom == "rune" ? .native : .thorChainAsset(denom: denom))]

            case .cosmos:
                guard assetId.caseInsensitiveCompare("ATOM") == .orderedSame else { continue }
                tokenQueries = blockchainType.nativeTokenQueries

            case .litecoin:
                let supportedDerivations: [TokenType.Derivation] = [.bip44, .bip49, .bip84]
                tokenQueries = supportedDerivations.map {
                    TokenQuery(blockchainType: .litecoin, tokenType: .derived(derivation: $0))
                }

            default: ()
            }

            for tokenQuery in tokenQueries {
                assetMap[tokenQuery.id.lowercased()] = pool.asset
            }
        }

        assetMap[TokenQuery(blockchainType: settlementBlockchainType, tokenType: .native).id.lowercased()] = settlementAsset

        assetMap.merge(Self.securedAssetMapEntries(securedAssets: securedAssets)) { _, secured in secured }

        try? swapAssetStorage.save(swapAssetMap: assetMap, provider: assetStorageId)
        try? swapAssetStorage.save(lastSyncTimestamp: Date().timeIntervalSince1970, provider: assetStorageId)

        DispatchQueue.main.async {
            self.assetMap = assetMap
            self.syncSubject.send()
        }
    }

    static func securedAssetMapEntries(securedAssets: [SecuredAsset]) -> [String: String] {
        var entries = [String: String]()

        for securedAsset in securedAssets {
            guard let asset = try? ThorChainKit.Asset(notation: securedAsset.asset) else { continue }
            let denom = ThorChainKit.Denom.denom(for: asset)
            entries[TokenQuery(blockchainType: .thorChain, tokenType: .thorChainAsset(denom: denom)).id.lowercased()] = securedAsset.asset
        }

        return entries
    }

    private func blockchainType(assetBlockchainId: String) -> BlockchainType? {
        thorChainBlockchainType(assetBlockchainId: assetBlockchainId)
    }
}

func thorChainBlockchainType(assetBlockchainId: String) -> BlockchainType? {
    switch assetBlockchainId {
    case "ARB": return .arbitrumOne
    case "AVAX": return .avalanche
    case "BASE": return .base
    case "BCH": return .bitcoinCash
    case "BSC": return .binanceSmartChain
    case "BTC": return .bitcoin
    case "DASH": return .dash
    case "DOGE": return .dogecoin
    case "ETH": return .ethereum
    case "GAIA": return .cosmos
    case "LTC": return .litecoin
    case "ZEC": return .zcash
    case "THOR": return .thorChain
    default: return nil
    }
}

func thorChainUtxoFilters(blockchainType: BlockchainType) -> UtxoFilters {
    if blockchainType == .dogecoin {
        return UtxoFilters(scriptTypes: [.p2pkh], maxOutputsCountForInputs: 10)
    }

    return UtxoFilters(scriptTypes: [.p2pkh, .p2wpkhSh, .p2wpkh])
}

func thorChainConfirmationDestination(
    recipient: String?,
    walletDestination: () async throws -> String
) async rethrows -> String {
    if let recipient {
        return recipient
    }

    return try await walletDestination()
}

enum ThorChainUtxoPolicyError: Error, Equatable {
    case invalidGasRateUnits(String?)
    case invalidRecommendedGasRate(Int?)
    case invalidSelectedFeeRate(Int)
    case invalidDustThreshold(Int?)
}

// Preserves THORChain's live DOGE rate (750k) while bounding downstream size × rate arithmetic.
private let thorChainMaximumUtxoGasRate = 1_000_000
// Ten times the live DOGE threshold (1 DOGE), with ample room for other UTXO chains.
private let thorChainMaximumUtxoDustThreshold = 1_000_000_000

func effectiveThorChainFeeRate(
    blockchainType: BlockchainType,
    selectedFeeRate: Int?,
    recommendedGasRate: Int?
) throws -> Int? {
    if let selectedFeeRate, !(1 ... thorChainMaximumUtxoGasRate).contains(selectedFeeRate) {
        throw ThorChainUtxoPolicyError.invalidSelectedFeeRate(selectedFeeRate)
    }
    if let recommendedGasRate, !(1 ... thorChainMaximumUtxoGasRate).contains(recommendedGasRate) {
        throw ThorChainUtxoPolicyError.invalidRecommendedGasRate(recommendedGasRate)
    }

    guard selectedFeeRate != nil || recommendedGasRate != nil else {
        return nil
    }

    var candidates = [selectedFeeRate, recommendedGasRate].compactMap { $0 }
    if blockchainType == .dogecoin {
        candidates.append(DogecoinFeeRateProvider.minimumFeeRate)
    }
    return candidates.max()
}

struct ThorChainUtxoSendPolicy {
    let feeRate: Int
    let minimumSendValue: Int
    let utxoFilters: UtxoFilters
}

func thorChainUtxoSendPolicy(
    tokenIn: Token,
    transactionSettings: TransactionSettings?,
    recommendedGasRate: Int?,
    gasRateUnits: String?,
    dustThreshold: Int?
) throws -> ThorChainUtxoSendPolicy {
    guard gasRateUnits?.caseInsensitiveCompare("satsperbyte") == .orderedSame else {
        throw ThorChainUtxoPolicyError.invalidGasRateUnits(gasRateUnits)
    }

    guard let recommendedGasRate else {
        throw ThorChainUtxoPolicyError.invalidRecommendedGasRate(recommendedGasRate)
    }

    guard let dustThreshold, (1 ... thorChainMaximumUtxoDustThreshold).contains(dustThreshold) else {
        throw ThorChainUtxoPolicyError.invalidDustThreshold(dustThreshold)
    }

    guard let feeRate = try effectiveThorChainFeeRate(
        blockchainType: tokenIn.blockchainType,
        selectedFeeRate: transactionSettings?.satoshiPerByte,
        recommendedGasRate: recommendedGasRate
    ) else {
        throw ThorChainUtxoPolicyError.invalidRecommendedGasRate(recommendedGasRate)
    }

    return ThorChainUtxoSendPolicy(
        feeRate: feeRate,
        minimumSendValue: dustThreshold + 1,
        utxoFilters: thorChainUtxoFilters(blockchainType: tokenIn.blockchainType)
    )
}

class ThorChainUtxoMultiSwapQuote: MultiSwapQuote {
    let recommendedGasRate: Int?
    let gasRateUnits: String?
    let dustThreshold: Int?

    init(expectedBuyAmount: Decimal, estimatedTime: TimeInterval?, recommendedGasRate: Int?, gasRateUnits: String?, dustThreshold: Int?) {
        self.recommendedGasRate = recommendedGasRate
        self.gasRateUnits = gasRateUnits
        self.dustThreshold = dustThreshold
        super.init(expectedBuyAmount: expectedBuyAmount, estimatedTime: estimatedTime)
    }
}

extension BaseThorChainMultiSwapProvider {
    struct Asset {
        let id: String
        let token: Token
    }

    struct Pool: ImmutableMappable {
        let asset: String
        let status: String

        init(map: Map) throws {
            asset = try map.value("asset")
            status = try map.value("status")
        }
    }

    // /securedassets also reports supply and depth; only the asset notation is needed.
    struct SecuredAsset: ImmutableMappable {
        let asset: String

        init(map: Map) throws {
            asset = try map.value("asset")
        }
    }

    struct SwapQuote: ImmutableMappable {
        // Absent when the input is THORChain-native: there is no vault to pay into.
        let inboundAddress: String?
        var expectedAmountOut: Decimal
        // nil when the quote was requested without a destination — see swapQuote(allowMissingDestination:)
        let memo: String?
        let router: String?

        var affiliateFee: Decimal
        var outboundFee: Decimal
        var liquidityFee: Decimal
        var totalFee: Decimal

        let dustThreshold: Int?
        let inboundConfirmationSeconds: TimeInterval?
        let outboundDelaySeconds: TimeInterval?
        let streamingSwapSeconds: TimeInterval?
        let totalSwapSeconds: TimeInterval?
        let recommendedGasRate: Int?
        let gasRateUnits: String?

        init(map: Map) throws {
            // Absent when the input asset is THORChain-native: there is no vault to pay
            // into. Only absence may mean that — a value of the wrong shape is a broken
            // quote, and reading it as absence would turn it into a deposit.
            if map.JSON["inbound_address"] == nil {
                inboundAddress = nil
            } else {
                inboundAddress = try map.value("inbound_address")
            }
            expectedAmountOut = try map.value("expected_amount_out", using: Transform.stringToDecimalTransform) / pow(10, 8)
            // Absent when the quote was requested without a destination (dry quote for a
            // tokenOut the account can't hold). Optional rather than a "" sentinel so every
            // consumer that turns a memo into a signed transfer must handle its absence —
            // a memo-less inbound transfer is an unrecoverable donation to the vault.
            memo = try? map.value("memo")
            router = try? map.value("router")

            affiliateFee = try map.value("fees.affiliate", using: Transform.stringToDecimalTransform) / pow(10, 8)
            outboundFee = try map.value("fees.outbound", using: Transform.stringToDecimalTransform) / pow(10, 8)
            liquidityFee = try map.value("fees.liquidity", using: Transform.stringToDecimalTransform) / pow(10, 8)
            totalFee = try map.value("fees.total", using: Transform.stringToDecimalTransform) / pow(10, 8)

            dustThreshold = try? map.value("dust_threshold", using: Transform.stringToIntTransform)

            inboundConfirmationSeconds = try? map.value("inbound_confirmation_seconds")
            outboundDelaySeconds = try? map.value("outbound_delay_seconds")
            streamingSwapSeconds = try? map.value("streaming_swap_seconds")
            totalSwapSeconds = try? map.value("total_swap_seconds")
            recommendedGasRate = try? map.value("recommended_gas_rate", using: Transform.stringToIntTransform)
            gasRateUnits = try? map.value("gas_rate_units")
        }

        /// The swap instruction to attach to the inbound transfer. Throws instead of
        /// returning an empty string: every caller here turns the result into a signed
        /// transfer, and a memo-less one is an unrecoverable donation to the vault.
        func requiredMemo() throws -> String {
            guard let memo, !memo.isEmpty else {
                throw SwapError.noMemo
            }

            return memo
        }

        func requiredMemo(expectedDestination: String, blockchainType: BlockchainType) throws -> String {
            let memo = try requiredMemo()
            try ThorChainSwapMemo.validate(memo, expectedDestination: expectedDestination, blockchainType: blockchainType)
            return memo
        }

        func rescalingOutput(extraDecimals: Int) -> SwapQuote {
            guard extraDecimals != 0 else { return self }
            let divisor = pow(10, extraDecimals)
            var copy = self
            copy.expectedAmountOut /= divisor
            copy.affiliateFee /= divisor
            copy.outboundFee /= divisor
            copy.liquidityFee /= divisor
            copy.totalFee /= divisor
            return copy
        }
    }

    enum SwapError: Error, LocalizedError {
        case unsupportedTokenIn
        case unsupportedTokenOut
        case noRouterAddress
        case noInboundAddress
        case invalidTokenInType
        case noAdapter
        case noEvmKit
        case noMemo
        case transparentZcashRequired

        public var errorDescription: String? {
            switch self {
            // The only case a user can hit on a quote that looked valid a moment earlier,
            // so it is the one that must not surface as a raw enum name.
            case .noMemo: return "swap.error.no_memo".localized
            case .transparentZcashRequired: return "swap.recipient.error.transparent_zcash_required".localized
            default: return nil
            }
        }
    }
}

extension BaseThorChainMultiSwapProvider {
    class DepositWithExpiryMethod: ContractMethod {
        static let methodSignature = "depositWithExpiry(address,address,uint256,string,uint256)"

        let inboundAddress: EvmKit.Address
        let asset: EvmKit.Address
        let amount: BigUInt
        let memo: String
        let expiry: BigUInt

        init(inboundAddress: EvmKit.Address, asset: EvmKit.Address, amount: BigUInt, memo: String, expiry: BigUInt) {
            self.inboundAddress = inboundAddress
            self.asset = asset
            self.amount = amount
            self.memo = memo
            self.expiry = expiry

            super.init()
        }

        override var methodSignature: String { Self.methodSignature }
        override var arguments: [Any] { [inboundAddress, asset, amount, memo, expiry] }
    }
}
