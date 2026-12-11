import Combine
import Foundation
import MarketKit

public class DefaultUSwapSubProvider: USwapSubProvider {
    public let info: USwapProviderInfo
    let api: USwapMultiSwapApi

    private let assetRepository: USwapAssetRepository?
    let commitRequestBuilder: USwapCommitRequestBuilder
    private let tracker: USwapTracker
    // Sell-side capability hook: lets an entry exclude source tokens it cannot execute
    // (e.g. chains whose deposit cannot carry the route's memo) even when the server lists them.
    private let supportsSourceToken: (Token) -> Bool

    public init(
        info: USwapProviderInfo,
        api: USwapMultiSwapApi,
        assetRepository: USwapAssetRepository?,
        commitRequestBuilder: USwapCommitRequestBuilder,
        tracker: USwapTracker,
        supportsSourceToken: @escaping (Token) -> Bool = { _ in true }
    ) {
        self.info = info
        self.api = api
        self.assetRepository = assetRepository
        self.commitRequestBuilder = commitRequestBuilder
        self.tracker = tracker
        self.supportsSourceToken = supportsSourceToken
    }

    public var syncPublisher: AnyPublisher<Void, Never>? {
        assetRepository?.syncPublisher
    }

    public func slippageSupported(tokenIn _: Token, tokenOut _: Token) -> Bool {
        true
    }

    public func supports(tokenIn: Token, tokenOut: Token) -> Bool {
        supportsSourceToken(tokenIn) && asset(token: tokenIn) != nil && asset(token: tokenOut) != nil
    }

    public func batchRateKey(tokenIn: Token, tokenOut: Token) -> USwapBatchRateKey? {
        guard supports(tokenIn: tokenIn, tokenOut: tokenOut),
              let assetIn = asset(token: tokenIn),
              let assetOut = asset(token: tokenOut)
        else {
            return nil
        }

        return USwapBatchRateKey(
            sellAsset: assetIn,
            buyAsset: assetOut,
            chainId: commitRequestBuilder.chainId(token: tokenIn)
        )
    }

    public var batchApi: USwapMultiSwapApi? {
        api
    }

    public func prepareBatchRate(tokenIn: Token, tokenOut: Token) async {
        _ = try? await commitRequestBuilder.destinationAddress(recipient: nil, tokenIn: tokenIn, tokenOut: tokenOut)
    }

    public func rate(input: USwapRateInput) async throws -> USwapRateResult {
        guard let assetIn = asset(token: input.tokenIn) else {
            throw SwapError.unsupportedTokenIn
        }

        guard let assetOut = asset(token: input.tokenOut) else {
            throw SwapError.unsupportedTokenOut
        }

        // Preserve the dry-quote destination resolution and cache so a generated
        // address is replayed by the same request builder during preview/commit.
        _ = try? await commitRequestBuilder.destinationAddress(recipient: nil, tokenIn: input.tokenIn, tokenOut: input.tokenOut)

        let request = USwapMultiSwapApi.RateRequest(
            sellAsset: assetIn,
            buyAsset: assetOut,
            sellAmount: input.amountIn,
            slippage: input.slippage,
            chainId: commitRequestBuilder.chainId(token: input.tokenIn),
            providerIds: [info.id],
            sessionId: input.sessionId
        )
        let result = try await api.rate(request)

        guard let quote = result.quotes.first else {
            throw SwapError.noRoutes
        }

        let replay = USwapRouteReplay(addressRules: quote.addressRules, sessionId: input.sessionId)
        return USwapRateResult(response: quote, replay: replay)
    }

