import Foundation
import HsToolKit
import MarketKit
import ObjectMapper
import Testing
@testable import WalletCore

// Direct THORNode `GET /thorchain/tx/status/{hash}` tracking tests matching the cross-platform
// tracking state machine (#15): hash normalization, stage evaluation, 1e8 divisor ignoring
// coin.decimals, BLANK_TX_ID suppression, multi-vault split summing, streaming partial refund
// vs full refund, BCH CashAddr normalization, and synthesized swap legs.
struct ThorNodeSwapTrackerTests {
    @Test func normalizeTxHashTrimsStrips0xUppercasesHexAndPreservesSolanaBase58() {
        let hex64 = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        #expect(ThorNodeSwapTracker.normalizeTxHash("  0x\(hex64)\n") == hex64.uppercased())
        #expect(ThorNodeSwapTracker.normalizeTxHash("0X\(hex64)") == hex64.uppercased())
        #expect(ThorNodeSwapTracker.normalizeTxHash(hex64) == hex64.uppercased())
        // Cosmos indexed hash `<64hex>-<idx>`
        #expect(ThorNodeSwapTracker.normalizeTxHash("\(hex64)-1") == "\(hex64.uppercased())-1")

        // Base58 Solana signature MUST preserve case verbatim (never uppercased)
        let solanaSig = "5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW"
        #expect(ThorNodeSwapTracker.normalizeTxHash(" \(solanaSig) ") == solanaSig)
    }

    @Test func unobserved200MapsToSignedWhenTxHashPresentAndNotStartedOtherwise() throws {
        let json = """
        {
          "stages": {
            "inbound_observed": { "started": false, "completed": false }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)

        let withHash = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(txHash: "0x\(Self.sampleHex)"),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "ETH.ETH",
            expectedToAsset: "BTC.BTC"
        )
        #expect(withHash.status == .signed)
        #expect(withHash.legs?.count == 2)
        #expect(withHash.legs?[0].status == .pending)
        #expect(withHash.legs?[1].status == .pending)

        let withoutHash = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(txHash: nil),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "ETH.ETH",
            expectedToAsset: "BTC.BTC"
        )
        #expect(withoutHash.status == .notStarted)
    }

    @Test func observedButUnfinalisedInboundMapsToNotStarted() throws {
        let json = """
        {
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_confirmation_counted": { "completed": false },
            "inbound_finalised": { "completed": false }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "ETH.ETH"
        )

        #expect(updated.status == .notStarted)
    }

    @Test func streamingPendingOrUnfinalisedSwapMapsToSwapping() throws {
        let streamingJson = """
        {
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_status": { "pending": true },
            "swap_finalised": { "completed": false }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: streamingJson)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "ETH.ETH"
        )

        #expect(updated.status == .swapping)
        #expect(updated.legs?[0].status == .completed)
        #expect(updated.legs?[1].status == .swapping)
    }

    @Test func externalOutboundInFlightMapsToSwappingWithPendingOutboundLeg() throws {
        let json = """
        {
          "planned_out_txs": [
            {
              "chain": "ETH",
              "to_address": "0x1111111111111111111111111111111111111111",
              "coin": { "asset": "ETH.ETH", "amount": "150000000" },
              "refund": false
            }
          ],
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_status": { "pending": false },
            "swap_finalised": { "completed": true },
            "outbound_signed": { "scheduled_outbound_height": 12345, "completed": false }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(toAddress: "0x1111111111111111111111111111111111111111"),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "ETH.ETH"
        )

        #expect(updated.status == .swapping)
        #expect(updated.legs?.count == 3)
        #expect(updated.legs?[2].status == .pending)
        #expect(updated.legs?[2].txHash == "")
        #expect(updated.legs?[2].chainId == "1")
    }

