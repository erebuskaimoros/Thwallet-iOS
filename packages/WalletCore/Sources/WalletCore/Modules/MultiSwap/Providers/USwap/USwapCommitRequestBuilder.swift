import EvmKit
import Foundation
import MarketKit

public final class USwapCommitRequestBuilder {
    private let providerId: String
    private let shouldIncludeSourceAddress: (Token) -> Bool
    private let temporaryDestinations = USwapTemporaryDestinationCache()

    public init(
        providerId: String,
        shouldIncludeSourceAddress: @escaping (Token) -> Bool = { token in
            token.blockchain.type.isEvm ||
                token.blockchainType == .tron ||
                token.blockchainType == .ton ||
                token.blockchainType == .solana ||
                token.blockchainType == .zcash ||
                token.blockchainType == .stellar
        }
    ) {
        self.providerId = providerId
        self.shouldIncludeSourceAddress = shouldIncludeSourceAddress
    }

    func build(
        sellAsset: String,
        buyAsset: String,
        sellAmount: Decimal,
        slippage: Decimal,
        tokenIn: Token,
        tokenOut: Token,
        recipient: String?,
        transactionSettings: TransactionSettings?,
        addressRules: USwapMultiSwapApi.AddressRules? = nil,
        destinationMemo: String? = nil,
        sessionId: String? = nil
    ) async throws -> USwapMultiSwapApi.SwapRequest {
        let destinationAddress = try await destinationAddress(
            recipient: recipient,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            addressRules: addressRules
        )
        let sourceAddress = try await sourceAddress(token: tokenIn, addressRules: addressRules)
        let refundAddress = try await refundAddress(token: tokenIn, addressRules: addressRules)

        return USwapMultiSwapApi.SwapRequest(
            sellAsset: sellAsset,
            buyAsset: buyAsset,
            sellAmount: sellAmount,
            slippage: slippage,
            chainId: chainId(token: tokenIn),
            providerId: providerId,
            destinationAddress: destinationAddress,
            sourceAddress: sourceAddress,
            refundAddress: refundAddress,
            networkFee: Self.networkFee(tokenIn: tokenIn, transactionSettings: transactionSettings),
            destinationMemo: destinationMemo,
            sessionId: sessionId
        )
    }

    // The user's fee setting as the server expects it. The `kind` must match the sell chain (a mismatch
    // is a 400), so only the settings the server names are mapped: EVM gas price and the UTXO rate on
    // bitcoin / litecoin / bitcoinCash / dash / dogecoin / zcash (TC Aggregator v3 #5 §3B).
    static func networkFee(tokenIn: Token, transactionSettings: TransactionSettings?) -> USwapMultiSwapApi.NetworkFee? {
        switch transactionSettings {
        case let .evm(gasPriceData, _):
            guard tokenIn.blockchainType.isEvm else {
                return nil
            }

            switch gasPriceData.userDefined {
            case let .legacy(gasPrice):
                return .legacy(gasPrice: String(gasPrice))
            case let .eip1559(maxFeePerGas, maxPriorityFeePerGas):
                return .eip1559(maxFeePerGas: String(maxFeePerGas), maxPriorityFeePerGas: String(maxPriorityFeePerGas))
            }
        case let .bitcoin(satoshiPerByte):
            switch tokenIn.blockchainType {
            case .bitcoin, .litecoin, .bitcoinCash, .dash, .dogecoin, .zcash:
                return .utxo(feeRate: satoshiPerByte)
            default:
                return nil
            }
        case .bitcoinResend, .monero, .aa, .zcash, .none:
            return nil
        }
    }

    static func usesUnifiedZcashDestination(
        providerId: String,
        tokenIn: Token,
        addressRules: USwapMultiSwapApi.AddressRules?
    ) -> Bool {
        MultiSwapProviderManager.deliversShieldedZcash(
            providerId: providerId,
            tokenIn: tokenIn,
            addressRules: addressRules
        )
    }

    static func usesUnifiedZcashRefund(
        providerId: String,
        addressRules: USwapMultiSwapApi.AddressRules?
    ) -> Bool {
        if let refundRule = addressRules?.refund {
            return refundRule.prefersUnified
        }
        return SwapProviderFactory.providerInfo(id: providerId)?.acceptsUnifiedZcashRefund ?? false
    }

    func destinationAddress(
        recipient: String?,
        tokenIn: Token,
        tokenOut: Token,
        addressRules: USwapMultiSwapApi.AddressRules? = nil
    ) async throws -> String {
        if let recipient {
            return recipient
        }

        // A ZEC output goes to the wallet's unified address when route `addressRules.destination`
        // (or provider fallback policy) supports a unified receiver; transparent otherwise.
        let shielded = tokenOut.blockchainType == .zcash
            && Self.usesUnifiedZcashDestination(providerId: providerId, tokenIn: tokenIn, addressRules: addressRules)

        // the cached address carries its account: `DestinationHelper` names it only while that account is active
        let temporary = temporaryDestinations.temporary(
            accountId: Core.shared.accountManager.activeAccount?.id,
            blockchainType: tokenOut.blockchainType,
            shielded: shielded
        )
        let resolved = if shielded {
            try await DestinationHelper.resolveDestinationUnified(token: tokenOut, temporary: temporary)
        } else {
            try await DestinationHelper.resolveDestination(token: tokenOut, temporary: temporary)
        }

        // stored under the account the address was derived for, which may differ from the one read above
        temporaryDestinations.store(resolved, blockchainType: tokenOut.blockchainType, shielded: shielded)

        return resolved.address
    }

    func sourceAddress(
        token: Token,
        addressRules: USwapMultiSwapApi.AddressRules? = nil
    ) async throws -> String? {
        guard shouldIncludeSourceAddress(token) else {
            return nil
        }

        if token.blockchainType == .zcash {
            if let sourceRule = addressRules?.source {
                if sourceRule.sameAsRefund == true {
                    return try await refundAddress(token: token, addressRules: addressRules)
                }
                if sourceRule.prefersUnified {
                    return try await DestinationHelper.shieldedUnifiedAddress(token: token)
                }
                if sourceRule.transparent == true {
                    return try await DestinationHelper.resolveDestination(token: token).address
                }
                return nil
            }

            guard acceptsUnifiedZcashRefund else {
                return nil
            }
            return try await refundAddress(token: token, addressRules: addressRules)
        }

        return try await DestinationHelper.resolveDestination(token: token).address
    }

    func refundAddress(
        token: Token,
        addressRules: USwapMultiSwapApi.AddressRules? = nil
    ) async throws -> String? {
        // Obey route-level `addressRules.refund` when provided; otherwise use provider policy
        // (USwapProviderInfo.acceptsUnifiedZcashRefund).
        if token.blockchainType == .zcash, Self.usesUnifiedZcashRefund(providerId: providerId, addressRules: addressRules) {
            return try await DestinationHelper.shieldedUnifiedAddress(token: token)
        }

        return try await DestinationHelper.resolveDestination(token: token).address
    }

    private var acceptsUnifiedZcashRefund: Bool {
        SwapProviderFactory.providerInfo(id: providerId)?.acceptsUnifiedZcashRefund ?? false
    }

    func chainId(token: Token) -> String? {
        USwapAssetRepository.blockchainTypeMap.first(where: { $0.value == token.blockchainType })?.key
    }
}