    public func preview(input: USwapPreviewInput) async throws -> USwapPreviewResult {
        guard let assetIn = asset(token: input.tokenIn) else {
            throw SwapError.unsupportedTokenIn
        }

        guard let assetOut = asset(token: input.tokenOut) else {
            throw SwapError.unsupportedTokenOut
        }

        let routeReplay = (input.multiSwapQuote as? USwapRateResult.Carrying)?.replay as? USwapRouteReplay
        let initialRules = routeReplay?.addressRules
        let sessionId = routeReplay?.sessionId

        // Enforce transparent/TEX ZEC destination rules proactively for custom recipients even
        // before hitting `/v3/preview` (or when `/v3/rate` omitted `addressRules`).
        if input.tokenOut.blockchainType == .zcash, let recipient = input.recipient {
            try Self.validateZcashDestination(
                recipient,
                providerId: info.id,
                tokenIn: input.tokenIn,
                tokenOut: input.tokenOut,
                addressRules: initialRules
            )
        }

        let request = try await commitRequestBuilder.build(
            sellAsset: assetIn,
            buyAsset: assetOut,
            sellAmount: input.amountIn,
            slippage: input.slippage,
            tokenIn: input.tokenIn,
            tokenOut: input.tokenOut,
            recipient: input.recipient,
            transactionSettings: input.transactionSettings,
            addressRules: initialRules,
            sessionId: sessionId
        )

        do {
            let response = try await api.preview(request)

            // TC Aggregator v3 (#5 §8 #5): /v3/preview may return 200 carrying `addressRules`
            // (log-only rollout) OR omit `addressRules` entirely. Enforce ZEC destination rules
            // client-side using server `addressRules.destination` when present, falling back to
            // provider policy (e.g. THORCHAIN transparent/TEX only): refuse a non-transparent
            // custom recipient, or re-preview once with our transparent wallet address if
            // own-wallet resolution sent a unified address.
            if input.tokenOut.blockchainType == .zcash,
               let destinationRule = Self.effectiveZcashDestinationRule(
                   providerId: info.id,
                   tokenIn: input.tokenIn,
                   addressRules: response.addressRules
               ),
               !Self.isAllowedZcashDestination(request.destinationAddress, rule: destinationRule)
            {
                if input.recipient != nil {
                    throw BaseThorChainMultiSwapProvider.SwapError.transparentZcashRequired
                }

                let retryRules = response.addressRules ?? USwapMultiSwapApi.AddressRules(destination: destinationRule)
                let retryRequest = try await commitRequestBuilder.build(
                    sellAsset: assetIn,
                    buyAsset: assetOut,
                    sellAmount: input.amountIn,
                    slippage: input.slippage,
                    tokenIn: input.tokenIn,
                    tokenOut: input.tokenOut,
                    recipient: nil,
                    transactionSettings: input.transactionSettings,
                    addressRules: retryRules,
                    sessionId: sessionId
                )

                guard Self.isAllowedZcashDestination(retryRequest.destinationAddress, rule: destinationRule) else {
                    throw BaseThorChainMultiSwapProvider.SwapError.transparentZcashRequired
                }

                let retryResponse = try await api.preview(retryRequest)
                return USwapPreviewResult(
                    response: retryResponse,
                    refundAddress: retryRequest.refundAddress,
                    destinationAddress: retryRequest.destinationAddress
                )
            }

            return USwapPreviewResult(
                response: response,
                refundAddress: request.refundAddress,
                destinationAddress: request.destinationAddress
            )
        } catch {
            if error is BaseThorChainMultiSwapProvider.SwapError {
                throw error
            }
            if USwapMultiSwapApi.isAddressBlacklisted(error) {
                throw USwapMultiSwapProvider.SwapError.addressBlacklisted
            }

            // TC Aggregator v3 ZEC `addressRules` 400 rollout (#5 §3B):
            // if the server rejected our wallet-selected address and supplied `addressRules`,
            // re-resolve using the server's rules and retry once. If an external ZEC recipient
            // violates a transparent-only destination rule, surface the transparent ZEC error.
            if let rulesError = USwapMultiSwapApi.addressRulesError(networkError: error) {
                let destinationDisallowed = rulesError.addressRules.destination.map {
                    !Self.isAllowedZcashDestination(request.destinationAddress, rule: $0)
                } ?? false
                if input.tokenOut.blockchainType == .zcash,
                   input.recipient != nil,
                   rulesError.field == "destinationAddress" || destinationDisallowed
                {
                    throw BaseThorChainMultiSwapProvider.SwapError.transparentZcashRequired
                }

                let retryRequest = try await commitRequestBuilder.build(
                    sellAsset: assetIn,
                    buyAsset: assetOut,
                    sellAmount: input.amountIn,
                    slippage: input.slippage,
                    tokenIn: input.tokenIn,
                    tokenOut: input.tokenOut,
                    recipient: input.recipient,
                    transactionSettings: input.transactionSettings,
                    addressRules: rulesError.addressRules,
                    sessionId: sessionId
                )

                do {
                    let response = try await api.preview(retryRequest)
                    return USwapPreviewResult(
                        response: response,
                        refundAddress: retryRequest.refundAddress,
                        destinationAddress: retryRequest.destinationAddress
                    )
                } catch {
                    if USwapMultiSwapApi.isAddressBlacklisted(error) {
                        throw USwapMultiSwapProvider.SwapError.addressBlacklisted
                    }
                    throw error
                }
            }

            throw error
        }
    }

