import Foundation
import MarketKit
import ThorChainKit

// RUNE / CACAO / THORChain-token / secured-asset / GAIA.ATOM sells on `thorchain_deposit` and
// `transfer` routes (plus transfer previews carrying an `input.deposit` stub).
// - On a `thorchain_deposit` route: a settlement-native sell with no vault (`delivery.kind ==
//   "cosmos_memo"`) is a `MsgDeposit` carrying the memo; a route naming an inbound vault is a bank
//   send to that vault carrying the memo. Standard Cosmos Hub (`GAIA.ATOM`) has no `MsgDeposit`
//   and MUST always carry a canonical lowercase `cosmos1...` `inboundAddress` with
//   `delivery.kind == "cosmos_memo"`.
// - On a `transfer` route (or stubbed transfer preview): a plain bank send to the strictly
//   validated sell-chain `depositAddress`, carrying any validated optional text memo attachment.
final class USwapThorChainFinalQuoteBuilder: USwapFinalQuoteBuilder {
    private static let cosmosMemoDeliveryKind = "cosmos_memo"

    struct AdapterSnapshot {
        let fee: Decimal
        let isNativeCoin: Bool
        let availableBalance: Decimal
        let runeAvailableBalance: Decimal
    }

    private let resolveAdapter: (Token) async -> AdapterSnapshot?

    init(adapterManager: AdapterManager) {
        resolveAdapter = { token in
            guard let adapter = adapterManager.adapter(for: token) as? ThorChainAdapter else {
                return nil
            }
            let fee = await adapter.refreshFee()
            return AdapterSnapshot(
                fee: fee,
                isNativeCoin: adapter.isNativeCoin,
                availableBalance: adapter.availableBalance,
                runeAvailableBalance: adapter.runeAvailableBalance
            )
        }
    }

    init(resolveAdapter: @escaping (Token) async -> AdapterSnapshot?) {
        self.resolveAdapter = resolveAdapter
    }

    func supports(input: USwapFinalQuoteFactory.Input) -> Bool {
        switch input.tokenIn.blockchainType {
        case .thorChain, .mayaChain:
            return true
        case .cosmos:
            return input.tokenIn.type.isNative
        default:
            return false
        }
    }

    func build(input: USwapFinalQuoteFactory.Input) async throws -> SwapFinalQuote {
        let (kind, memo) = try Self.resolveKind(
            tokenIn: input.tokenIn,
            execution: input.response.execution,
            deposit: input.deposit
        )

        let adapterSnapshot = await resolveAdapter(input.tokenIn)
        let fee = adapterSnapshot?.fee

        // Preserve the user-confirmed Cosmos fee ceiling across transfer-swap commit rebuilds:
        // fail cleanly if the post-commit refreshed fee spiked above the preview ceiling, and
        // never raise `maxApprovedFee` above what the user confirmed on screen.
        let effectiveMaxApprovedFee: Decimal?
        if input.tokenIn.blockchainType == .cosmos {
            if let approvedCeiling = input.maxApprovedFee {
                if let fee {
                    try ThorChainSwapFinalQuote.validateCosmosFeeCeiling(fee: fee, maxApprovedFee: approvedCeiling)
                }
                effectiveMaxApprovedFee = approvedCeiling
            } else {
                effectiveMaxApprovedFee = fee
            }
        } else {
            effectiveMaxApprovedFee = nil
        }

        // The fee is always paid in the chain's native coin, on top of the amount swapped.
        var transactionError: Error?
        if let adapterSnapshot, let fee {
            let insufficient = adapterSnapshot.isNativeCoin
                ? input.amountIn + fee > adapterSnapshot.availableBalance
                : input.amountIn > adapterSnapshot.availableBalance || fee > adapterSnapshot.runeAvailableBalance
            if insufficient {
                transactionError = ThorChainKit.SendError.insufficientBalance
            }
        }

        return ThorChainSwapFinalQuote(
            amountIn: input.amountIn,
            expectedAmountOut: input.response.expectedBuyAmount,
            recipient: input.recipient,
            slippage: input.slippage,
            estimatedTime: input.response.estimatedTime,
            kind: kind,
            memo: memo,
            fee: fee,
            maxApprovedFee: effectiveMaxApprovedFee,
            transactionError: transactionError,
            toAddress: input.destinationAddress,
            depositAddress: input.response.execution?.depositAddress,
            providerSwapId: input.providerSwapId
        )
    }

