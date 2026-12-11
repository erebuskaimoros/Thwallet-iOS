import Foundation
import MarketKit
import Testing
@testable import WalletCore

// Which providers take a unified ZEC refund (USwapProviderInfo.acceptsUnifiedZcashRefund), and that a ZEC sell names
// no source address to any other provider or when the host app turns the source hook off (spec 2026-10-19). The
// negative branches of USwapCommitRequestBuilder return before touching Core.shared, so no fixtures beyond the token.
struct USwapZcashRefundPolicyTests {
    @Test(arguments: ["MAYACHAIN", "NEAR"])
    func unifiedRefundProviders(id: String) throws {
        let info = try #require(SwapProviderResolver.providerInfo(id: id))
        #expect(info.acceptsUnifiedZcashRefund)
    }

    @Test(arguments: [
        "BARTER", "STELLAR_DEX", "CIRCLE", "JUPITER", "LIFI", "ONEINCH", "UNISWAP", "PANCAKESWAP_API",
        "THORCHAIN", "THORCHAIN_MEMOLESS", "AXELAR_ITS", "HOUDINI_PRIVATE",
    ])
    func transparentRefundProviders(id: String) throws {
        let info = try #require(SwapProviderResolver.providerInfo(id: id))
        #expect(!info.acceptsUnifiedZcashRefund)
    }

    @Test(arguments: ["THORCHAIN", "THORCHAIN_MEMOLESS", "HOUDINI_PRIVATE", "CIRCLE", "BARTER", "PANCAKESWAP_API"])
    func zcashSellNamesNoSourceWithoutUnifiedRefund(id: String) async throws {
        let source = try await USwapCommitRequestBuilder(providerId: id).sourceAddress(token: Self.zec)
        #expect(source == nil)
    }

    @Test func thorChainMemolessOmitsSourceAddressEvenWithTransparentSourceRule() async throws {
        let memolessRules = USwapMultiSwapApi.AddressRules(
            destination: nil,
            refund: .init(unified: nil, transparent: true, tex: true),
            source: .init(unified: nil, transparent: true)
        )
        let builder = USwapCommitRequestBuilder(
            providerId: USwapProviderInfo.thorChainMemoless.id,
            shouldIncludeSourceAddress: { _ in false }
        )

        let source = try await builder.sourceAddress(token: Self.zec, addressRules: memolessRules)
        #expect(source == nil)
        #expect(!USwapCommitRequestBuilder.usesUnifiedZcashRefund(providerId: USwapProviderInfo.thorChainMemoless.id, addressRules: nil))
        #expect(!USwapCommitRequestBuilder.usesUnifiedZcashRefund(providerId: USwapProviderInfo.thorChainMemoless.id, addressRules: memolessRules))

        let destRule = try #require(
            DefaultUSwapSubProvider.effectiveZcashDestinationRule(
                providerId: USwapProviderInfo.thorChainMemoless.id,
                tokenIn: Self.eth,
                addressRules: nil
            )
        )
        #expect(!destRule.prefersUnified)
        #expect(destRule.transparent == true)
        #expect(destRule.tex == true)
    }

    @Test(arguments: ["MAYACHAIN", "NEAR"])
    func sourceHookOffNamesNoSource(id: String) async throws {
        let builder = USwapCommitRequestBuilder(providerId: id, shouldIncludeSourceAddress: { _ in false })
        let source = try await builder.sourceAddress(token: Self.zec)
        #expect(source == nil)
    }

    @Test func routeAddressRulesOverrideProviderFallbackPolicy() {
        let transparentOnly = USwapMultiSwapApi.AddressRules(
            destination: .init(unified: nil, transparent: true),
            refund: .init(unified: nil, transparent: true)
        )
        let unifiedAllowed = USwapMultiSwapApi.AddressRules(
            destination: .init(unified: .init(receivers: ["orchard", "transparent"], requiresOneOf: ["orchard"]), transparent: true),
            refund: .init(unified: .init(receivers: ["orchard"], requiresOneOf: ["orchard"]), transparent: true)
        )

        #expect(!USwapCommitRequestBuilder.usesUnifiedZcashDestination(providerId: "NEAR", tokenIn: Self.eth, addressRules: transparentOnly))
        #expect(!USwapCommitRequestBuilder.usesUnifiedZcashRefund(providerId: "NEAR", addressRules: transparentOnly))
        #expect(USwapCommitRequestBuilder.usesUnifiedZcashDestination(providerId: "THORCHAIN", tokenIn: Self.eth, addressRules: unifiedAllowed))
        #expect(USwapCommitRequestBuilder.usesUnifiedZcashRefund(providerId: "THORCHAIN", addressRules: unifiedAllowed))
    }

    @Test func thorChainEnforcesTransparentOrTexZcashDestinationWithoutAddressRules() throws {
        let rule = try #require(
            DefaultUSwapSubProvider.effectiveZcashDestinationRule(
                providerId: "THORCHAIN",
                tokenIn: Self.eth,
                addressRules: nil
            )
        )
        #expect(!rule.prefersUnified)
        #expect(rule.transparent == true)
        #expect(rule.tex == true)

        try DefaultUSwapSubProvider.validateZcashDestination(
            "t1Rv4exT7bqhZqi2j7xz8bUHDMxwosrjADU",
            providerId: "THORCHAIN",
            tokenIn: Self.eth,
            tokenOut: Self.zec,
            addressRules: nil
        )
        try DefaultUSwapSubProvider.validateZcashDestination(
            "tex1s2rt77ggv6q989lr49rkgzmh5snkleiku3ygux",
            providerId: "THORCHAIN",
            tokenIn: Self.eth,
            tokenOut: Self.zec,
            addressRules: nil
        )

        for disallowed in ["u1unifiedexample", "zs1saplingexample", ""] {
            do {
                try DefaultUSwapSubProvider.validateZcashDestination(
                    disallowed,
                    providerId: "THORCHAIN",
                    tokenIn: Self.eth,
                    tokenOut: Self.zec,
                    addressRules: nil
                )
                Issue.record("THORCHAIN must reject non-transparent ZEC destination \(disallowed)")
            } catch BaseThorChainMultiSwapProvider.SwapError.transparentZcashRequired {
                // expected
            }
        }
    }

    private static let zec = Token(
        coin: Coin(uid: "zcash", name: "Zcash", code: "ZEC"),
        blockchain: Blockchain(type: .zcash, name: "Zcash", explorerUrl: nil),
        type: .native,
        decimals: 8
    )

    private static let eth = Token(
        coin: Coin(uid: "ethereum", name: "Ethereum", code: "ETH"),
        blockchain: Blockchain(type: .ethereum, name: "Ethereum", explorerUrl: nil),
        type: .native,
        decimals: 18
    )
}