    @Test func completedEvmSwapUses1e8DivisorIgnoringCoinDecimalsAndPrefixes0x() throws {
        let outHashNoPrefix = "FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210"
        let json = """
        {
          "tx": {
            "id": "\(Self.sampleHex)",
            "chain": "BTC",
            "coins": [{ "asset": "BTC.BTC", "amount": "10000000", "decimals": 8 }]
          },
          "out_txs": [
            {
              "id": "\(outHashNoPrefix)",
              "chain": "ETH",
              "to_address": "0x1111111111111111111111111111111111111111",
              "coins": [{ "asset": "ETH.USDC-0XA0B86991C6218B36C1D19D4A2E9EB0CE3606EB48", "amount": "25000000000", "decimals": 6 }],
              "memo": "OUT:\(Self.sampleHex)"
            }
          ],
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_status": { "pending": false },
            "swap_finalised": { "completed": true },
            "outbound_signed": { "completed": true }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(toAddress: "0x1111111111111111111111111111111111111111"),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "ETH.USDC-0XA0B86991C6218B36C1D19D4A2E9EB0CE3606EB48"
        )

        #expect(updated.status == .completed)
        // 25_000_000_000 / 1e8 = 250 (NOT / 1e6 = 25000!)
        #expect(updated.amountOut == 250)
        #expect(updated.legs?.count == 3)
        #expect(updated.legs?[2].status == .completed)
        #expect(updated.legs?[2].txHash == "0x" + outHashNoPrefix.lowercased())
        #expect(updated.legs?[2].isRefund == false)
    }

    @Test func nativeRuneCompletionWithBlankTxIdCompletesWithoutPersistingBlankHash() throws {
        let json = """
        {
          "out_txs": [
            {
              "id": "\(ThorNodeSwapTracker.blankTxId)",
              "chain": "THOR",
              "to_address": "thor1recipient",
              "coins": [{ "asset": "THOR.RUNE", "amount": "123456789" }],
              "memo": "OUT:\(Self.sampleHex)"
            }
          ],
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_finalised": { "completed": true }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(toAddress: "thor1recipient"),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "THOR.RUNE"
        )

        #expect(updated.status == .completed)
        #expect(updated.amountOut == Decimal(string: "1.23456789"))
        #expect(updated.legs?.count == 3)
        // BLANK_TX_ID must NEVER be persisted as a real explorer link hash
        #expect(updated.legs?[2].txHash == "")
        #expect(updated.legs?[2].chainId == "thorchain-1")
    }

    @Test func multiVaultSplitPayoutSumsAllUserOutTxs() throws {
        let json = """
        {
          "out_txs": [
            {
              "id": "1111111111111111111111111111111111111111111111111111111111111111",
              "chain": "BTC",
              "to_address": "bc1quser",
              "coins": [{ "asset": "BTC.BTC", "amount": "60000000" }],
              "memo": "OUT:\(Self.sampleHex)"
            },
            {
              "id": "2222222222222222222222222222222222222222222222222222222222222222",
              "chain": "BTC",
              "to_address": "bc1quser",
              "coins": [{ "asset": "BTC.BTC", "amount": "40000000" }],
              "memo": "OUT:\(Self.sampleHex)"
            }
          ],
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_finalised": { "completed": true },
            "outbound_signed": { "completed": true }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(toAddress: "bc1quser"),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "ETH.ETH",
            expectedToAsset: "BTC.BTC"
        )

        #expect(updated.status == .completed)
        #expect(updated.amountOut == 1)
        #expect(updated.legs?.count == 4)
    }

    @Test func streamingPartialRefundMarksCompletedAndExcludesRefundFromAmountOut() throws {
        let json = """
        {
          "out_txs": [
            {
              "id": "1111111111111111111111111111111111111111111111111111111111111111",
              "chain": "ETH",
              "to_address": "0x1111111111111111111111111111111111111111",
              "coins": [{ "asset": "ETH.ETH", "amount": "75000000" }],
              "memo": "OUT:\(Self.sampleHex)"
            },
            {
              "id": "2222222222222222222222222222222222222222222222222222222222222222",
              "chain": "BTC",
              "to_address": "bc1qrefund",
              "coins": [{ "asset": "BTC.BTC", "amount": "25000000" }],
              "memo": "REFUND:\(Self.sampleHex)"
            }
          ],
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_finalised": { "completed": true },
            "outbound_signed": { "completed": true }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(toAddress: "0x1111111111111111111111111111111111111111"),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "ETH.ETH"
        )

        #expect(updated.status == .completed)
        // Must count ONLY user payout (0.75 ETH), NEVER the 0.25 BTC refund
        #expect(updated.amountOut == Decimal(string: "0.75"))
        #expect(updated.legs?.count == 4)
        #expect(updated.legs?[2].isRefund == false)
        #expect(updated.legs?[3].status == .refunded)
        #expect(updated.legs?[3].isRefund == true)
    }