    // How a Cosmos-family sell (RUNE, TCY, RUJI, secured asset, CACAO, or GAIA.ATOM) executes:
    // - `thorchain_deposit`:
    //   * `execution.chain` (when non-empty) must match `tokenIn.blockchainType`.
    //   * A route naming an inbound vault is a bank send to that strictly validated canonical
    //     lowercase Bech32 vault carrying the memo.
    //   * A route naming no vault (`""`) is a `MsgDeposit` on THOR/MAYA with `cosmos_memo`
    //     delivery (never allowed on Cosmos Hub).
    // - `transfer` (and `execution == nil` transfer previews with `input.deposit` stub):
    //   * `execution.chain` (when non-empty) must match `tokenIn.blockchainType`.
    //   * Strictly validates `depositAddress` for the sell chain (no surrounding whitespace,
    //     canonical lowercase Bech32) and optional text memo via `Attachment.memo`.
    //   * Builds `.send(recipient: depositAddress, memo: memo)`.
    static func resolveKind(
        tokenIn: Token,
        execution: USwapMultiSwapApi.Execution?,
        deposit: USwapFinalQuoteFactory.Input.Deposit? = nil
    ) throws -> (kind: ThorChainExecutable.Kind, memo: String) {
        let network: ThorChainKit.Network
        switch tokenIn.blockchainType {
        case .thorChain:
            network = .mainnet
        case .mayaChain:
            network = .mayaMainnet
        case .cosmos:
            guard tokenIn.type.isNative else {
                throw USwapMultiSwapProvider.SwapError.unsupportedTokenIn
            }
            network = .cosmosMainnet
        default:
            throw USwapMultiSwapProvider.SwapError.unsupportedTokenIn
        }

        switch execution {
        case let .thorchainDeposit(chain, inboundAddress, memo, delivery, _, _, _, _)?:
            try Self.validateExecutionChain(chain, tokenIn: tokenIn)

            guard !memo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            if tokenIn.blockchainType == .cosmos {
                guard delivery.kind == Self.cosmosMemoDeliveryKind else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            }

            if !inboundAddress.isEmpty {
                let recipient = try Self.strictCanonicalAddress(inboundAddress, network: network)
                return (.send(recipient: recipient), memo)
            }

            guard tokenIn.blockchainType != .cosmos, delivery.kind == Self.cosmosMemoDeliveryKind else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            return try (.deposit(asset: Self.asset(token: tokenIn, network: network)), memo)

        case let .transfer(chain, depositAddress, _, attachment, _)?:
            try Self.validateExecutionChain(chain, tokenIn: tokenIn)
            let recipient = try Self.strictCanonicalAddress(depositAddress, network: network)
            let memo = try Self.resolveTransferMemo(attachment: attachment, blockchainType: tokenIn.blockchainType)
            return (.send(recipient: recipient), memo)

        case nil:
            guard let deposit else {
                throw USwapMultiSwapProvider.SwapError.noTransactionData
            }
            let recipient = try Self.strictCanonicalAddress(deposit.address, network: network)
            let memo = try Self.resolveTransferMemo(attachment: deposit.attachment, blockchainType: tokenIn.blockchainType)
            return (.send(recipient: recipient), memo)

        case .signedTransaction?:
            throw USwapMultiSwapProvider.SwapError.noTransactionData
        }
    }

    private static func validateExecutionChain(_ chain: String, tokenIn: Token) throws {
        guard !chain.isEmpty else { return }
        guard chain == chain.trimmingCharacters(in: .whitespacesAndNewlines),
              USwapAssetRepository.blockchainType(forChain: chain) == tokenIn.blockchainType
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
    }

    private static func strictCanonicalAddress(
        _ raw: String,
        network: ThorChainKit.Network
    ) throws -> ThorChainKit.Address {
        guard !raw.isEmpty,
              raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              raw == raw.lowercased()
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let address = try ThorChainKit.Address(raw, network: network)
        guard address.raw == raw else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        return address
    }

    private static func resolveTransferMemo(
        attachment: USwapMultiSwapApi.Attachment?,
        blockchainType: BlockchainType
    ) throws -> String {
        guard let attachment else {
            return ""
        }
        guard let memo = try USwapMultiSwapApi.Attachment.memo(attachment, memoType: blockchainType.memoType) else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        guard !memo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        if let maxBytes = blockchainType.memoMaxBytes, memo.utf8.count > maxBytes {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        return memo
    }

    // The sold token's asset notation: the settlement coin for the native token, otherwise the
    // asset its bank denom names (the inverse of USwapAssetRepository's notation -> denom mapping).
    // The kit builds the MsgDeposit coin from the token's denom; the asset only labels it.
    private static func asset(token: Token, network: ThorChainKit.Network) throws -> ThorChainKit.Asset {
        switch token.type {
        case .native:
            return network.chain.nativeAsset
        case let .thorChainAsset(denom):
            return try network.chain.asset(for: denom)
        default:
            throw USwapMultiSwapProvider.SwapError.unsupportedTokenIn
        }
    }
}
