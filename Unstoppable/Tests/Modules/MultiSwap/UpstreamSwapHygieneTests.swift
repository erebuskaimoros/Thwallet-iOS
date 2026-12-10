import Foundation
import GRDB
import MarketKit
import ObjectMapper
import Testing
@testable import WalletCore

/// Coverage for mined upstream swap, pricing, contract validation, and header hygiene fixes.
struct UpstreamSwapHygieneTests {
    // MARK: Strict preview execution parsing

    @Test func previewMappingThrowsOnMalformedExecutionAndAllowsAbsentOrNullExecution() throws {
        let absent = try Mapper<USwapMultiSwapApi.SwapResponseMapping>().map(JSON: [
            "expectedBuyAmount": "1.5",
            "previewToken": "tok-1",
        ])
        #expect(absent.execution == nil)

        let explicitNull = try Mapper<USwapMultiSwapApi.SwapResponseMapping>().map(JSON: [
            "expectedBuyAmount": "1.5",
            "execution": NSNull(),
        ])
        #expect(explicitNull.execution == nil)

        let validTransfer = try Mapper<USwapMultiSwapApi.SwapResponseMapping>().map(JSON: [
            "expectedBuyAmount": "1.5",
            "execution": [
                "method": "transfer",
                "chain": "BTC",
                "depositAddress": "bc1qdeposit",
            ],
        ])
        #expect(validTransfer.response.execution?.depositAddress == "bc1qdeposit")

        #expect(throws: (any Error).self) {
            try Mapper<USwapMultiSwapApi.SwapResponseMapping>().map(JSON: [
                "expectedBuyAmount": "1.5",
                "execution": [
                    "method": "transfer",
                    "chain": "BTC",
                    // missing required depositAddress must fail strict parsing rather than silently becoming nil
                ],
            ])
        }
    }

    // MARK: Exact-output route ranking & positive-amount guards

    @Test func exactOutputCostPrefersPositiveExpectedSellAmountOverSellAmountCeiling() {
        let withExpected = Self.quote(providerId: "NEAR", sellAmount: 1.15, expectedSellAmount: 1.02)
        let zeroExpected = Self.quote(providerId: "NEAR", sellAmount: 1.15, expectedSellAmount: 0)
        let negativeExpected = Self.quote(providerId: "NEAR", sellAmount: 1.15, expectedSellAmount: -0.5)
        let ceilingOnly = Self.quote(providerId: "NEAR", sellAmount: 1.10, expectedSellAmount: nil)

        #expect(withExpected.exactOutputCost == Decimal(string: "1.02"))
        #expect(zeroExpected.exactOutputCost == Decimal(string: "1.15"))
        #expect(negativeExpected.exactOutputCost == Decimal(string: "1.15"))
        #expect(ceilingOnly.exactOutputCost == Decimal(string: "1.10"))
    }

    @Test func crossPayBestRouteRanksByExactOutputCostAndDropsNonPositiveDeposits() {
        let zeroDeposit = Self.quote(providerId: "NEAR", sellAmount: 0, expectedSellAmount: 0.5)
        let negativeDeposit = Self.quote(providerId: "NEAR", sellAmount: -1, expectedSellAmount: 0.5)
        let bufferedCheaper = Self.quote(providerId: "NEAR", sellAmount: 1.20, expectedSellAmount: 1.01)
        let fixedDearer = Self.quote(providerId: "NEAR", sellAmount: 1.08, expectedSellAmount: 1.08)

        let best = CrossPayService.bestRoute(quotes: [zeroDeposit, negativeDeposit, fixedDearer, bufferedCheaper])
        #expect(best?.expectedSellAmount == Decimal(string: "1.01"))
        #expect(CrossPayService.bestRoute(quotes: [zeroDeposit, negativeDeposit]) == nil)
    }

    @Test func privateSendCheapestRouteFiltersEligibleProvidersAndUsesExactOutputCost() {
        let ineligibleCheapest = Self.quote(providerId: "UNLISTED", sellAmount: 0.9, expectedSellAmount: 0.9)
        let zeroDeposit = Self.quote(providerId: "NEAR", sellAmount: 0, expectedSellAmount: 0.1)
        let nearBuffered = Self.quote(providerId: "near", sellAmount: 1.20, expectedSellAmount: 1.02)
        let houdiniFixed = Self.quote(providerId: "HOUDINI_PRIVATE", sellAmount: 1.05, expectedSellAmount: 1.05)

        let best = PrivateSendService.cheapestRoute(
            quotes: [ineligibleCheapest, zeroDeposit, houdiniFixed, nearBuffered],
            providerIds: ["NEAR", "HOUDINI_PRIVATE"]
        )
        #expect(best?.providerId == "near")
    }

    // MARK: Quotation generation fence

    @Test func isCurrentGenerationRejectsSupersededRounds() {
        #expect(MultiSwapViewModel.isCurrentGeneration(3, activeGeneration: 3))
        #expect(!MultiSwapViewModel.isCurrentGeneration(2, activeGeneration: 3))
        #expect(!MultiSwapViewModel.isCurrentGeneration(4, activeGeneration: 3))
    }

    // MARK: Expired & non-positive fiat rate rejection

    @Test func freshCoinPriceAcceptsOnlyUnexpiredPositivePrices() throws {
        let now = Date().timeIntervalSince1970
        let fresh = try Self.coinPrice(value: 100, timestamp: now)
        let expired = try Self.coinPrice(value: 100, timestamp: now - 600)
        let zero = try Self.coinPrice(value: 0, timestamp: now)
        let negative = try Self.coinPrice(value: -5, timestamp: now)

        #expect(MarketKit.Kit.isAccepted(fresh))
        #expect(!MarketKit.Kit.isAccepted(expired))
        #expect(!MarketKit.Kit.isAccepted(zero))
        #expect(!MarketKit.Kit.isAccepted(negative))
    }

    // MARK: EIP-20 contract validator ABI response check

    @Test func eip20ValidatorRejectsNon32ByteAbiResponses() throws {
        #expect(try Eip20AddressValidator.parseClearResponse(Data(repeating: 0x00, count: 32)))
        var blacklisted = Data(repeating: 0x00, count: 32)
        blacklisted[31] = 0x01
        #expect(try !Eip20AddressValidator.parseClearResponse(blacklisted))

        for badLength in [0, 1, 31, 33, 64] {
            #expect(throws: ContractAddressValidatorChain.CheckError.invalidResponse) {
                try Eip20AddressValidator.parseClearResponse(Data(repeating: 0x00, count: badLength))
            }
        }
    }

    // MARK: HS X-API-Key header

    @Test func hsApiKeyHeaderNameMatchesProviderSpec() {
        #expect(HsApiKey.headerName == "X-API-Key")
    }
}

extension UpstreamSwapHygieneTests {
    private static func quote(providerId: String, sellAmount: Decimal?, expectedSellAmount: Decimal?) -> USwapMultiSwapApi.RateQuote {
        USwapMultiSwapApi.RateQuote(
            expectedBuyAmount: Decimal(10),
            minBuyAmount: Decimal(10),
            buyAsset: "BTC.BTC",
            estimatedTime: 60,
            approvalSpender: nil,
            providerId: providerId,
            sellAmount: sellAmount,
            expectedSellAmount: expectedSellAmount
        )
    }

    private static func decodeRecord<T: FetchableRecord>(_ type: T.Type, row: Row) throws -> T {
        try type.init(row: row)
    }

    private static func coinPrice(value: Decimal, timestamp: TimeInterval) throws -> CoinPrice {
        let row = Row([
            "coinUid": "bitcoin",
            "currencyCode": "USD",
            "value": value,
            "diff24h": nil as Decimal?,
            "diff1d": nil as Decimal?,
            "timestamp": timestamp,
        ])
        return try decodeRecord(CoinPrice.self, row: row)
    }
}