    @Test func fullRefundMarksRefundedAndPreservesQuotedAmountOut() throws {
        let json = """
        {
          "out_txs": [
            {
              "id": "3333333333333333333333333333333333333333333333333333333333333333",
              "chain": "BTC",
              "to_address": "bc1qrefund",
              "coins": [{ "asset": "BTC.BTC", "amount": "99000000" }],
              "memo": "REFUND:\(Self.sampleHex)"
            }
          ],
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_finalised": { "completed": true },
            "outbound_signed": { "completed": true }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(amountOut: Decimal(string: "2.5")!, toAddress: "0x1111111111111111111111111111111111111111"),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "ETH.ETH"
        )

        #expect(updated.status == .refunded)
        // Must NOT overwrite amountOut with the refunded input amount
        #expect(updated.amountOut == Decimal(string: "2.5"))
        #expect(updated.legs?[1].status == .refunded)
        #expect(updated.legs?[2].status == .refunded)
        #expect(updated.legs?[2].isRefund == true)
    }

    @Test func bchCashAddrPrefixNormalizationMatchesToAddress() throws {
        let json = """
        {
          "out_txs": [
            {
              "id": "4444444444444444444444444444444444444444444444444444444444444444",
              "chain": "BCH",
              "to_address": "qpm2qsznhks23z7629mms6s4cwef74vcwvy22gdx6a",
              "coins": [{ "asset": "BCH.BCH", "amount": "50000000" }],
              "memo": "OUT:\(Self.sampleHex)"
            }
          ],
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_finalised": { "completed": true },
            "outbound_signed": { "completed": true }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(toAddress: "bitcoincash:qpm2qsznhks23z7629mms6s4cwef74vcwvy22gdx6a"),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "BCH.BCH"
        )

        #expect(updated.status == .completed)
        #expect(updated.amountOut == Decimal(string: "0.5"))
    }

