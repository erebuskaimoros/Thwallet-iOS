import Foundation
import MarketKit
import Testing
@testable import WalletCore

struct SwapLegsBuilderTests {
    @Test func actionRequiredCrossChainLinksDepositAndSwapWithBroadcastFallback() {
        let withHashes = Self.swap(status: .actionRequired, legs: [
            Self.depositLeg(status: .completed, txHash: "0xdeposit"),
            Self.swapLeg(status: .swapping, txHash: "0xswap"),
        ], txHash: "0xbroadcast")
        let unhashedDeposit = Self.swap(status: .actionRequired, legs: [
            Self.depositLeg(status: .completed),
            Self.swapLeg(status: .swapping),
        ], txHash: "0xbroadcast")
        let withoutLegs = Self.swap(status: .actionRequired, legs: nil, txHash: "0xbroadcast")

        #expect(Self.builder.legs(swap: withHashes).map(\.url) == ["https://monero/0xdeposit", "https://thorchain-1/0xswap"])
        #expect(Self.builder.legs(swap: unhashedDeposit).map(\.url) == ["https://chain/0xbroadcast", nil])
        #expect(Self.builder.legs(swap: withoutLegs).map(\.url) == ["https://chain/0xbroadcast", nil])
    }

    @Test func actionRequiredDepositSkipsRefund() {
        let swap = Self.swap(status: .actionRequired, legs: [
            Self.refundLeg(txHash: "0xrefund"),
            Self.depositLeg(status: .completed, txHash: "0xdeposit"),
            Self.swapLeg(status: .swapping, txHash: "0xswap"),
        ])

        #expect(Self.builder.legs(swap: swap).map(\.url) == ["https://monero/0xdeposit", "https://thorchain-1/0xswap"])
    }

    @Test func actionRequiredSingleChainPrefersSwapHashThenHashedLegThenBroadcastHash() {
        let withSwapHash = Self.swap(status: .actionRequired, legs: [
            Self.depositLeg(status: .completed, txHash: "0xdeposit"),
            Self.swapLeg(status: .swapping, txHash: "0xswap"),
        ], tokenOut: Self.sameChainTokenOut)
        let unhashedSwapFirst = Self.swap(status: .actionRequired, legs: [
            Self.swapLeg(status: .swapping),
            Self.refundLeg(txHash: "0xrefund"),
            Self.depositLeg(status: .completed, txHash: "0xdeposit"),
        ], tokenOut: Self.sameChainTokenOut)
        let noHashes = Self.swap(status: .actionRequired, legs: [
            Self.swapLeg(status: .swapping),
            Self.refundLeg(txHash: "0xrefund"),
        ], tokenOut: Self.sameChainTokenOut, txHash: "0xbroadcast")

        #expect(Self.builder.legs(swap: withSwapHash).map(\.url) == ["https://thorchain-1/0xswap"])
        #expect(Self.builder.legs(swap: unhashedSwapFirst).map(\.url) == ["https://monero/0xdeposit"])
        #expect(Self.builder.legs(swap: noHashes).map(\.url) == ["https://chain/0xbroadcast"])
    }

    @Test func splitDepositWithoutHashFallsBackToBroadcastHash() {
        let deposit = Self.depositLeg(status: .completed)
        let payout = Self.payoutLeg(status: .pending)
        var swap = Self.swap(status: .swapping, operation: .splitSwap, legs: [deposit], txHash: "0xbroadcast")
        swap.outputs = [
            Swap.Output(index: 0, status: .pending, toAddress: "0xfirst", fromAmount: nil, toAmount: nil, legs: [deposit, payout]),
        ]

        let legs = Self.builder.legs(swap: swap)
        #expect(legs.first?.url == "https://chain/0xbroadcast")
        #expect(legs.last?.url == nil)
    }

    @Test func normalLegWithEmptyHashProducesNilUrl() {
        let swap = Self.swap(status: .swapping, legs: [
            Self.depositLeg(status: .completed, txHash: "0xdeposit"),
            Self.swapLeg(status: .swapping, txHash: ""),
        ])

        #expect(Self.builder.legs(swap: swap).map(\.url) == ["https://monero/0xdeposit", nil])
    }
}

extension SwapLegsBuilderTests {
    private static let tokenIn = Token(
        coin: Coin(uid: "monero", name: "Monero", code: "XMR"),
        blockchain: Blockchain(type: .monero, name: "Monero", explorerUrl: nil),
        type: .native,
        decimals: 12
    )
    private static let tokenOut = Token(
        coin: Coin(uid: "tether", name: "Tether", code: "USDT"),
        blockchain: Blockchain(type: .ethereum, name: "Ethereum", explorerUrl: nil),
        type: .eip20(address: "0xdac17f958d2ee523a2206206994597c13d831ec7"),
        decimals: 6
    )
    private static let sameChainTokenOut = Token(
        coin: Coin(uid: "monero-out", name: "Monero", code: "XMR"),
        blockchain: Blockchain(type: .monero, name: "Monero", explorerUrl: nil),
        type: .native,
        decimals: 12
    )

    private static let builder = SwapLegsBuilder(
        chainExplorerUrl: { chainId, hash in "https://\(chainId)/\(hash)" },
        blockchainExplorerUrl: { _, hash in "https://chain/\(hash)" }
    )

    private static let fromAsset = "XMR.XMR"
    private static let toAsset = "ETH.USDT"

    private static func swap(
        status: Swap.Status,
        operation: Swap.Operation = .swap,
        legs: [Swap.Leg]? = [],
        tokenOut: Token = tokenOut,
        txHash: String? = nil
    ) -> Swap {
        Swap(
            uid: "swap",
            txHash: txHash,
            trackingHandle: nil,
            accountId: "account",
            providerId: "NEAR",
            status: status,
            operation: operation,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amountIn: 1,
            amountOut: 100,
            recipient: nil,
            toAddress: "0xrecipient",
            depositAddress: "deposit-address",
            providerSwapId: "swap-id",
            sourceAddress: nil,
            refundAddress: nil,
            date: Date(),
            fromAsset: fromAsset,
            toAsset: toAsset,
            legs: legs
        )
    }

    private static func depositLeg(status: Swap.Status, txHash: String = "") -> Swap.Leg {
        Swap.Leg(status: status, type: USwapMultiSwapProvider.legTypeNativeSend, chainId: "monero", txHash: txHash, fromAsset: fromAsset, toAsset: fromAsset)
    }

    private static func swapLeg(status: Swap.Status, txHash: String = "") -> Swap.Leg {
        Swap.Leg(status: status, type: USwapMultiSwapProvider.legTypeSwap, chainId: "thorchain-1", txHash: txHash, fromAsset: fromAsset, toAsset: toAsset)
    }

    private static func refundLeg(txHash: String) -> Swap.Leg {
        Swap.Leg(status: .completed, type: USwapMultiSwapProvider.legTypeNativeSend, chainId: "monero", txHash: txHash, fromAsset: fromAsset, toAsset: fromAsset, isRefund: true)
    }

    private static func payoutLeg(status: Swap.Status, txHash: String = "") -> Swap.Leg {
        Swap.Leg(status: status, type: USwapMultiSwapProvider.legTypeNativeSend, chainId: "1", txHash: txHash, fromAsset: "THOR.RUNE", toAsset: toAsset)
    }
}
