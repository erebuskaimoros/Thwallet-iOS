import Combine
import Foundation
import MarketKit

public struct USwapBatchRateKey: Hashable {
    public let sellAsset: String
    public let buyAsset: String
    public let chainId: String?

    public init(sellAsset: String, buyAsset: String, chainId: String?) {
        self.sellAsset = sellAsset
        self.buyAsset = buyAsset
        self.chainId = chainId
    }
}

public struct USwapRouteReplay: USwapRateResult.Replay {
    public let addressRules: USwapMultiSwapApi.AddressRules?
    public let sessionId: String?

    public init(addressRules: USwapMultiSwapApi.AddressRules? = nil, sessionId: String? = nil) {
        self.addressRules = addressRules
        self.sessionId = sessionId
    }
}

public protocol USwapSubProvider {
    var info: USwapProviderInfo { get }
    var syncPublisher: AnyPublisher<Void, Never>? { get }

    func slippageSupported(tokenIn: Token, tokenOut: Token) -> Bool
    func supports(tokenIn: Token, tokenOut: Token) -> Bool
    func batchRateKey(tokenIn: Token, tokenOut: Token) -> USwapBatchRateKey?
    var batchApi: USwapMultiSwapApi? { get }
    func prepareBatchRate(tokenIn: Token, tokenOut: Token) async
    func rate(input: USwapRateInput) async throws -> USwapRateResult
    // No side effects: the route for the confirmation screen (carries a `previewToken`)
    func preview(input: USwapPreviewInput) async throws -> USwapPreviewResult
    // Creates the order for a previewed route. Throws `USwapMultiSwapApi.CommitError` on failure.
    func commit(previewToken: String) async throws -> USwapMultiSwapApi.CommitResponse
    func commit(previewToken: String, sessionId: String?) async throws -> USwapMultiSwapApi.CommitResponse
    // Reports the broadcast hash of a committed order (best-effort, after a successful broadcast)
    func reportSigned(uuid: String, inboundTxHash: String) async throws
    func reportSigned(uuid: String, inboundTxHash: String, sessionId: String?) async throws
    func splitRate(tokenIn: Token, tokenOut: Token, amountIn: Decimal, percents: [Int]) async throws -> USwapMultiSwapApi.SplitRoute
    // No side effects, as `preview(input:)`
    func splitPreview(input: USwapSplitPreviewInput) async throws -> USwapSplitPreviewResult
    // Creates the split order. Throws `USwapMultiSwapApi.CommitError` on failure.
    func splitCommit(previewToken: String) async throws -> USwapMultiSwapApi.SplitCommitResponse
    func reportSplitSigned(splitUuid: String, inboundTxHash: String) async throws
    func validateTrustedProvider(tokenIn: Token, amountIn: Decimal) async throws -> Bool?
    func track(swap: Swap) async throws -> Swap
}

// Default hooks so sub-providers and test stubs only implement what they need.
public extension USwapSubProvider {
    func batchRateKey(tokenIn _: Token, tokenOut _: Token) -> USwapBatchRateKey? {
        nil
    }

    var batchApi: USwapMultiSwapApi? {
        nil
    }

    func prepareBatchRate(tokenIn _: Token, tokenOut _: Token) async {}

    func commit(previewToken: String, sessionId _: String?) async throws -> USwapMultiSwapApi.CommitResponse {
        try await commit(previewToken: previewToken)
    }

    func reportSigned(uuid: String, inboundTxHash: String, sessionId _: String?) async throws {
        try await reportSigned(uuid: uuid, inboundTxHash: inboundTxHash)
    }

    func splitRate(tokenIn _: Token, tokenOut _: Token, amountIn _: Decimal, percents _: [Int]) async throws -> USwapMultiSwapApi.SplitRoute {
        throw SplitSwapError.notSupported
    }

    func splitPreview(input _: USwapSplitPreviewInput) async throws -> USwapSplitPreviewResult {
        throw SplitSwapError.notSupported
    }

    func splitCommit(previewToken _: String) async throws -> USwapMultiSwapApi.SplitCommitResponse {
        throw SplitSwapError.notSupported
    }

    func reportSplitSigned(splitUuid _: String, inboundTxHash _: String) async throws {
        throw SplitSwapError.notSupported
    }
}

public struct USwapRateInput {
    public let tokenIn: Token
    public let tokenOut: Token
    public let amountIn: Decimal
    public let slippage: Decimal
    public let sessionId: String?

    public init(tokenIn: Token, tokenOut: Token, amountIn: Decimal, slippage: Decimal, sessionId: String? = nil) {
        self.tokenIn = tokenIn
        self.tokenOut = tokenOut
        self.amountIn = amountIn
        self.slippage = slippage
        self.sessionId = sessionId
    }
}

public struct USwapRateResult {
    public protocol Replay {}

    protocol Carrying: AnyObject {
        var replay: (any Replay)? { get }
    }

    public let response: USwapMultiSwapApi.RateQuote
    public let replay: (any Replay)?

    public init(response: USwapMultiSwapApi.RateQuote, replay: (any Replay)? = nil) {
        self.response = response
        self.replay = replay
    }
}

public struct USwapPreviewInput {
    public let multiSwapQuote: MultiSwapQuote
    public let tokenIn: Token
    public let tokenOut: Token
    public let amountIn: Decimal
    public let slippage: Decimal
    public let recipient: String?
    public let transactionSettings: TransactionSettings?

    public init(
        multiSwapQuote: MultiSwapQuote,
        tokenIn: Token,
        tokenOut: Token,
        amountIn: Decimal,
        slippage: Decimal,
        recipient: String?,
        transactionSettings: TransactionSettings?
    ) {
        self.multiSwapQuote = multiSwapQuote
        self.tokenIn = tokenIn
        self.tokenOut = tokenOut
        self.amountIn = amountIn
        self.slippage = slippage
        self.recipient = recipient
        self.transactionSettings = transactionSettings
    }
}

public struct USwapPreviewResult {
    public let response: USwapMultiSwapApi.SwapResponse
    public let refundAddress: String?
    public let destinationAddress: String

    public init(response: USwapMultiSwapApi.SwapResponse, refundAddress: String?, destinationAddress: String) {
        self.response = response
        self.refundAddress = refundAddress
        self.destinationAddress = destinationAddress
    }
}

public struct USwapSplitPreviewInput {
    public let tokenIn: Token
    public let tokenOut: Token
    public let amountIn: Decimal
    public let recipients: [SplitRecipient]
    public let slippage: Decimal
    public let transactionSettings: TransactionSettings?
}

public struct USwapSplitPreviewResult {
    public let route: USwapMultiSwapApi.SplitRoute
    public let refundAddress: String?
}