    public func commit(previewToken: String) async throws -> USwapMultiSwapApi.CommitResponse {
        try await commit(previewToken: previewToken, sessionId: nil)
    }

    public func commit(previewToken: String, sessionId: String?) async throws -> USwapMultiSwapApi.CommitResponse {
        do {
            return try await api.commit(.init(previewToken: previewToken, sessionId: sessionId))
        } catch {
            if error is CancellationError {
                throw error
            }
            throw USwapMultiSwapApi.commitError(networkError: error)
        }
    }

    public func reportSigned(uuid: String, inboundTxHash: String) async throws {
        try await reportSigned(uuid: uuid, inboundTxHash: inboundTxHash, sessionId: nil)
    }

    public func reportSigned(uuid: String, inboundTxHash: String, sessionId: String?) async throws {
        _ = try await api.signed(.init(uuid: uuid, inboundTxHash: inboundTxHash, sessionId: sessionId))
    }

    public func splitRate(tokenIn: Token, tokenOut: Token, amountIn: Decimal, percents: [Int]) async throws -> USwapMultiSwapApi.SplitRoute {
        guard let assetIn = asset(token: tokenIn) else {
            throw SwapError.unsupportedTokenIn
        }

        guard let assetOut = asset(token: tokenOut) else {
            throw SwapError.unsupportedTokenOut
        }

        var request = USwapMultiSwapApi.SplitRequest(
            sellAsset: assetIn,
            sellAmount: amountIn,
            slippage: MultiSwapSlippage.default,
            chainId: commitRequestBuilder.chainId(token: tokenIn),
            outputs: percents.map { .init(buyAsset: assetOut, percent: $0) }
        )
        request.providerIds = [info.id]

        let result = try await api.splitRate(request)

        guard let route = result.routes.first else {
            throw SwapError.noRoutes
        }

        return route
    }

    public func splitPreview(input: USwapSplitPreviewInput) async throws -> USwapSplitPreviewResult {
        guard let assetIn = asset(token: input.tokenIn) else {
            throw SwapError.unsupportedTokenIn
        }

        guard let assetOut = asset(token: input.tokenOut) else {
            throw SwapError.unsupportedTokenOut
        }

        let refundAddress = try await commitRequestBuilder.refundAddress(token: input.tokenIn)

        var request = USwapMultiSwapApi.SplitRequest(
            sellAsset: assetIn,
            sellAmount: input.amountIn,
            slippage: input.slippage,
            chainId: commitRequestBuilder.chainId(token: input.tokenIn),
            outputs: input.recipients.map { .init(buyAsset: assetOut, percent: $0.percent, destinationAddress: $0.address) }
        )
        request.providerId = info.id
        request.sourceAddress = try await commitRequestBuilder.sourceAddress(token: input.tokenIn)
        request.refundAddress = refundAddress
        request.networkFee = USwapCommitRequestBuilder.networkFee(tokenIn: input.tokenIn, transactionSettings: input.transactionSettings)

        let route = try await api.splitPreview(request)

        return USwapSplitPreviewResult(route: route, refundAddress: refundAddress)
    }

