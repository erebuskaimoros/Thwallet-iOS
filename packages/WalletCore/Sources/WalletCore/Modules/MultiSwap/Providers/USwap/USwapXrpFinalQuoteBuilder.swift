import Foundation
import MarketKit
import XrpKit

final class USwapXrpFinalQuoteBuilder: USwapFinalQuoteBuilder {
    static let maxSerializedMemosBytes = 1024

    private let adapterManager: AdapterManager
    private let networkProvider: () -> XrpKit.Network

    init(adapterManager: AdapterManager, networkProvider: @escaping () -> XrpKit.Network = { XrpKitManager.network }) {
        self.adapterManager = adapterManager
        self.networkProvider = networkProvider
    }

    func supports(input: USwapFinalQuoteFactory.Input) -> Bool {
        input.tokenIn.blockchainType == .xrp
    }

    func build(input: USwapFinalQuoteFactory.Input) async throws -> SwapFinalQuote {
        guard let adapter = adapterManager.adapter(for: input.tokenIn) as? ISendXrpAdapter else {
            throw USwapMultiSwapProvider.SwapError.noXrpAdapter
        }

        if case .thorchainDeposit = input.response.execution {
            return try await Self.buildThorChainDeposit(input: input, adapter: adapter, network: networkProvider())
        }

        guard let deposit = input.deposit else {
            throw USwapMultiSwapProvider.SwapError.noTransactionData
        }

        return try await Self.buildTransfer(input: input, adapter: adapter, deposit: deposit, network: networkProvider())
    }

    static func buildThorChainDeposit(
        input: USwapFinalQuoteFactory.Input,
        adapter: ISendXrpAdapter,
        network: XrpKit.Network
    ) async throws -> SwapFinalQuote {
        let validated = try validatedThorChainDeposit(
            execution: input.response.execution,
            tokenIn: input.tokenIn,
            amountIn: input.amountIn
        )

        let destination = try XrpKit.Kit.resolveDestination(
            address: validated.inboundAddress,
            tag: nil,
            network: network
        )
        // THORChain vault deposits identify swaps solely via XRPL `Memos`, never DestinationTag.
        guard destination.tag == nil else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let fee = adapter.fee
        var transactionError: Error?

        if input.amountIn + fee > adapter.availableXrpBalance {
            transactionError = XrpSendHelper.TransactionError.insufficientXrpBalance(balance: adapter.availableXrpBalance)
        } else {
            transactionError = await XrpSendHelper.destinationError(
                adapter: adapter,
                token: input.tokenIn,
                amount: input.amountIn,
                address: destination.classic,
                destinationTag: nil
            )
        }

        return XrpSwapFinalQuote(
            token: input.tokenIn,
            address: destination.classic,
            amount: input.amountIn,
            destinationTag: nil,
            memo: validated.memo,
            expectedAmountOut: input.response.expectedBuyAmount,
            recipient: input.recipient,
            slippage: input.slippage,
            estimatedTime: input.response.estimatedTime,
            fee: fee,
            transactionError: transactionError,
            toAddress: input.destinationAddress,
            depositAddress: input.response.execution?.depositAddress,
            providerSwapId: input.providerSwapId
        )
    }

    static func buildTransfer(
        input: USwapFinalQuoteFactory.Input,
        adapter: ISendXrpAdapter,
        deposit: USwapFinalQuoteFactory.Input.Deposit,
        network: XrpKit.Network
    ) async throws -> SwapFinalQuote {
        // Thrown, not folded into `transactionError`: on XRP transfer routes the provider credits
        // the deposit by the Payment's DestinationTag, never by a memo, so a text attachment has
        // nowhere to go and a tag the field cannot hold would be truncated into somebody else's
        // order. Either way the deposit would be unmatchable, and an unmatched deposit is unrecoverable.
        let attachmentTag = try USwapMultiSwapApi.Attachment.destinationTag(deposit.attachment)

        // A deposit address may itself be an X-address carrying the tag; a tag on both sides that
        // disagrees fails the route rather than picking one.
        let destination = try XrpKit.Kit.resolveDestination(address: deposit.address, tag: attachmentTag, network: network)

        let fee = adapter.fee
        var transactionError: Error?

        if input.amountIn + fee > adapter.availableXrpBalance {
            transactionError = XrpSendHelper.TransactionError.insufficientXrpBalance(balance: adapter.availableXrpBalance)
        } else {
            transactionError = await XrpSendHelper.destinationError(
                adapter: adapter, token: input.tokenIn, amount: input.amountIn,
                address: destination.classic, destinationTag: destination.tag
            )
        }

        return XrpSwapFinalQuote(
            token: input.tokenIn,
            address: destination.classic,
            amount: input.amountIn,
            destinationTag: destination.tag,
            memo: nil,
            expectedAmountOut: input.response.expectedBuyAmount,
            recipient: input.recipient,
            slippage: input.slippage,
            estimatedTime: input.response.estimatedTime,
            fee: fee,
            transactionError: transactionError,
            toAddress: input.destinationAddress,
            depositAddress: input.response.execution?.depositAddress,
            providerSwapId: input.providerSwapId
        )
    }

    static func validatedThorChainDeposit(
        execution: USwapMultiSwapApi.Execution?,
        tokenIn: Token,
        amountIn: Decimal
    ) throws -> (inboundAddress: String, memo: String) {
        guard case let .thorchainDeposit(_, inboundAddress, memo, _, _, _, _, _) = execution else {
            throw USwapMultiSwapProvider.SwapError.noTransactionData
        }

        guard tokenIn.blockchainType == .xrp, tokenIn.type.isNative else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        guard !amountIn.isNaN, amountIn > 0 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let trimmedInbound = inboundAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInbound.isEmpty,
              inboundAddress == trimmedInbound,
              trimmedInbound.hasPrefix("r")
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let trimmedMemo = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMemo.isEmpty,
              memo == trimmedMemo,
              serializedMemosByteCount(memoUtf8Count: memo.utf8.count) <= maxSerializedMemosBytes
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        return (inboundAddress: trimmedInbound, memo: memo)
    }

    // Matches XrpKit's XRPL binary `Memos` framing:
    // Memos STArray header (1B) + Memo STObject header (1B)
    // + MemoType "Memo" (1B header + 1B len + 4B = 6B)
    // + MemoFormat "text/plain" (1B header + 1B len + 10B = 12B)
    // + MemoData (1B header + VL length prefix + N UTF-8 bytes)
    // + STObject end marker (1B) + STArray end marker (1B)
    static func serializedMemosByteCount(memoUtf8Count: Int) -> Int {
        let vlLength: Int
        if memoUtf8Count <= 192 {
            vlLength = 1
        } else if memoUtf8Count <= 12_480 {
            vlLength = 2
        } else {
            vlLength = 3
        }
        return 23 + vlLength + memoUtf8Count
    }
}