    @Test func finalisedZeroOutputMapsToFailed() throws {
        let json = """
        {
          "planned_out_txs": [],
          "out_txs": [],
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_finalised": { "completed": true }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "ETH.ETH"
        )

        #expect(updated.status == .failed)
        #expect(updated.legs?[1].status == .failed)
    }

    @Test func plannedOutTxPresentWithoutOutTxsOrOutboundSignedRemainsSwapping() throws {
        let json = """
        {
          "planned_out_txs": [
            {
              "chain": "ETH",
              "to_address": "0x1111111111111111111111111111111111111111",
              "coin": { "asset": "ETH.ETH", "amount": "100000000" },
              "refund": false
            }
          ],
          "out_txs": [],
          "stages": {
            "inbound_observed": { "completed": true },
            "inbound_finalised": { "completed": true },
            "swap_finalised": { "completed": true }
          }
        }
        """
        let response = try ThorNodeSwapTracker.TxStatusResponse(JSONString: json)
        let updated = ThorNodeSwapTracker.apply(
            response: response,
            to: Self.swap(toAddress: "0x1111111111111111111111111111111111111111"),
            normalizedInboundHash: Self.sampleHex,
            expectedFromAsset: "BTC.BTC",
            expectedToAsset: "ETH.ETH"
        )

        #expect(updated.status == .swapping)
    }

    @Test func uSwapProviderTracksLegacyThorChainWithoutUuidViaThorNodeAndAggregatorViaV3Track() async throws {
        let api = USwapMultiSwapApi(
            baseURL: URL(string: "https://api.thorchain.org/v3")!,
            apiKey: nil,
            networkManager: NetworkManager()
        )
        let capture = TrackerCallCapture()
        let tracker = USwapTracker(
            api: api,
            shouldSimulateFailure: { false },
            trackApiRequest: { request in
                capture.v3Requests.append(request)
                return USwapMultiSwapApi.TrackResponse(
                    status: "completed",
                    fromAsset: "BTC.BTC",
                    toAsset: "ETH.ETH",
                    toAmount: Decimal(string: "2.5"),
                    legs: [],
                    provider: "THORCHAIN",
                    pauseReason: nil
                )
            },
            legacyThorNodeTrack: { swap, expectedFromAsset, expectedToAsset in
                capture.legacyCalls.append((swap, expectedFromAsset, expectedToAsset))
                var updated = swap
                updated.status = .swapping
                return updated
            }
        )
        let subProvider = DefaultUSwapSubProvider(
            info: .thorChain,
            api: api,
            assetRepository: nil,
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: USwapProviderInfo.thorChain.id),
            tracker: tracker
        )
        let provider = USwapMultiSwapProvider(
            subProvider: subProvider,
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )

        // Legacy direct THORChain record (`providerSwapId == nil`) -> falls back to ThorNodeSwapTracker
        let legacySwap = Self.swap(
            txHash: "0x\(Self.sampleHex)",
            providerId: USwapProviderInfo.thorChain.id,
            providerSwapId: nil,
            fromAsset: "BTC.BTC",
            toAsset: "ETH.ETH"
        )
        #expect(USwapTracker.usesLegacyThorNodeTracker(swap: legacySwap))
        let legacyUpdated = try await provider.track(swap: legacySwap)
        #expect(legacyUpdated.status == .swapping)
        #expect(capture.legacyCalls.count == 1)
        #expect(capture.legacyCalls[0].1 == "BTC.BTC")
        #expect(capture.legacyCalls[0].2 == "ETH.ETH")
        #expect(capture.v3Requests.isEmpty)

        // Whitespace-only providerSwapId also treated as legacy
        let blankIdLegacy = Self.swap(
            txHash: Self.sampleHex,
            providerId: USwapProviderInfo.thorChain.id,
            providerSwapId: "   "
        )
        #expect(USwapTracker.usesLegacyThorNodeTracker(swap: blankIdLegacy))

        // New aggregator THORChain record (`providerSwapId != nil`) -> POST /v3/track { uuid, inboundTxHash? }
        let aggregatorSwap = Self.swap(
            txHash: "0x\(Self.sampleHex)",
            providerId: USwapProviderInfo.thorChain.id,
            providerSwapId: "agg-order-uuid-42"
        )
        #expect(!USwapTracker.usesLegacyThorNodeTracker(swap: aggregatorSwap))
        let aggregatorUpdated = try await provider.track(swap: aggregatorSwap)
        #expect(aggregatorUpdated.status == .completed)
        #expect(aggregatorUpdated.amountOut == Decimal(string: "2.5"))
        #expect(capture.legacyCalls.count == 1)
        #expect(capture.v3Requests.count == 1)
        #expect(capture.v3Requests[0].path == "track")
        #expect(Set(capture.v3Requests[0].parameters.keys) == ["uuid", "inboundTxHash"])
        #expect(capture.v3Requests[0].parameters["uuid"] as? String == "agg-order-uuid-42")
        #expect(capture.v3Requests[0].parameters["inboundTxHash"] as? String == "0x\(Self.sampleHex)")

        // Non-THORCHAIN provider without uuid must never route to ThorNodeSwapTracker
        let mayaWithoutUuid = Self.swap(
            txHash: Self.sampleHex,
            providerId: USwapProviderInfo.maya.id,
            providerSwapId: nil
        )
        #expect(!USwapTracker.usesLegacyThorNodeTracker(swap: mayaWithoutUuid))
    }
}

private final class TrackerCallCapture {
    var v3Requests: [USwapMultiSwapApi.TrackRequest] = []
    var legacyCalls: [(Swap, String?, String?)] = []
}

extension ThorNodeSwapTrackerTests {
    private static let sampleHex = "ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789"

    private static func token(_ blockchainType: BlockchainType, code: String) -> Token {
        Token(
            coin: Coin(uid: blockchainType.uid, name: code, code: code),
            blockchain: Blockchain(type: blockchainType, name: code, explorerUrl: nil),
            type: .native,
            decimals: 8
        )
    }

    private static func swap(
        txHash: String? = sampleHex,
        amountOut: Decimal = 1,
        toAddress: String = "0x1111111111111111111111111111111111111111",
        providerId: String = ThorChainMultiSwapProvider.id,
        providerSwapId: String? = nil,
        fromAsset: String? = nil,
        toAsset: String? = nil
    ) -> Swap {
        Swap(
            uid: "swap-uid",
            txHash: txHash,
            trackingHandle: nil,
            accountId: "account-id",
            providerId: providerId,
            status: .pending,
            tokenIn: token(.bitcoin, code: "BTC"),
            tokenOut: token(.ethereum, code: "ETH"),
            amountIn: 1,
            amountOut: amountOut,
            recipient: nil,
            toAddress: toAddress,
            depositAddress: "bc1qvault",
            providerSwapId: providerSwapId,
            sourceAddress: nil,
            refundAddress: nil,
            date: Date(),
            fromAsset: fromAsset,
            toAsset: toAsset
        )
    }
}