    public func splitCommit(previewToken: String) async throws -> USwapMultiSwapApi.SplitCommitResponse {
        do {
            return try await api.splitCommit(.init(previewToken: previewToken))
        } catch {
            if error is CancellationError {
                throw error
            }
            throw USwapMultiSwapApi.commitError(networkError: error)
        }
    }

    public func reportSplitSigned(splitUuid: String, inboundTxHash: String) async throws {
        try await api.splitSigned(splitUuid: splitUuid, inboundTxHash: inboundTxHash)
    }

    public func validateTrustedProvider(tokenIn _: Token, amountIn _: Decimal) async throws -> Bool? {
        true
    }

    public func track(swap: Swap) async throws -> Swap {
        let request: USwapMultiSwapApi.TrackRequest = swap.operation == .splitSwap
            ? .split(splitUuid: swap.providerSwapId, inboundTxHash: swap.txHash)
            : .swap(uuid: swap.providerSwapId, inboundTxHash: swap.txHash)

        return try await tracker.track(
            swap: swap,
            request: request,
            expectedFromAsset: asset(token: swap.tokenIn) ?? swap.fromAsset,
            expectedToAsset: asset(token: swap.tokenOut) ?? swap.toAsset
        )
    }

    func asset(token: Token) -> String? {
        assetRepository?.asset(token: token)
    }
}

extension DefaultUSwapSubProvider {
    static func fallbackZcashDestinationRule(
        providerId: String,
        tokenIn: Token
    ) -> USwapMultiSwapApi.AddressRules.FieldRule? {
        guard !MultiSwapProviderManager.deliversShieldedZcash(
            providerId: providerId,
            tokenIn: tokenIn,
            addressRules: nil
        ) else {
            return nil
        }

        let allowsTex: Bool = switch providerId.uppercased() {
        case USwapProviderInfo.thorChain.id, USwapProviderInfo.thorChainMemoless.id, USwapProviderInfo.maya.id:
            true
        default:
            false
        }

        return USwapMultiSwapApi.AddressRules.FieldRule(
            unified: nil,
            transparent: true,
            tex: allowsTex
        )
    }

    static func effectiveZcashDestinationRule(
        providerId: String,
        tokenIn: Token,
        addressRules: USwapMultiSwapApi.AddressRules?
    ) -> USwapMultiSwapApi.AddressRules.FieldRule? {
        addressRules?.destination ?? fallbackZcashDestinationRule(providerId: providerId, tokenIn: tokenIn)
    }

    static func validateZcashDestination(
        _ destination: String,
        providerId: String,
        tokenIn: Token,
        tokenOut: Token,
        addressRules: USwapMultiSwapApi.AddressRules?
    ) throws {
        guard tokenOut.blockchainType == .zcash,
              let rule = effectiveZcashDestinationRule(
                  providerId: providerId,
                  tokenIn: tokenIn,
                  addressRules: addressRules
              )
        else {
            return
        }

        guard isAllowedZcashDestination(destination, rule: rule) else {
            throw BaseThorChainMultiSwapProvider.SwapError.transparentZcashRequired
        }
    }

    static func isAllowedZcashDestination(_ destination: String, rule: USwapMultiSwapApi.AddressRules.FieldRule) -> Bool {
        let lower = destination.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else {
            return false
        }
        if lower.hasPrefix("t1") || lower.hasPrefix("t3") {
            return rule.transparent != false
        }
        if lower.hasPrefix("tex1") {
            return rule.tex == true
        }
        if lower.hasPrefix("u1") {
            return rule.prefersUnified
        }
        if lower.hasPrefix("zs1") {
            return rule.unified?.receivers.contains { $0.caseInsensitiveCompare("sapling") == .orderedSame } ?? false
        }
        return false
    }

    enum SwapError: Error {
        case unsupportedTokenIn
        case unsupportedTokenOut
        case noRoutes
    }
}
