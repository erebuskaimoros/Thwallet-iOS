import BigInt
import BitcoinCore
import Combine
import EvmKit
import Foundation
import HsToolKit
import MarketKit
import ObjectMapper
import SwiftUI
import Testing
import ThorChainKit
import ZODLSwiftWalletSDK
@testable import WalletCore

// Comprehensive coverage for the THORChain Aggregator v3 (`https://api.thorchain.org/v3`) migration:
// base URLs, `privacy: string[]`, strict `/v3/track` keys, `committing` & `actionRequired` polling,
// all 6 `PauseReason`s, v3 DTO decoding, retry/backoff/403/409/400 helpers, native THORChain gate,
// ZEC `addressRules` & shielded delivery policy, transfer `execution.amount`, UTXO DOGE filter,
// EIP-1559 zero tip, rate batching, PancakeSwap chain support, and provider catalog parity.
struct ThorChainAggregatorV3Tests {
    @Test func environmentDefaultsTargetThorChainAggregator() {
        #expect(AppEnvironment.Config.dev.swapApiUrl == "https://api.thorchain.org")
        #expect(AppEnvironment.Config.prod.swapApiUrl == "https://api.thorchain.org")
    }

    @Test func rateRequestSerializesPrivacyArrayAndOptionalV3Fields() {
        let privacyOnly = USwapMultiSwapApi.RateRequest(
            sellAsset: "BTC.BTC",
            buyAsset: "ETH.ETH",
            sellAmount: 1,
            slippage: 1,
            chainId: "bitcoin",
            providerIds: [],
            privacy: [.none, .basic],
            guaranteedOnly: true,
            streamingInterval: 3,
            streamingQuantity: 10
        )

        #expect((privacyOnly.parameters["privacy"] as? [String]) == ["none", "basic"])
        #expect(privacyOnly.parameters["providers"] == nil)
        #expect((privacyOnly.parameters["guaranteedOnly"] as? Bool) == true)
        #expect((privacyOnly.parameters["streamingInterval"] as? Int) == 3)
        #expect((privacyOnly.parameters["streamingQuantity"] as? Int) == 10)

        // Empty privacy array MUST be omitted (server returns 400 for `privacy: []`)
        let emptyPrivacy = USwapMultiSwapApi.RateRequest(
            sellAsset: "BTC.BTC",
            buyAsset: "ETH.ETH",
            sellAmount: 1,
            slippage: 1,
            chainId: nil,
            providerIds: [],
            privacy: []
        )
        #expect(emptyPrivacy.parameters["privacy"] == nil)

        // Explicit `providers` overrides `privacy`
        let withProviders = USwapMultiSwapApi.RateRequest(
            sellAsset: "BTC.BTC",
            buyAsset: "ETH.ETH",
            sellAmount: 1,
            slippage: 1,
            chainId: "bitcoin",
            providerIds: ["NEAR", "MAYACHAIN"],
            privacy: [.basic]
        )
        #expect((withProviders.parameters["providers"] as? [String]) == ["NEAR", "MAYACHAIN"])
        #expect(withProviders.parameters["privacy"] == nil)
    }

    @Test func trackRequestSwapSendsStrictlyUuidAndTrimmedInboundTxHash() {
        let longHash = "  " + String(repeating: "a", count: 300) + "\n"
        let request = USwapMultiSwapApi.TrackRequest.swap(
            uuid: "order-uuid-1",
            inboundTxHash: longHash,
            sessionId: UUID().uuidString
        )

        #expect(request.path == "track")
        #expect(Set(request.parameters.keys) == ["uuid", "inboundTxHash"])
        #expect(request.parameters["uuid"] as? String == "order-uuid-1")
        #expect((request.parameters["inboundTxHash"] as? String)?.count == 255)

        let uuidOnly = USwapMultiSwapApi.TrackRequest.swap(uuid: "order-uuid-2", inboundTxHash: "   ")
        #expect(Set(uuidOnly.parameters.keys) == ["uuid"])
    }

    @Test func swapStatusSupportsCommittingAndKeepsCommittingAndActionRequiredPending() {
        #expect(Swap.Status(rawValue: "committing") == .committing)
        #expect(Swap.Status.committing.isExpected)
        #expect(Swap.pendingStatuses.contains(.committing))
        #expect(Swap.pendingStatuses.contains(.actionRequired))
        #expect(!Swap.pendingStatuses.contains(.completed))
        #expect(!Swap.pendingStatuses.contains(.expired))
        #expect(!Swap.pendingStatuses.contains(.failed))
        #expect(!Swap.pendingStatuses.contains(.refunded))
    }

    @Test func allSixPauseReasonsDecode() {
        let rawValues = [
            "aml",
            "kyc_required",
            "frozen",
            "overdue_with_funds",
            "provider_error",
            "manual_review",
        ]

        #expect(Swap.PauseReason.allCases.count == 6)
        for raw in rawValues {
            #expect(Swap.PauseReason(rawValue: raw) != nil)
        }
    }

    @Test func trackResponseMappingDecodesLegMetaRefundAndPauseReason() throws {
        let json = """
        {
          "status": "action_required",
          "fromAsset": "BTC.BTC",
          "toAsset": "ETH.ETH",
          "providers": ["HOUDINI_PRIVATE"],
          "meta": { "pauseReason": "kyc_required" },
          "legs": [
            {
              "status": "refunded",
              "type": "native_send",
              "chainId": "bitcoin",
              "hash": "abc",
              "fromAsset": "BTC.BTC",
              "toAsset": "BTC.BTC",
              "meta": { "refund": true, "pauseReason": "manual_review" }
            }
          ]
        }
        """

        let response = try USwapMultiSwapApi.TrackResponseMapping(JSONString: json).response
        #expect(response.status == "action_required")
        #expect(response.pauseReason == "kyc_required")
        #expect(response.legs.count == 1)
        #expect(response.legs[0].isRefund == true)
        #expect(response.legs[0].pauseReason == "manual_review")
    }

    @Test func v3RateAndPreviewDtosDecodeNewFieldsAndThorChainExecution() throws {
        let json = """
        {
          "expectedBuyAmount": "1.5",
          "minBuyAmount": "1.45",
          "sellAmount": "100",
          "expectedSellAmount": "98.5",
          "buyAsset": "ZEC.ZEC",
          "providers": ["MAYACHAIN"],
          "expiresAt": 1700000000000,
          "amlPolicy": "excellent",
          "fees": [
            { "type": "outbound", "protocol": "MAYACHAIN", "chain": "ZEC", "asset": "ZEC.ZEC", "amount": "0.001" }
          ],
          "addressRules": {
            "destination": {
              "unified": { "receivers": ["orchard", "transparent"], "requiresOneOf": ["orchard"] },
              "transparent": true,
              "tex": false
            },
            "refund": { "transparent": true },
            "source": { "sameAsRefund": true }
          },
          "accuracy": { "matched": 9, "total": 10, "avgDeviation": "0.004" },
          "rate": { "id": "rate-123", "floating": true },
          "meta": {
            "thorchain": { "slippageBps": 42, "totalBps": 50 },
            "near": { "exactOutput": true, "minSellAmount": "97.1" },
            "houdini": { "swapName": "Houdini", "min": "10", "max": "5000", "requiresRefundAddress": true },
            "pancakeswap": { "venues": ["v3", "stable"] }
          },
          "execution": {
            "method": "thorchain_deposit",
            "chain": "ETH",
            "inboundAddress": "0xvault",
            "memo": "=:ZEC.ZEC:u1dest:0",
            "protocol": "mayachain",
            "amount": "100",
            "asset": "ETH.ETH",
            "expiry": "1700000900",
            "delivery": { "kind": "evm_router", "router": "0xrouter" }
          }
        }
        """

        let rateQuote = try USwapMultiSwapApi.RateQuoteResponse(JSONString: json).quote
        #expect(rateQuote.expectedSellAmount == Decimal(string: "98.5"))
        #expect(rateQuote.expiresAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(rateQuote.fees.count == 1)
        #expect(rateQuote.fees[0].type == "outbound")
        #expect(rateQuote.fees[0].protocolName == "MAYACHAIN")
        #expect(rateQuote.addressRules?.destination?.prefersUnified == true)
        #expect(rateQuote.addressRules?.destination?.unified?.requiresOneOf == ["orchard"])
        #expect(rateQuote.addressRules?.refund?.prefersUnified == false)
        #expect(rateQuote.addressRules?.source?.sameAsRefund == true)
        #expect(rateQuote.accuracy == .init(matched: 9, total: 10, avgDeviation: Decimal(string: "0.004")))
        #expect(rateQuote.rate == .init(id: "rate-123", floating: true))
        #expect(rateQuote.meta?.thorchain == .init(slippageBps: 42, totalBps: 50))
        #expect(rateQuote.meta?.near == .init(exactOutput: true, minSellAmount: Decimal(string: "97.1")))
        #expect(rateQuote.meta?.houdini == .init(swapName: "Houdini", min: 10, max: 5000, requiresRefundAddress: true))
        #expect(rateQuote.meta?.pancakeswap == .init(venues: ["v3", "stable"]))

        let preview = try USwapMultiSwapApi.SwapResponseMapping(JSONString: json).response
        if case let .thorchainDeposit(chain, inboundAddress, memo, delivery, protocolName, amount, asset, expiry) = preview.execution {
            #expect(chain == "ETH")
            #expect(inboundAddress == "0xvault")
            #expect(memo == "=:ZEC.ZEC:u1dest:0")
            #expect(delivery.router == "0xrouter")
            #expect(protocolName == "mayachain")
            #expect(amount == 100)
            #expect(asset == "ETH.ETH")
            #expect(expiry == Date(timeIntervalSince1970: 1_700_000_900))
        } else {
            Issue.record("Expected thorchainDeposit execution")
        }
    }

    @Test func networkFeeCoversSolanaDogecoinAndZcash() {
        #expect(USwapMultiSwapApi.NetworkFee.solana(computeUnitPrice: 25_000).parameters["kind"] as? String == "solana")
        #expect(USwapMultiSwapApi.NetworkFee.solana(computeUnitPrice: 25_000).parameters["computeUnitPrice"] as? Int == 25_000)

        let doge = Self.token(.dogecoin, code: "DOGE")
        let zec = Self.token(.zcash, code: "ZEC")
        #expect(USwapCommitRequestBuilder.networkFee(tokenIn: doge, transactionSettings: .bitcoin(satoshiPerByte: 50)) == .utxo(feeRate: 50))
        #expect(USwapCommitRequestBuilder.networkFee(tokenIn: zec, transactionSettings: .bitcoin(satoshiPerByte: 10)) == .utxo(feeRate: 10))
    }

    @Test func evmGasPriceAcceptsEip1559ZeroTipAndLegacy() {
        let eip1559 = USwapEvmFinalQuoteBuilder.gasPrice(json: [
            "maxFeePerGas": "0x3b9aca00",
            "maxPriorityFeePerGas": "0x0",
        ])
        #expect(eip1559 == .eip1559(maxFeePerGas: 1_000_000_000, maxPriorityFeePerGas: 0))

        let legacy = USwapEvmFinalQuoteBuilder.gasPrice(json: ["gasPrice": "20000000000"])
        #expect(legacy == .legacy(gasPrice: 20_000_000_000))
    }

    @Test func dogecoinThorChainDepositAppliesP2pkhAndMaxInputFilters() {
        let execution = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "DOGE",
            inboundAddress: "DVault",
            memo: "=:BTC.BTC:bc1qdest",
            delivery: .init(kind: "transfer", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let params = USwapUtxoFinalQuoteBuilder.sendParameters(
            blockchainType: .dogecoin,
            execution: execution,
            address: "DVault",
            value: 100_000_000,
            feeRate: 1000,
            memo: "=:BTC.BTC:bc1qdest"
        )
        let expectedFilters = thorChainUtxoFilters(blockchainType: .dogecoin)

        #expect(params.changeToFirstInput == true)
        #expect(params.utxoFilters.scriptTypes == expectedFilters.scriptTypes)
        #expect(params.utxoFilters.maxOutputsCountForInputs == expectedFilters.maxOutputsCountForInputs)
    }

    @Test func effectiveProviderIdsFollowV3ProvidersWithoutForceInjectingThorChain() {
        // Offline / empty / unsynced cache -> no providers offered (THORCHAIN routes through /v3)
        #expect(MultiSwapProviderManager.effectiveProviderIds(records: []).isEmpty)

        // Server omits THORCHAIN -> not force-injected
        let withoutThor = [
            SwapProviderRecord(providerId: "NEAR", position: 0, executionType: "transfer", amlPolicy: nil, split: false, suspended: false, exactOutput: true, suspensions: nil, lastSyncTimestamp: 0),
        ]
        #expect(MultiSwapProviderManager.effectiveProviderIds(records: withoutThor) == ["NEAR"])

        // Server includes active THORCHAIN -> offered in server order
        let withThor = [
            SwapProviderRecord(providerId: "THORCHAIN", position: 0, executionType: "thorchain_deposit", amlPolicy: "excellent", split: false, suspended: false, exactOutput: false, suspensions: nil, lastSyncTimestamp: 0),
            SwapProviderRecord(providerId: "NEAR", position: 1, executionType: "transfer", amlPolicy: "fair", split: false, suspended: false, exactOutput: true, suspensions: nil, lastSyncTimestamp: 0),
        ]
        #expect(MultiSwapProviderManager.effectiveProviderIds(records: withThor) == ["THORCHAIN", "NEAR"])

        // Server explicitly marks THORCHAIN suspended -> suppressed
        let suspendedThor = [
            SwapProviderRecord(providerId: "NEAR", position: 0, executionType: "transfer", amlPolicy: nil, split: false, suspended: false, exactOutput: true, suspensions: nil, lastSyncTimestamp: 0),
            SwapProviderRecord(providerId: "THORCHAIN", position: 1, executionType: "thorchain_deposit", amlPolicy: nil, split: false, suspended: true, exactOutput: false, suspensions: nil, lastSyncTimestamp: 0),
        ]
        #expect(MultiSwapProviderManager.effectiveProviderIds(records: suspendedThor) == ["NEAR"])
    }

    @Test func deliversShieldedZcashObeysProviderPolicyAndAddressRules() {
        let eth = Self.token(.ethereum, code: "ETH")
        let doge = Self.token(.dogecoin, code: "DOGE")

        // Native THORCHAIN, THORCHAIN_MEMOLESS, and HOUDINI_PRIVATE are transparent-only for ZEC output
        #expect(!MultiSwapProviderManager.deliversShieldedZcash(providerId: "THORCHAIN", tokenIn: eth))
        #expect(!MultiSwapProviderManager.deliversShieldedZcash(providerId: "THORCHAIN_MEMOLESS", tokenIn: eth))
        #expect(!MultiSwapProviderManager.deliversShieldedZcash(providerId: "THORCHAIN_MEMOLESS", tokenIn: Self.token(.zcash, code: "ZEC")))
        #expect(!MultiSwapProviderManager.deliversShieldedZcash(providerId: "HOUDINI_PRIVATE", tokenIn: eth))
        // MAYACHAIN supports unified from EVM but requires transparent when memo rides OP_RETURN (DOGE/BTC)
        #expect(MultiSwapProviderManager.deliversShieldedZcash(providerId: "MAYACHAIN", tokenIn: eth))
        #expect(!MultiSwapProviderManager.deliversShieldedZcash(providerId: "MAYACHAIN", tokenIn: doge))
        // NEAR delivers unified ZEC
        #expect(MultiSwapProviderManager.deliversShieldedZcash(providerId: "NEAR", tokenIn: eth))
        #expect(MultiSwapProviderManager.deliversShieldedZcash(providerId: "NEAR", tokenIn: doge))
    }

    @Test func httpErrorHelpersRetryBackoffBlacklistAndAddressRules() {
        let retry409InProgress = USwapMultiSwapApi.HttpResponseError(statusCode: 409, json: ["status": "in_progress"])
        let retry502 = USwapMultiSwapApi.HttpResponseError(statusCode: 502, json: nil)
        let nonRetry409RateChanged = USwapMultiSwapApi.HttpResponseError(statusCode: 409, json: ["status": "rate_changed"])
        let nonRetry409Refresh = USwapMultiSwapApi.HttpResponseError(statusCode: 409, json: ["status": "refresh_required"])

        #expect(USwapMultiSwapApi.isRetryableCommitError(retry409InProgress))
        #expect(USwapMultiSwapApi.isRetryableCommitError(retry502))
        #expect(!USwapMultiSwapApi.isRetryableCommitError(nonRetry409RateChanged))
        #expect(!USwapMultiSwapApi.isRetryableCommitError(nonRetry409Refresh))

        #expect(USwapMultiSwapApi.backoffDelay(attempt: 0) == 1)
        #expect(USwapMultiSwapApi.backoffDelay(attempt: 1) == 2)
        #expect(USwapMultiSwapApi.backoffDelay(attempt: 2) == 4)
        #expect(USwapMultiSwapApi.backoffDelay(attempt: 5) == 8)

        #expect(USwapMultiSwapApi.retryAfterSeconds(from: ["Retry-After": "12"]) == 12)
        #expect(USwapMultiSwapApi.retryAfterSeconds(from: ["retry-after": "120"]) == 30)
        #expect(USwapMultiSwapApi.retryDelay(statusCode: 429, retryAfter: 5, attempt: 0) == 5)
        #expect(USwapMultiSwapApi.retryDelay(statusCode: 503, retryAfter: nil, attempt: 1) == 2)
        #expect(USwapMultiSwapApi.retryDelay(statusCode: 400, retryAfter: nil, attempt: 0) == nil)

        let blacklist403 = USwapMultiSwapApi.HttpResponseError(
            statusCode: 403,
            json: ["errorCode": "addressBlacklisted", "error": "Address blacklisted"]
        )
        #expect(USwapMultiSwapApi.isAddressBlacklisted(blacklist403))
        #expect(MultiSwapSendHandler.commitFailureMessage(blacklist403) == "swap.error.address_blacklisted".localized)

        let rules400 = USwapMultiSwapApi.HttpResponseError(
            statusCode: 400,
            json: [
                "message": "Transparent address required",
                "field": "destinationAddress",
                "addressRules": [
                    "destination": ["transparent": true],
                ],
            ]
        )
        let parsedRules = USwapMultiSwapApi.addressRulesError(networkError: rules400)
        #expect(parsedRules?.field == "destinationAddress")
        #expect(parsedRules?.addressRules.destination?.transparent == true)
        #expect(parsedRules?.addressRules.destination?.prefersUnified == false)
    }

    @Test func privateSendAndCrossPayMapV3ErrorsAnd404ProviderErrors() {
        let eth = Self.token(.ethereum, code: "ETH")
        let blacklist403 = USwapMultiSwapApi.HttpResponseError(
            statusCode: 403,
            json: ["errorCode": "addressBlacklisted"]
        )
        if case .addressBlacklisted = PrivateSendService.reason(networkError: blacklist403) {} else {
            Issue.record("Expected PrivateSendUnavailableReason.addressBlacklisted")
        }
        if case .addressBlacklisted = CrossPayService.error(networkError: blacklist403, tokenOut: eth) {} else {
            Issue.record("Expected CrossPayError.addressBlacklisted")
        }

        // 404 { providerErrors: [{ errorCode: "amountTooSmall", minimumAmount: "0.05" }] }
        let rate404Small = USwapMultiSwapApi.HttpResponseError(
            statusCode: 404,
            json: ["providerErrors": [["provider": "NEAR", "errorCode": "amountTooSmall", "minimumAmount": "0.05"]]]
        )
        if case let .belowMinimum(amount) = PrivateSendService.reason(networkError: rate404Small) {
            #expect(amount == Decimal(string: "0.05"))
        } else {
            Issue.record("Expected PrivateSendUnavailableReason.belowMinimum")
        }
        if case let .belowMinimum(amount, _) = CrossPayService.error(rateNetworkError: rate404Small, tokenOut: eth) {
            #expect(amount == Decimal(string: "0.05"))
        } else {
            Issue.record("Expected CrossPayError.belowMinimum")
        }

        // amountTooBig, rateExpired, assetSuspended, fixedRateUnavailable
        let tooBig = [USwapMultiSwapApi.ProviderError(providerId: "NEAR", message: nil, errorCode: "amountTooBig", minimumAmount: nil, maximumAmount: 500)]
        if case let .aboveMaximum(amount) = PrivateSendService.reason(providerErrors: tooBig) {
            #expect(amount == 500)
        } else {
            Issue.record("Expected aboveMaximum")
        }
        if case .previewExpired = PrivateSendService.reason(providerErrors: [.init(providerId: "NEAR", message: nil, errorCode: "rateExpired", minimumAmount: nil, maximumAmount: nil)]) {} else {
            Issue.record("Expected previewExpired")
        }
        if case .providerSuspended = CrossPayService.error(providerErrors: [.init(providerId: "NEAR", message: nil, errorCode: "assetSuspended", minimumAmount: nil, maximumAmount: nil)], tokenOut: eth) {} else {
            Issue.record("Expected providerSuspended")
        }
        if case .noRoute = CrossPayService.error(providerErrors: [.init(providerId: "NEAR", message: nil, errorCode: "fixedRateUnavailable", minimumAmount: nil, maximumAmount: nil)], tokenOut: eth) {} else {
            Issue.record("Expected noRoute for fixedRateUnavailable")
        }
    }

    @Test func transferCommitHonorsCommittedExecutionAmountAndRejectsExcessOrZero() async throws {
        let tokenIn = Self.token(.bitcoin, code: "BTC")
        let tokenOut = Self.token(.ethereum, code: "ETH")

        // Adjusted downward (e.g. 0.999998 <= 1.0) is honored and passed to finalQuoteFactory
        let capturingBuilder = CapturingFinalQuoteBuilder()
        let okProvider = USwapMultiSwapProvider(
            subProvider: TransferCommitStubSubProvider(committedExecutionAmount: Decimal(string: "0.999998")!),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [capturingBuilder])
        )
        let previewQuote = try await okProvider.confirmationQuote(
            multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 10),
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amountIn: 1,
            slippage: 1,
            recipient: nil,
            transactionSettings: nil
        )
        let commitment = try await okProvider.commit(finalQuote: previewQuote)
        #expect(capturingBuilder.lastAmountIn == Decimal(string: "0.999998"))
        #expect(commitment.amountIn == Decimal(string: "0.999998"))

        // Committed amount exceeding user-authorized amountIn (1.05 > 1.0) MUST be rejected
        let excessProvider = USwapMultiSwapProvider(
            subProvider: TransferCommitStubSubProvider(committedExecutionAmount: Decimal(string: "1.05")!),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [CapturingFinalQuoteBuilder()])
        )
        let excessPreview = try await excessProvider.confirmationQuote(
            multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 10),
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amountIn: 1,
            slippage: 1,
            recipient: nil,
            transactionSettings: nil
        )
        await #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try await excessProvider.commit(finalQuote: excessPreview)
        }

        // Committed amount <= 0 MUST be rejected
        let zeroProvider = USwapMultiSwapProvider(
            subProvider: TransferCommitStubSubProvider(committedExecutionAmount: 0),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [CapturingFinalQuoteBuilder()])
        )
        let zeroPreview = try await zeroProvider.confirmationQuote(
            multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 10),
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amountIn: 1,
            slippage: 1,
            recipient: nil,
            transactionSettings: nil
        )
        await #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try await zeroProvider.commit(finalQuote: zeroPreview)
        }
    }

    @Test func zcashDestinationAddressRuleCheckMatchesTransparentAndUnified() {
        let transparentOnly = USwapMultiSwapApi.AddressRules.FieldRule(unified: nil, transparent: true, tex: false)
        let texAllowed = USwapMultiSwapApi.AddressRules.FieldRule(unified: nil, transparent: true, tex: true)
        let unifiedAllowed = USwapMultiSwapApi.AddressRules.FieldRule(
            unified: .init(receivers: ["orchard", "transparent"], requiresOneOf: ["orchard"]),
            transparent: true
        )

        #expect(DefaultUSwapSubProvider.isAllowedZcashDestination("t1Rv4exT7bqhZqi2j7xz8bUHDMxwosrjADU", rule: transparentOnly))
        #expect(DefaultUSwapSubProvider.isAllowedZcashDestination("t3Vz22vK5z2LcKEdg16Yv4FFneEL1zg9ojd", rule: transparentOnly))
        #expect(!DefaultUSwapSubProvider.isAllowedZcashDestination("u1unifiedexample", rule: transparentOnly))
        #expect(!DefaultUSwapSubProvider.isAllowedZcashDestination("tex1example", rule: transparentOnly))
        #expect(DefaultUSwapSubProvider.isAllowedZcashDestination("tex1example", rule: texAllowed))
        #expect(DefaultUSwapSubProvider.isAllowedZcashDestination("u1unifiedexample", rule: unifiedAllowed))
    }

    @Test func rateBatcherIncludesThorChainWithMatchingAggregatorProviders() {
        let api = USwapMultiSwapApi(baseURL: URL(string: "https://api.thorchain.org/v3")!, apiKey: nil, networkManager: NetworkManager())
        let keyA = USwapBatchRateKey(sellAsset: "ETH.ETH", buyAsset: "BTC.BTC", chainId: "1")
        let keyB = USwapBatchRateKey(sellAsset: "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", buyAsset: "0xtoken", chainId: "1")

        let pThor = USwapMultiSwapProvider(
            subProvider: BatchStubSubProvider(info: .thorChain, key: keyA, api: api),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )
        let pMaya = USwapMultiSwapProvider(
            subProvider: BatchStubSubProvider(info: .maya, key: keyA, api: api),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )
        let pNear = USwapMultiSwapProvider(
            subProvider: BatchStubSubProvider(info: .near, key: keyA, api: api),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )
        let pPancake = USwapMultiSwapProvider(
            subProvider: BatchStubSubProvider(info: .pancakeSwap, key: keyB, api: api),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )
        let standalone = StandaloneStubProvider(id: "CUSTOM_STANDALONE")

        let partition = USwapRateBatcher.partition(
            providers: [standalone, pThor, pMaya, pNear, pPancake],
            tokenIn: Self.token(.ethereum, code: "ETH"),
            tokenOut: Self.token(.bitcoin, code: "BTC")
        )

        #expect(partition.standalone.map(\.id) == ["CUSTOM_STANDALONE"])
        #expect(partition.batches.count == 2)
        #expect(partition.batches[0].providers.map(\.id) == ["THORCHAIN", "MAYACHAIN", "NEAR"])
        #expect(partition.batches[1].providers.map(\.id) == ["PANCAKESWAP_API"])
    }

    @Test func supportsThorChainDepositExcludesUnsupportedSellChainsPerProvider() {
        let supportedForBoth: [BlockchainType] = [
            .ethereum, .arbitrumOne, .avalanche, .base, .binanceSmartChain,
            .bitcoin, .bitcoinCash, .ecash, .litecoin, .dash, .dogecoin,
            .thorChain, .mayaChain,
        ]
        for chain in supportedForBoth {
            let sellToken = Self.token(chain, code: chain.uid.uppercased())
            #expect(SwapProviderResolver.supportsThorChainDeposit(token: sellToken, providerId: "THORCHAIN"))
            #expect(SwapProviderResolver.supportsThorChainDeposit(token: sellToken, providerId: "MAYACHAIN"))
        }

        // TRON (native TRX + TRC-20), native SOL, and native XRP are supported for THORCHAIN sells
        // (and remain excluded on MAYACHAIN). Non-native SPL and XRP issued assets are refused on both.
        let trx = Self.token(.tron, code: "TRX")
        let tronUsdt = Token(
            coin: Coin(uid: "tether", name: "Tether", code: "USDT"),
            blockchain: Blockchain(type: .tron, name: "TRON", explorerUrl: nil),
            type: .eip20(address: "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t"),
            decimals: 6
        )
        let sol = Self.token(.solana, code: "SOL")
        let splUsdc = Token(
            coin: Coin(uid: "usd-coin", name: "USDC", code: "USDC"),
            blockchain: Blockchain(type: .solana, name: "Solana", explorerUrl: nil),
            type: .spl(address: "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"),
            decimals: 6
        )
        let xrp = Self.token(.xrp, code: "XRP")
        let xrpIssued = Token(
            coin: Coin(uid: "rlusd", name: "RLUSD", code: "RLUSD"),
            blockchain: Blockchain(type: .xrp, name: "XRP Ledger", explorerUrl: nil),
            type: .xrpAsset(currency: "RLUSD", issuer: "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh"),
            decimals: 15
        )
        for thorOnlySellToken in [trx, tronUsdt, sol, xrp] {
            #expect(SwapProviderResolver.supportsThorChainDeposit(token: thorOnlySellToken, providerId: "THORCHAIN"))
            #expect(!SwapProviderResolver.supportsThorChainDeposit(token: thorOnlySellToken, providerId: "MAYACHAIN"))
        }
        for unsupportedNonNative in [splUsdc, xrpIssued] {
            #expect(!SwapProviderResolver.supportsThorChainDeposit(token: unsupportedNonNative, providerId: "THORCHAIN"))
            #expect(!SwapProviderResolver.supportsThorChainDeposit(token: unsupportedNonNative, providerId: "MAYACHAIN"))
        }

        // ZEC sell uses Maya's shieldedMemoAddress; THORChain requires transparent OP_RETURN which iOS cannot build.
        let zec = Self.token(.zcash, code: "ZEC")
        #expect(!SwapProviderResolver.supportsThorChainDeposit(token: zec, providerId: "THORCHAIN"))
        #expect(SwapProviderResolver.supportsThorChainDeposit(token: zec, providerId: "MAYACHAIN"))

        let unsupportedSellChains: [BlockchainType] = [.ton, .stellar, .monero, .zano, .near]
        for chain in unsupportedSellChains {
            let sellToken = Self.token(chain, code: chain.uid.uppercased())
            #expect(!SwapProviderResolver.supportsThorChainDeposit(token: sellToken, providerId: "THORCHAIN"))
            #expect(!SwapProviderResolver.supportsThorChainDeposit(token: sellToken, providerId: "MAYACHAIN"))
        }
    }

    @Test func thorChainAggregatorConfirmationValidatesMemoDestinationAndTransparentZcashWithoutAddressRules() async throws {
        let btc = Self.token(.bitcoin, code: "BTC")
        let zec = Self.token(.zcash, code: "ZEC")
        let rune = Self.token(.thorChain, code: "RUNE")
        let transparentZec = "t1Rv4exT7bqhZqi2j7xz8bUHDMxwosrjADU"
        let texZec = "tex1s2rt77ggv6q989lr49rkgzmh5snkleiku3ygux"
        let unifiedZec = "u1unifiedexampleaddress"

        // Downgraded non-thorchain_deposit execution on THORCHAIN MUST be rejected before builder runs
        let downgradedProvider = USwapMultiSwapProvider(
            subProvider: ThorChainPreviewStubSubProvider(
                execution: .signedTransaction(chain: "ETH", transactions: [], approval: nil),
                destinationAddress: transparentZec,
                addressRules: nil
            ),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [RejectingFinalQuoteBuilder()])
        )
        await #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try await downgradedProvider.confirmationQuote(
                multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 1),
                tokenIn: btc,
                tokenOut: zec,
                amountIn: 1,
                slippage: 1,
                recipient: transparentZec,
                transactionSettings: nil
            )
        }

        // Mismatched memo destination on THORCHAIN aggregator route MUST fail before builder runs
        let mismatchedExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "BTC",
            inboundAddress: "bc1qvault",
            memo: "=:ZEC.ZEC:t1OtherAddressNotUser11111111111111",
            delivery: .init(kind: "utxo_op_return", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let mismatchedProvider = USwapMultiSwapProvider(
            subProvider: ThorChainPreviewStubSubProvider(
                execution: mismatchedExec,
                destinationAddress: transparentZec,
                addressRules: nil
            ),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [RejectingFinalQuoteBuilder()])
        )
        await #expect(throws: ThorChainSwapMemo.ValidationError.destinationMismatch) {
            _ = try await mismatchedProvider.confirmationQuote(
                multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 1),
                tokenIn: btc,
                tokenOut: zec,
                amountIn: 1,
                slippage: 1,
                recipient: transparentZec,
                transactionSettings: nil
            )
        }

        // Unified ZEC destination on THORCHAIN MUST be rejected even when server omits `addressRules`
        let unifiedExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "BTC",
            inboundAddress: "bc1qvault",
            memo: "=:ZEC.ZEC:\(unifiedZec)",
            delivery: .init(kind: "utxo_op_return", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let unifiedProvider = USwapMultiSwapProvider(
            subProvider: ThorChainPreviewStubSubProvider(
                execution: unifiedExec,
                destinationAddress: unifiedZec,
                addressRules: nil
            ),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [RejectingFinalQuoteBuilder()])
        )
        do {
            _ = try await unifiedProvider.confirmationQuote(
                multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 1),
                tokenIn: btc,
                tokenOut: zec,
                amountIn: 1,
                slippage: 1,
                recipient: unifiedZec,
                transactionSettings: nil
            )
            Issue.record("Unified ZEC destination must be rejected for THORCHAIN even without addressRules")
        } catch BaseThorChainMultiSwapProvider.SwapError.transparentZcashRequired {
            // expected
        }

        // DefaultUSwapSubProvider.preview also rejects custom unified ZEC recipient pre-flight without addressRules
        let api = USwapMultiSwapApi(baseURL: URL(string: "https://api.thorchain.org/v3")!, apiKey: nil, networkManager: NetworkManager())
        let directSubProvider = StaticAssetDefaultSubProvider(
            info: .thorChain,
            api: api,
            assets: [btc.tokenQuery.id.lowercased(): "BTC.BTC", zec.tokenQuery.id.lowercased(): "ZEC.ZEC"]
        )
        do {
            _ = try await directSubProvider.preview(
                input: USwapPreviewInput(
                    multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 1),
                    tokenIn: btc,
                    tokenOut: zec,
                    amountIn: 1,
                    slippage: 1,
                    recipient: unifiedZec,
                    transactionSettings: nil
                )
            )
            Issue.record("DefaultUSwapSubProvider.preview must reject unified ZEC destination for THORCHAIN")
        } catch BaseThorChainMultiSwapProvider.SwapError.transparentZcashRequired {
            // expected
        }

        // Transparent and TEX ZEC destinations succeed when memo matches, including MsgDeposit (empty inboundAddress)
        for validZec in [transparentZec, texZec] {
            let validExec = USwapMultiSwapApi.Execution.thorchainDeposit(
                chain: "THOR",
                inboundAddress: "",
                memo: "=:ZEC.ZEC:\(validZec):0",
                delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
            )
            let validProvider = USwapMultiSwapProvider(
                subProvider: ThorChainPreviewStubSubProvider(
                    execution: validExec,
                    destinationAddress: validZec,
                    addressRules: nil
                ),
                rateQuoteFactory: USwapRateQuoteFactory(builders: []),
                finalQuoteFactory: USwapFinalQuoteFactory(builders: [CapturingFinalQuoteBuilder()])
            )
            let finalQuote = try await validProvider.confirmationQuote(
                multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 1),
                tokenIn: rune,
                tokenOut: zec,
                amountIn: 10,
                slippage: 1,
                recipient: validZec,
                transactionSettings: nil
            )
            #expect(finalQuote.depositAddress == nil)
            #expect(finalQuote.depositMemo == "=:ZEC.ZEC:\(validZec):0")
        }
    }

    @Test func evmThorChainDepositValidatesRouterTargetAndDepositWithExpiryCalldata() throws {
        let router = "0xD37BbE5744D730a1d98d8DC97c42F0Ca46aD7146"
        let vault = "0x6b4068070d95d87b321909bb21c8979fba2b8876"
        let other = "0x000000000000000000000000000000000000dEaD"
        let zero = "0x0000000000000000000000000000000000000000"
        let memo = "=:BTC.BTC:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq:27504"
        let eth = Token(
            coin: Coin(uid: "ethereum", name: "Ethereum", code: "ETH"),
            blockchain: Blockchain(type: .ethereum, name: "Ethereum", explorerUrl: nil),
            type: .native,
            decimals: 18
        )
        let usdt = Token(
            coin: Coin(uid: "tether", name: "Tether", code: "USDT"),
            blockchain: Blockchain(type: .ethereum, name: "Ethereum", explorerUrl: nil),
            type: .eip20(address: "0xdAC17F958D2ee523a2206206994597C13D831ec7"),
            decimals: 6
        )
        let execution = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "ETH",
            inboundAddress: vault,
            memo: memo,
            delivery: .init(kind: "evm_contract_call", router: router, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )

        let amountEth = Decimal(string: "0.01")!
        let amountEthWei = BigUInt(10_000_000_000_000_000)
        let nativeData = Self.encodeDepositWithExpiry(vault: vault, asset: zero, amount: amountEthWei, memo: memo)
        let nativeTx = try TransactionData(to: EvmKit.Address(hex: router), value: amountEthWei, input: nativeData)

        // Valid native ETH depositWithExpiry targeting router
        try USwapEvmFinalQuoteBuilder.validateThorChainDeposit(
            to: router.lowercased(),
            transactionData: nativeTx,
            execution: execution,
            tokenIn: eth,
            amountIn: amountEth
        )

        // Valid ERC-20 depositWithExpiry targeting router with value == 0
        let tokenData = Self.encodeDepositWithExpiry(
            vault: vault,
            asset: "0xdac17f958d2ee523a2206206994597c13d831ec7",
            amount: BigUInt(600_000_000),
            memo: memo
        )
        let tokenTx = try TransactionData(to: EvmKit.Address(hex: router), value: 0, input: tokenData)
        try USwapEvmFinalQuoteBuilder.validateThorChainDeposit(
            to: router,
            transactionData: tokenTx,
            execution: execution,
            tokenIn: usdt,
            amountIn: 600
        )

        // Wrong target address rejected
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            try USwapEvmFinalQuoteBuilder.validateThorChainDeposit(
                to: other,
                transactionData: nativeTx,
                execution: execution,
                tokenIn: eth,
                amountIn: amountEth
            )
        }

        // Tampered memo inside calldata (different from verified `execution.memo`) rejected
        let tamperedMemoData = Self.encodeDepositWithExpiry(vault: vault, asset: zero, amount: amountEthWei, memo: "=:BTC.BTC:bc1qattacker")
        let tamperedMemoTx = try TransactionData(to: EvmKit.Address(hex: router), value: amountEthWei, input: tamperedMemoData)
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            try USwapEvmFinalQuoteBuilder.validateThorChainDeposit(
                to: router,
                transactionData: tamperedMemoTx,
                execution: execution,
                tokenIn: eth,
                amountIn: amountEth
            )
        }

        // Tampered vault, wrong amount, wrong value, wrong token asset, wrong selector rejected
        let tamperedVaultTx = try TransactionData(
            to: EvmKit.Address(hex: router),
            value: amountEthWei,
            input: Self.encodeDepositWithExpiry(vault: other, asset: zero, amount: amountEthWei, memo: memo)
        )
        let wrongAmountTx = try TransactionData(
            to: EvmKit.Address(hex: router),
            value: amountEthWei,
            input: Self.encodeDepositWithExpiry(vault: vault, asset: zero, amount: amountEthWei * 2, memo: memo)
        )
        let wrongValueTx = try TransactionData(to: EvmKit.Address(hex: router), value: 0, input: nativeData)
        let wrongSelectorTx = try TransactionData(
            to: EvmKit.Address(hex: router),
            value: amountEthWei,
            input: Self.encodeDepositWithExpiry(vault: vault, asset: zero, amount: amountEthWei, memo: memo, selector: "a9059cbb")
        )
        for badTx in [tamperedVaultTx, wrongAmountTx, wrongValueTx, wrongSelectorTx] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                try USwapEvmFinalQuoteBuilder.validateThorChainDeposit(
                    to: router,
                    transactionData: badTx,
                    execution: execution,
                    tokenIn: eth,
                    amountIn: amountEth
                )
            }
        }

        // ERC-20 carrying native asset zero address or non-zero ETH value rejected
        let wrongTokenAssetTx = try TransactionData(
            to: EvmKit.Address(hex: router),
            value: 0,
            input: Self.encodeDepositWithExpiry(vault: vault, asset: zero, amount: BigUInt(600_000_000), memo: memo)
        )
        let nonZeroValueTokenTx = try TransactionData(to: EvmKit.Address(hex: router), value: 1, input: tokenData)
        for badTokenTx in [wrongTokenAssetTx, nonZeroValueTokenTx] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                try USwapEvmFinalQuoteBuilder.validateThorChainDeposit(
                    to: router,
                    transactionData: badTokenTx,
                    execution: execution,
                    tokenIn: usdt,
                    amountIn: 600
                )
            }
        }

        // Out-of-bounds memo offset / length rejected cleanly without crashing
        let oobOffsetTx = try TransactionData(
            to: EvmKit.Address(hex: router),
            value: amountEthWei,
            input: Self.replacingWord(in: nativeData, wordIndex: 3, hexWord: String(repeating: "f", count: 64))
        )
        let oobLengthTx = try TransactionData(
            to: EvmKit.Address(hex: router),
            value: amountEthWei,
            input: Self.replacingWord(in: nativeData, wordIndex: 5, hexWord: "000000000000000000000000000000000000000000000000000000000000ffff")
        )
        for badBoundsTx in [oobOffsetTx, oobLengthTx] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                try USwapEvmFinalQuoteBuilder.validateThorChainDeposit(
                    to: router,
                    transactionData: badBoundsTx,
                    execution: execution,
                    tokenIn: eth,
                    amountIn: amountEth
                )
            }
        }

        // Non-thorchain_deposit routes pass untouched
        try USwapEvmFinalQuoteBuilder.validateThorChainDeposit(
            to: other,
            transactionData: try TransactionData(to: EvmKit.Address(hex: other), value: 0, input: Data()),
            execution: .signedTransaction(chain: "ETH", transactions: [], approval: nil),
            tokenIn: eth,
            amountIn: amountEth
        )
    }

    @Test func thorChainSettlementBuilderResolvesDepositAndSendCorrectly() throws {
        let rune = Self.token(.thorChain, code: "RUNE")
        let securedBtc = Token(
            coin: Coin(uid: "bitcoin", name: "Bitcoin", code: "BTC"),
            blockchain: Blockchain(type: .thorChain, name: "THORChain", explorerUrl: nil),
            type: .thorChainAsset(denom: "btc-btc"),
            decimals: 8
        )
        let cacao = Self.token(.mayaChain, code: "CACAO")
        let memo = "=:ETH.ETH:0x1234567890abcdef1234567890abcdef12345678"
        let validThorVault = "thor1le9eykyndunax8k24w8fykd8ndx35w2h27c008"

        // THOR.RUNE with cosmos_memo and no vault -> MsgDeposit
        let runeDeposit = try USwapThorChainFinalQuoteBuilder.resolveKind(
            tokenIn: rune,
            execution: .thorchainDeposit(
                chain: "THOR",
                inboundAddress: "",
                memo: memo,
                delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
            )
        )
        if case let .deposit(asset) = runeDeposit.kind {
            #expect(asset == ThorChainKit.Network.mainnet.chain.nativeAsset)
        } else {
            Issue.record("Expected MsgDeposit for RUNE without inbound vault")
        }

        // THORChain secured asset (BTC-BTC) with cosmos_memo and no vault -> MsgDeposit
        let securedDeposit = try USwapThorChainFinalQuoteBuilder.resolveKind(
            tokenIn: securedBtc,
            execution: .thorchainDeposit(
                chain: "THOR",
                inboundAddress: "",
                memo: memo,
                delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
            )
        )
        if case let .deposit(asset) = securedDeposit.kind {
            #expect(asset == (try ThorChainKit.Asset(notation: "BTC-BTC")))
        } else {
            Issue.record("Expected MsgDeposit for secured asset without inbound vault")
        }

        // MAYA.CACAO with cosmos_memo and no vault -> MsgDeposit
        let cacaoDeposit = try USwapThorChainFinalQuoteBuilder.resolveKind(
            tokenIn: cacao,
            execution: .thorchainDeposit(
                chain: "MAYA",
                inboundAddress: "",
                memo: memo,
                delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
            )
        )
        if case let .deposit(asset) = cacaoDeposit.kind {
            #expect(asset == .cacao)
        } else {
            Issue.record("Expected MsgDeposit for CACAO without inbound vault")
        }

        // RUNE sell into Maya vault: cosmos_memo WITH inbound vault -> Bank Send (NOT rejected!)
        let mayaRuneSend = try USwapThorChainFinalQuoteBuilder.resolveKind(
            tokenIn: rune,
            execution: .thorchainDeposit(
                chain: "THOR",
                inboundAddress: validThorVault,
                memo: memo,
                delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
            )
        )
        if case let .send(recipient) = mayaRuneSend.kind {
            #expect(recipient.raw == validThorVault)
        } else {
            Issue.record("Expected Bank Send when cosmos_memo route names an inbound vault")
        }

        // Non-cosmos_memo route with missing vault -> contradictory, refused
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                tokenIn: rune,
                execution: .thorchainDeposit(
                    chain: "THOR",
                    inboundAddress: "",
                    memo: memo,
                    delivery: .init(kind: "utxo_op_return", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
                )
            )
        }

        // Transfer route -> bank send to validated sell-chain deposit address carrying optional memo
        let thorTransfer = try USwapThorChainFinalQuoteBuilder.resolveKind(
            tokenIn: rune,
            execution: .transfer(chain: "THOR", depositAddress: validThorVault, amount: 1, attachment: .text(memo), unsignedTx: nil)
        )
        #expect(thorTransfer.memo == memo)
        if case let .send(recipient) = thorTransfer.kind {
            #expect(recipient.raw == validThorVault)
        } else {
            Issue.record("Expected Bank Send for transfer route on THORChain")
        }

        // Unsupported signedTransaction execution -> noTransactionData
        #expect(throws: USwapMultiSwapProvider.SwapError.noTransactionData) {
            _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                tokenIn: rune,
                execution: .signedTransaction(chain: "THOR", transactions: [], approval: nil)
            )
        }
    }

    @Test func pancakeSwapSupportsOnlySameChainBscEthBase() {
        let api = USwapMultiSwapApi(baseURL: URL(string: "https://api.thorchain.org/v3")!, apiKey: nil, networkManager: NetworkManager())
        let sub = PancakeSwapUSwapSubProvider(
            info: .pancakeSwap,
            api: api,
            assetRepository: nil,
            commitRequestBuilder: USwapCommitRequestBuilder(providerId: USwapProviderInfo.pancakeSwap.id),
            tracker: USwapTracker(api: api, shouldSimulateFailure: { false })
        )

        let bnb = Self.token(.binanceSmartChain, code: "BNB")
        let cake = Token(
            coin: Coin(uid: "cake", name: "Cake", code: "CAKE"),
            blockchain: Blockchain(type: .binanceSmartChain, name: "BSC", explorerUrl: nil),
            type: .eip20(address: "0x0e09fabb73bd3ade0a17ecc321fd13a19e81ce82"),
            decimals: 18
        )
        let eth = Self.token(.ethereum, code: "ETH")
        let baseEth = Self.token(.base, code: "ETH")
        let baseUsdc = Token(
            coin: Coin(uid: "usdc", name: "USDC", code: "USDC"),
            blockchain: Blockchain(type: .base, name: "Base", explorerUrl: nil),
            type: .eip20(address: "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913"),
            decimals: 6
        )
        let arb = Self.token(.arbitrumOne, code: "ETH")

        #expect(sub.supports(tokenIn: bnb, tokenOut: cake))
        #expect(sub.supports(tokenIn: baseEth, tokenOut: baseUsdc))
        #expect(!sub.supports(tokenIn: bnb, tokenOut: eth))
        #expect(!sub.supports(tokenIn: arb, tokenOut: arb))
    }

    @Test func supportsThorChainMemolessAllowsOnlyNativeZecSells() {
        let zec = Self.token(.zcash, code: "ZEC")
        let nonNativeZec = Token(
            coin: Coin(uid: "zcash-token", name: "ZEC Token", code: "ZEC"),
            blockchain: Blockchain(type: .zcash, name: "Zcash", explorerUrl: nil),
            type: .unsupported(type: "custom", reference: "custom"),
            decimals: 8
        )

        #expect(SwapProviderResolver.supportsThorChainMemoless(token: zec))
        #expect(!SwapProviderResolver.supportsThorChainMemoless(token: nonNativeZec))

        let disallowedChains: [BlockchainType] = [
            .bitcoin, .ethereum, .arbitrumOne, .base, .binanceSmartChain,
            .solana, .xrp, .tron, .thorChain, .mayaChain, .dogecoin, .litecoin, .near,
        ]
        for chain in disallowedChains {
            let sellToken = Self.token(chain, code: chain.uid.uppercased())
            #expect(!SwapProviderResolver.supportsThorChainMemoless(token: sellToken))
        }
    }

    @Test func rateBatcherIncludesThorChainMemolessOnlyOnZecSells() {
        let api = USwapMultiSwapApi(baseURL: URL(string: "https://api.thorchain.org/v3")!, apiKey: nil, networkManager: NetworkManager())
        let zec = Self.token(.zcash, code: "ZEC")
        let btc = Self.token(.bitcoin, code: "BTC")
        let eth = Self.token(.ethereum, code: "ETH")
        let assets: [String: String] = [
            zec.tokenQuery.id.lowercased(): "ZEC.ZEC",
            btc.tokenQuery.id.lowercased(): "BTC.BTC",
            eth.tokenQuery.id.lowercased(): "ETH.ETH",
        ]

        let pThor = USwapMultiSwapProvider(
            subProvider: StaticAssetDefaultSubProvider(
                info: .thorChain,
                api: api,
                assets: assets,
                supportsSourceToken: { SwapProviderResolver.supportsThorChainDeposit(token: $0, providerId: USwapProviderInfo.thorChain.id) }
            ),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )
        let pMemoless = USwapMultiSwapProvider(
            subProvider: StaticAssetDefaultSubProvider(
                info: .thorChainMemoless,
                api: api,
                assets: assets,
                supportsSourceToken: { SwapProviderResolver.supportsThorChainMemoless(token: $0) }
            ),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )
        let pMaya = USwapMultiSwapProvider(
            subProvider: StaticAssetDefaultSubProvider(
                info: .maya,
                api: api,
                assets: assets,
                supportsSourceToken: { SwapProviderResolver.supportsThorChainDeposit(token: $0, providerId: USwapProviderInfo.maya.id) }
            ),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )
        let pNear = USwapMultiSwapProvider(
            subProvider: StaticAssetDefaultSubProvider(info: .near, api: api, assets: assets),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )
        let pHoudini = USwapMultiSwapProvider(
            subProvider: StaticAssetDefaultSubProvider(info: .houdiniPrivate, api: api, assets: assets),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [])
        )

        let allProviders: [IMultiSwapProvider] = [pThor, pMemoless, pMaya, pNear, pHoudini]

        // ZEC sell: THORCHAIN_MEMOLESS batches alongside MAYACHAIN, NEAR, HOUDINI_PRIVATE; THORCHAIN excluded
        let zecSellValid = allProviders.filter { $0.supports(tokenIn: zec, tokenOut: btc) }
        let zecPartition = USwapRateBatcher.partition(providers: zecSellValid, tokenIn: zec, tokenOut: btc)
        #expect(zecPartition.standalone.isEmpty)
        #expect(zecPartition.batches.count == 1)
        #expect(zecPartition.batches[0].key == USwapBatchRateKey(sellAsset: "ZEC.ZEC", buyAsset: "BTC.BTC", chainId: "zcash"))
        #expect(zecPartition.batches[0].providers.map(\.id) == ["THORCHAIN_MEMOLESS", "MAYACHAIN", "NEAR", "HOUDINI_PRIVATE"])

        // Non-ZEC sells (BTC -> ETH and ETH -> ZEC): THORCHAIN_MEMOLESS excluded; THORCHAIN handles them without duplication
        for (sell, buy) in [(btc, eth), (eth, zec)] {
            #expect(!pMemoless.supports(tokenIn: sell, tokenOut: buy))
            #expect(pMemoless.batchRateKey(tokenIn: sell, tokenOut: buy) == nil)
            let valid = allProviders.filter { $0.supports(tokenIn: sell, tokenOut: buy) }
            let partition = USwapRateBatcher.partition(providers: valid, tokenIn: sell, tokenOut: buy)
            #expect(partition.batches.count == 1)
            #expect(!partition.batches[0].providers.map(\.id).contains("THORCHAIN_MEMOLESS"))
            #expect(partition.batches[0].providers.map(\.id).contains("THORCHAIN"))
        }
    }

    @Test func memolessMetaDecodesOnRatePreviewAndCommitAndMergesIntoSwapResponse() throws {
        let previewJson = """
        {
          "expectedBuyAmount": "0.00245",
          "minBuyAmount": "0.0024",
          "sellAmount": "4.999",
          "buyAsset": "BTC.BTC",
          "providers": ["THORCHAIN_MEMOLESS"],
          "previewToken": "tok-memoless-1",
          "stubDepositAddress": "t1StubVaultAddress11111111111111111",
          "addressRules": {
            "refund": { "transparent": true, "tex": true },
            "source": { "transparent": true }
          },
          "meta": {
            "thorchain": {
              "slippageBps": 25,
              "totalBps": 35,
              "memoless": {
                "requestedAmount": "5",
                "quotedAmount": "4.999",
                "maxReduction": "0.001"
              }
            }
          }
        }
        """

        let rateQuote = try USwapMultiSwapApi.RateQuoteResponse(JSONString: previewJson).quote
        #expect(rateQuote.meta?.thorchain?.memoless == .init(
            requestedAmount: 5,
            quotedAmount: Decimal(string: "4.999"),
            maxReduction: Decimal(string: "0.001")
        ))

        let preview = try USwapMultiSwapApi.SwapResponseMapping(JSONString: previewJson).response
        #expect(preview.execution == nil)
        #expect(preview.stubDepositAddress == "t1StubVaultAddress11111111111111111")
        #expect(preview.meta?.thorchain?.memoless?.quotedAmount == Decimal(string: "4.999"))

        let commitJson = """
        {
          "status": "ok",
          "uuid": "memoless-order-1",
          "sellAmount": "4.99912345",
          "expectedBuyAmount": "0.00245",
          "minBuyAmount": "0.0024",
          "execution": {
            "method": "transfer",
            "chain": "ZEC",
            "depositAddress": "t1RealVaultAddress22222222222222222",
            "amount": "4.99912345",
            "asset": "ZEC.ZEC"
          },
          "meta": {
            "thorchain": {
              "memoless": {
                "reference": "12345",
                "registrationHash": "REGHASH0123456789"
              }
            }
          }
        }
        """

        let commit = try USwapMultiSwapApi.CommitResponseMapping(JSONString: commitJson).response
        #expect(commit.uuid == "memoless-order-1")
        #expect(commit.memolessMeta == .init(reference: "12345", registrationHash: "REGHASH0123456789"))
        if case let .transfer(chain, depositAddress, amount, attachment, _) = commit.execution {
            #expect(chain == "ZEC")
            #expect(depositAddress == "t1RealVaultAddress22222222222222222")
            #expect(amount == Decimal(string: "4.99912345"))
            #expect(attachment == nil)
        } else {
            Issue.record("Expected transfer execution for THORCHAIN_MEMOLESS commit")
        }

        let merged = preview.merging(commit: commit)
        #expect(merged.stubDepositAddress == nil)
        #expect(merged.previewToken == nil)
        #expect(merged.meta?.thorchain?.memoless == .init(
            requestedAmount: 5,
            quotedAmount: Decimal(string: "4.999"),
            maxReduction: Decimal(string: "0.001"),
            reference: "12345",
            registrationHash: "REGHASH0123456789"
        ))
    }

    @Test func decimalTransformPreservesExactPrecisionAndRejectsMalformedOrBooleanInputs() {
        #expect(USwapMultiSwapApi.decimalTransform.transformFromJSON("4.99912345") == Decimal(string: "4.99912345"))
        #expect(USwapMultiSwapApi.decimalTransform.transformFromJSON("0.00200001") == Decimal(string: "0.00200001"))
        #expect(USwapMultiSwapApi.decimalTransform.transformFromJSON("20999999.99999999") == Decimal(string: "20999999.99999999"))
        #expect(USwapMultiSwapApi.decimalTransform.transformFromJSON("1e-8") == Decimal(string: "0.00000001"))
        #expect(USwapMultiSwapApi.decimalTransform.transformFromJSON(NSNumber(value: 5)) == 5)

        let invalidInputs: [Any] = [
            "",
            "   ",
            "4.99912345abc",
            "4.999.12345",
            "4,999",
            "1.",
            "NaN",
            "-inf",
            NSNumber(value: true),
            NSNumber(value: false),
        ]
        for invalid in invalidInputs {
            #expect(USwapMultiSwapApi.decimalTransform.transformFromJSON(invalid) == nil)
        }
    }

    @Test func zcashExactZatoshiConversionPreservesEightDecimalsAndRejectsSubZatoshi() throws {
        let exactCases: [(String, Int64)] = [
            ("4.99912345", 499_912_345),
            ("4.999123450", 499_912_345),
            ("5.000000000", 500_000_000),
            ("0.00200001", 200_001),
            ("0.00000001", 1),
            ("5", 500_000_000),
            ("20999999.99999999", 2_099_999_999_999_999),
            ("21000000", 2_100_000_000_000_000),
        ]
        for (raw, expectedZatoshi) in exactCases {
            let decimal = try #require(Decimal(string: raw))
            #expect(ZcashSendService.exactZatoshi(from: decimal) == expectedZatoshi)
            #expect(ZcashAdapter.exactZatoshi(from: decimal) == expectedZatoshi)
            #expect(try USwapZcashFinalQuoteBuilder.transferZatoshi(amountIn: decimal, isStub: false).amount == expectedZatoshi)
        }

        // POSIX payment URI formatting preserves MayaChain 0-value memo output and exact 1e-8 decimals without scientific notation
        #expect(ZcashSendService.paymentURIAmountString(0) == "0")
        #expect(ZcashSendService.paymentURIAmountString(try #require(Decimal(string: "0.00000001"))) == "0.00000001")
        #expect(ZcashSendService.paymentURIAmountString(try #require(Decimal(string: "5.000000000"))) == "5")
        #expect(ZcashSendService.paymentURIAmountString(try #require(Decimal(string: "4.99912345"))) == "4.99912345")

        let invalidValues: [Decimal] = [
            try #require(Decimal(string: "4.999123451")),
            try #require(Decimal(string: "0.000000001")),
            0,
            -1,
            try #require(Decimal(string: "21000000.00000001")),
            Decimal.nan,
        ]
        for invalid in invalidValues {
            #expect(ZcashSendService.exactZatoshi(from: invalid) == nil)
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try USwapZcashFinalQuoteBuilder.transferZatoshi(amountIn: invalid, isStub: false)
            }
        }
    }

    @Test func thorChainMemolessCommitEnforcesExactAmountNoAttachmentAndPersistsCommittedAmount() async throws {
        let zec = Self.token(.zcash, code: "ZEC")
        let btc = Self.token(.bitcoin, code: "BTC")
        let exactAmount = try #require(Decimal(string: "4.99912345"))

        // Happy path: preview uses stub only for fee estimate; commit sends exact 4.99912345 (499_912_345 zatoshi)
        let capturingBuilder = CapturingFinalQuoteBuilder()
        let okProvider = USwapMultiSwapProvider(
            subProvider: MemolessCommitStubSubProvider(
                commitExecution: .transfer(
                    chain: "ZEC",
                    depositAddress: "t1RealVaultAddress22222222222222222",
                    amount: exactAmount,
                    attachment: nil,
                    unsignedTx: nil
                ),
                commitSellAmount: exactAmount
            ),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [capturingBuilder])
        )
        let previewQuote = try await okProvider.confirmationQuote(
            multiSwapQuote: MultiSwapQuote(expectedBuyAmount: Decimal(string: "0.00245")!),
            tokenIn: zec,
            tokenOut: btc,
            amountIn: 5,
            slippage: 1,
            recipient: nil,
            transactionSettings: nil
        )
        #expect(previewQuote.depositAddress == nil)
        #expect(capturingBuilder.lastDeposit?.isStub == true)
        #expect(capturingBuilder.lastDeposit?.address == "t1StubVaultAddress11111111111111111")

        let commitment = try await okProvider.commit(finalQuote: previewQuote)
        #expect(capturingBuilder.lastDeposit?.isStub == false)
        #expect(capturingBuilder.lastDeposit?.address == "t1RealVaultAddress22222222222222222")
        #expect(capturingBuilder.lastAmountIn == exactAmount)
        #expect(ZcashSendService.exactZatoshi(from: try #require(capturingBuilder.lastAmountIn)) == 499_912_345)
        #expect(commitment.amountIn == exactAmount)
        #expect(commitment.quote.depositAddress == "t1RealVaultAddress22222222222222222")
        #expect(commitment.quote.depositMemo == nil)

        // Missing execution.amount MUST be rejected even when commit.sellAmount is present (no fallback!)
        let missingAmountCases: [USwapMultiSwapApi.Execution] = [
            .transfer(chain: "ZEC", depositAddress: "t1RealVaultAddress22222222222222222", amount: nil, attachment: nil, unsignedTx: nil),
            // Exceeds user-authorized amountIn (5.00000001 > 5)
            .transfer(chain: "ZEC", depositAddress: "t1RealVaultAddress22222222222222222", amount: Decimal(string: "5.00000001")!, attachment: nil, unsignedTx: nil),
            // Non-positive
            .transfer(chain: "ZEC", depositAddress: "t1RealVaultAddress22222222222222222", amount: 0, attachment: nil, unsignedTx: nil),
            .transfer(chain: "ZEC", depositAddress: "t1RealVaultAddress22222222222222222", amount: -1, attachment: nil, unsignedTx: nil),
            // Sub-zatoshi precision (> 8 fractional digits) that would silently round
            .transfer(chain: "ZEC", depositAddress: "t1RealVaultAddress22222222222222222", amount: Decimal(string: "4.999123451")!, attachment: nil, unsignedTx: nil),
            // Non-nil attachments of any kind MUST be rejected
            .transfer(chain: "ZEC", depositAddress: "t1RealVaultAddress22222222222222222", amount: exactAmount, attachment: .text("memo"), unsignedTx: nil),
            .transfer(chain: "ZEC", depositAddress: "t1RealVaultAddress22222222222222222", amount: exactAmount, attachment: .destinationTag("12345"), unsignedTx: nil),
            .transfer(chain: "ZEC", depositAddress: "t1RealVaultAddress22222222222222222", amount: exactAmount, attachment: .unknown(type: "custom", value: "x"), unsignedTx: nil),
            // Empty or whitespace-only depositAddress MUST be rejected
            .transfer(chain: "ZEC", depositAddress: "", amount: exactAmount, attachment: nil, unsignedTx: nil),
            .transfer(chain: "ZEC", depositAddress: "   ", amount: exactAmount, attachment: nil, unsignedTx: nil),
            // Mismatched execution chain
            .transfer(chain: "BTC", depositAddress: "t1RealVaultAddress22222222222222222", amount: exactAmount, attachment: nil, unsignedTx: nil),
        ]

        for badExecution in missingAmountCases {
            let badProvider = USwapMultiSwapProvider(
                subProvider: MemolessCommitStubSubProvider(commitExecution: badExecution, commitSellAmount: exactAmount),
                rateQuoteFactory: USwapRateQuoteFactory(builders: []),
                finalQuoteFactory: USwapFinalQuoteFactory(builders: [CapturingFinalQuoteBuilder()])
            )
            let badPreview = try await badProvider.confirmationQuote(
                multiSwapQuote: MultiSwapQuote(expectedBuyAmount: Decimal(string: "0.00245")!),
                tokenIn: zec,
                tokenOut: btc,
                amountIn: 5,
                slippage: 1,
                recipient: nil,
                transactionSettings: nil
            )
            await #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try await badProvider.commit(finalQuote: badPreview)
            }
        }

        // Any pre-commit execution on THORCHAIN_MEMOLESS preview (even `.transfer`) MUST be rejected
        // so preview stays stub-only and commit can never fall back to previewed unreferenced amountIn
        let disallowedPreviewExecutions: [USwapMultiSwapApi.Execution] = [
            .transfer(chain: "ZEC", depositAddress: "t1RealVaultAddress22222222222222222", amount: exactAmount, attachment: nil, unsignedTx: nil),
            .signedTransaction(chain: "ZEC", transactions: [], approval: nil),
            .thorchainDeposit(
                chain: "ZEC",
                inboundAddress: "t1RealVaultAddress22222222222222222",
                memo: "=:BTC.BTC:bc1qdest",
                delivery: .init(kind: "utxo_op_return", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
            ),
        ]
        for previewExec in disallowedPreviewExecutions {
            let badPreviewProvider = USwapMultiSwapProvider(
                subProvider: MemolessCommitStubSubProvider(
                    previewExecution: previewExec,
                    commitExecution: nil,
                    commitSellAmount: exactAmount
                ),
                rateQuoteFactory: USwapRateQuoteFactory(builders: []),
                finalQuoteFactory: USwapFinalQuoteFactory(builders: [RejectingFinalQuoteBuilder()])
            )
            await #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try await badPreviewProvider.confirmationQuote(
                    multiSwapQuote: MultiSwapQuote(expectedBuyAmount: Decimal(string: "0.00245")!),
                    tokenIn: zec,
                    tokenOut: btc,
                    amountIn: 5,
                    slippage: 1,
                    recipient: nil,
                    transactionSettings: nil
                )
            }
        }

        // Missing execution at commit MUST refuse rather than sending to stubDepositAddress
        let noExecProvider = USwapMultiSwapProvider(
            subProvider: MemolessCommitStubSubProvider(commitExecution: nil, commitSellAmount: exactAmount),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [CapturingFinalQuoteBuilder()])
        )
        let noExecPreview = try await noExecProvider.confirmationQuote(
            multiSwapQuote: MultiSwapQuote(expectedBuyAmount: Decimal(string: "0.00245")!),
            tokenIn: zec,
            tokenOut: btc,
            amountIn: 5,
            slippage: 1,
            recipient: nil,
            transactionSettings: nil
        )
        await #expect(throws: USwapMultiSwapProvider.SwapError.noTransactionData) {
            _ = try await noExecProvider.commit(finalQuote: noExecPreview)
        }

        // Malformed non-null `attachment` on transfer commit JSON MUST fail decoding (never silently become nil)
        let malformedAttachmentPayloads = [
            """
            {
              "status": "ok",
              "uuid": "memoless-bad-attach-1",
              "execution": {
                "method": "transfer",
                "chain": "ZEC",
                "depositAddress": "t1RealVaultAddress22222222222222222",
                "amount": "4.99912345",
                "attachment": "raw"
              }
            }
            """,
            """
            {
              "status": "ok",
              "uuid": "memoless-bad-attach-2",
              "execution": {
                "method": "transfer",
                "chain": "ZEC",
                "depositAddress": "t1RealVaultAddress22222222222222222",
                "amount": "4.99912345",
                "attachment": {}
              }
            }
            """,
        ]
        for payload in malformedAttachmentPayloads {
            #expect(throws: (any Error).self) {
                _ = try USwapMultiSwapApi.CommitResponseMapping(JSONString: payload)
            }
        }
    }

    @Test func thorChainMemolessSwapLegsResolveZecAndThorChainExplorerUrls() {
        #expect(SwapLegsBuilder.defaultChainExplorerUrl(chainId: "zcash", hash: "zecTx123") == "https://blockchair.com/zcash/transaction/zecTx123")
        #expect(SwapLegsBuilder.defaultChainExplorerUrl(chainId: "thorchain-1", hash: "thorTx456") == "https://thorchain.net/tx/thorTx456")

        let swap = Swap(
            uid: "memoless-swap",
            txHash: "zecTx123",
            trackingHandle: nil,
            accountId: "account",
            providerId: USwapProviderInfo.thorChainMemoless.id,
            status: .completed,
            tokenIn: Self.token(.zcash, code: "ZEC"),
            tokenOut: Self.token(.bitcoin, code: "BTC"),
            amountIn: Decimal(string: "4.99912345")!,
            amountOut: Decimal(string: "0.00245")!,
            recipient: nil,
            toAddress: "bc1qdest",
            depositAddress: "t1RealVaultAddress22222222222222222",
            providerSwapId: "memoless-order-1",
            sourceAddress: nil,
            refundAddress: "t1RefundAddress11111111111111111111",
            date: Date(),
            fromAsset: "ZEC.ZEC",
            toAsset: "BTC.BTC",
            legs: [
                Swap.Leg(status: .completed, type: USwapMultiSwapProvider.legTypeNativeSend, chainId: "zcash", txHash: "zecTx123", fromAsset: "ZEC.ZEC", toAsset: "ZEC.ZEC"),
                Swap.Leg(status: .completed, type: USwapMultiSwapProvider.legTypeSwap, chainId: "thorchain-1", txHash: "thorTx456", fromAsset: "ZEC.ZEC", toAsset: "BTC.BTC"),
                Swap.Leg(status: .completed, type: USwapMultiSwapProvider.legTypeNativeSend, chainId: "bitcoin", txHash: "btcTx789", fromAsset: "BTC.BTC", toAsset: "BTC.BTC"),
            ]
        )

        let legs = SwapLegsBuilder().legs(swap: swap)
        #expect(legs.map(\.url) == [
            "https://blockchair.com/zcash/transaction/zecTx123",
            "https://thorchain.net/tx/thorTx456",
            "https://blockchair.com/bitcoin/transaction/btcTx789",
        ])
    }
}

// Serialized SwapProviderFactory checks for active 14-provider catalog and retired Unstoppable names.
extension SwapProviderFactoryTests {
    @Test func activeCatalogMatchesThorChainAggregatorV3AndRetiresRemovedProviders() {
        SwapProviderFactory.register([SwapProviderResolver.self])
        defer { SwapProviderFactory.reset() }

        let activeIds = [
            "THORCHAIN", "THORCHAIN_MEMOLESS", "MAYACHAIN", "NEAR", "LIFI", "CIRCLE", "JUPITER", "ONEINCH",
            "BARTER", "UNISWAP", "PANCAKESWAP_API", "STELLAR_DEX", "AXELAR_ITS", "HOUDINI_PRIVATE",
        ]
        for id in activeIds {
            #expect(SwapProviderResolver.providerInfo(id: id) != nil)
        }

        let removedIds = [
            "NEAR_CONFIDENTIAL", "QUICKEX", "LETSEXCHANGE", "STEALTHEX", "SWAPUZ", "EXOLIX",
            "CCE", "SOROSWAP", "AQUARIUS", "STELLARBROKER", "PEGASUS", "LIZEX", "BITANIA",
            "XSWAP",
        ]
        for id in removedIds {
            #expect(SwapProviderResolver.providerInfo(id: id) == nil)
            // Retired names stay readable for historical SwapRecord rows
            #expect(SwapProviderFactory.providerName(id: id) != nil)
        }
    }
}

extension ThorChainAggregatorV3Tests {
    private static func token(_ blockchainType: BlockchainType, code: String) -> Token {
        Token(
            coin: Coin(uid: blockchainType.uid, name: code, code: code),
            blockchain: Blockchain(type: blockchainType, name: code, explorerUrl: nil),
            type: .native,
            decimals: 8
        )
    }

    private final class CapturingFinalQuoteBuilder: USwapFinalQuoteBuilder {
        var lastAmountIn: Decimal?
        var lastDeposit: USwapFinalQuoteFactory.Input.Deposit?

        func supports(input _: USwapFinalQuoteFactory.Input) -> Bool { true }

        func build(input: USwapFinalQuoteFactory.Input) async throws -> SwapFinalQuote {
            lastAmountIn = input.amountIn
            lastDeposit = input.deposit
            return SwapFinalQuote(
                expectedBuyAmount: input.response.expectedBuyAmount,
                slippage: input.slippage,
                recipient: input.recipient,
                transactionError: nil,
                toAddress: input.destinationAddress,
                providerSwapId: input.providerSwapId
            )
        }
    }

    private struct MemolessCommitStubSubProvider: USwapSubProvider {
        var previewExecution: USwapMultiSwapApi.Execution? = nil
        let commitExecution: USwapMultiSwapApi.Execution?
        let commitSellAmount: Decimal?

        var info: USwapProviderInfo { .thorChainMemoless }
        var syncPublisher: AnyPublisher<Void, Never>? { nil }
        func slippageSupported(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
        func supports(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
        func rate(input _: USwapRateInput) async throws -> USwapRateResult { throw USwapMultiSwapProvider.SwapError.noRoutes }

        func preview(input _: USwapPreviewInput) async throws -> USwapPreviewResult {
            let response = USwapMultiSwapApi.SwapResponse(
                expectedBuyAmount: Decimal(string: "0.00245")!,
                minBuyAmount: Decimal(string: "0.0024")!,
                buyAsset: "BTC.BTC",
                estimatedTime: 60,
                execution: previewExecution,
                uuid: nil,
                approvalSpender: nil,
                previewToken: "memoless-preview-token",
                stubDepositAddress: "t1StubVaultAddress11111111111111111"
            )
            return USwapPreviewResult(
                response: response,
                refundAddress: "t1RefundAddress11111111111111111111",
                destinationAddress: "bc1qdest"
            )
        }

        func commit(previewToken _: String) async throws -> USwapMultiSwapApi.CommitResponse {
            USwapMultiSwapApi.CommitResponse(
                status: "ok",
                uuid: "memoless-committed-uuid",
                sellAmount: commitSellAmount,
                expectedBuyAmount: Decimal(string: "0.00245")!,
                minBuyAmount: Decimal(string: "0.0024")!,
                expiresAt: nil,
                replayed: false,
                execution: commitExecution
            )
        }

        func reportSigned(uuid _: String, inboundTxHash _: String) async throws {}
        func validateTrustedProvider(tokenIn _: Token, amountIn _: Decimal) async throws -> Bool? { nil }
        func track(swap: Swap) async throws -> Swap { swap }
    }

    private struct TransferCommitStubSubProvider: USwapSubProvider {
        let committedExecutionAmount: Decimal

        var info: USwapProviderInfo { .houdiniPrivate }
        var syncPublisher: AnyPublisher<Void, Never>? { nil }
        func slippageSupported(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
        func supports(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
        func rate(input _: USwapRateInput) async throws -> USwapRateResult { throw USwapMultiSwapProvider.SwapError.noRoutes }

        func preview(input _: USwapPreviewInput) async throws -> USwapPreviewResult {
            let response = USwapMultiSwapApi.SwapResponse(
                expectedBuyAmount: 10,
                minBuyAmount: 9,
                buyAsset: "ETH.ETH",
                estimatedTime: 60,
                execution: nil,
                uuid: nil,
                approvalSpender: nil,
                previewToken: "preview-token",
                stubDepositAddress: "bc1qstub"
            )
            return USwapPreviewResult(response: response, refundAddress: "bc1qrefund", destinationAddress: "0xdest")
        }

        func commit(previewToken _: String) async throws -> USwapMultiSwapApi.CommitResponse {
            USwapMultiSwapApi.CommitResponse(
                status: "ok",
                uuid: "committed-uuid",
                sellAmount: committedExecutionAmount,
                expectedBuyAmount: 10,
                minBuyAmount: 9,
                expiresAt: nil,
                replayed: false,
                execution: .transfer(
                    chain: "BTC",
                    depositAddress: "bc1qdeposit",
                    amount: committedExecutionAmount,
                    attachment: nil,
                    unsignedTx: nil
                )
            )
        }

        func reportSigned(uuid _: String, inboundTxHash _: String) async throws {}
        func validateTrustedProvider(tokenIn _: Token, amountIn _: Decimal) async throws -> Bool? { nil }
        func track(swap: Swap) async throws -> Swap { swap }
    }

    private struct BatchStubSubProvider: USwapSubProvider {
        let info: USwapProviderInfo
        let key: USwapBatchRateKey
        let api: USwapMultiSwapApi

        var syncPublisher: AnyPublisher<Void, Never>? { nil }
        var batchApi: USwapMultiSwapApi? { api }
        func batchRateKey(tokenIn _: Token, tokenOut _: Token) -> USwapBatchRateKey? { key }
        func slippageSupported(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
        func supports(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
        func rate(input _: USwapRateInput) async throws -> USwapRateResult { throw USwapMultiSwapProvider.SwapError.noRoutes }
        func preview(input _: USwapPreviewInput) async throws -> USwapPreviewResult { throw USwapMultiSwapProvider.SwapError.noRoutes }
        func commit(previewToken _: String) async throws -> USwapMultiSwapApi.CommitResponse { throw USwapMultiSwapProvider.SwapError.noRoutes }
        func reportSigned(uuid _: String, inboundTxHash _: String) async throws {}
        func validateTrustedProvider(tokenIn _: Token, amountIn _: Decimal) async throws -> Bool? { nil }
        func track(swap: Swap) async throws -> Swap { swap }
    }

    private struct StandaloneStubProvider: IMultiSwapProvider {
        let id: String
        var name: String { id }
        var type: SwapProviderType? { .excellent }
        var icon: String { "thorchain" }
        func supports(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
        func quote(tokenIn _: Token, tokenOut _: Token, amountIn _: Decimal) async throws -> MultiSwapQuote { fatalError() }
        func confirmationQuote(multiSwapQuote _: MultiSwapQuote, tokenIn _: Token, tokenOut _: Token, amountIn _: Decimal, slippage _: Decimal, recipient _: String?, transactionSettings _: TransactionSettings?) async throws -> SwapFinalQuote { fatalError() }
        func preSwapView(step _: MultiSwapPreSwapStep, tokenIn _: Token, tokenOut _: Token, amount _: Decimal, isPresented _: Binding<Bool>, onSuccess _: @escaping () -> Void) -> AnyView { AnyView(EmptyView()) }
        func track(swap: Swap) async throws -> Swap { swap }
    }

    private struct ThorChainPreviewStubSubProvider: USwapSubProvider {
        let execution: USwapMultiSwapApi.Execution
        let destinationAddress: String
        let addressRules: USwapMultiSwapApi.AddressRules?

        var info: USwapProviderInfo { .thorChain }
        var syncPublisher: AnyPublisher<Void, Never>? { nil }
        func slippageSupported(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
        func supports(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
        func rate(input _: USwapRateInput) async throws -> USwapRateResult { throw USwapMultiSwapProvider.SwapError.noRoutes }

        func preview(input _: USwapPreviewInput) async throws -> USwapPreviewResult {
            let response = USwapMultiSwapApi.SwapResponse(
                expectedBuyAmount: 1,
                minBuyAmount: Decimal(string: "0.95"),
                buyAsset: "ZEC.ZEC",
                estimatedTime: 60,
                execution: execution,
                uuid: nil,
                approvalSpender: nil,
                previewToken: "preview-token",
                addressRules: addressRules
            )
            return USwapPreviewResult(response: response, refundAddress: nil, destinationAddress: destinationAddress)
        }

        func commit(previewToken _: String) async throws -> USwapMultiSwapApi.CommitResponse {
            USwapMultiSwapApi.CommitResponse(status: "ok", uuid: "uuid", sellAmount: nil, expectedBuyAmount: nil, minBuyAmount: nil, expiresAt: nil, replayed: false, execution: nil)
        }

        func reportSigned(uuid _: String, inboundTxHash _: String) async throws {}
        func validateTrustedProvider(tokenIn _: Token, amountIn _: Decimal) async throws -> Bool? { nil }
        func track(swap: Swap) async throws -> Swap { swap }
    }

    private struct RejectingFinalQuoteBuilder: USwapFinalQuoteBuilder {
        enum UnexpectedCall: Error { case called }
        func supports(input _: USwapFinalQuoteFactory.Input) -> Bool { true }
        func build(input _: USwapFinalQuoteFactory.Input) async throws -> SwapFinalQuote {
            Issue.record("Builder must not execute when memo or ZEC destination validation fails")
            throw UnexpectedCall.called
        }
    }

    private final class StaticAssetDefaultSubProvider: DefaultUSwapSubProvider {
        private let assets: [String: String]

        init(
            info: USwapProviderInfo,
            api: USwapMultiSwapApi,
            assets: [String: String],
            supportsSourceToken: @escaping (Token) -> Bool = { _ in true }
        ) {
            self.assets = assets
            super.init(
                info: info,
                api: api,
                assetRepository: nil,
                commitRequestBuilder: USwapCommitRequestBuilder(providerId: info.id),
                tracker: USwapTracker(api: api, shouldSimulateFailure: { false }),
                supportsSourceToken: supportsSourceToken
            )
        }

        override func asset(token: Token) -> String? {
            assets[token.tokenQuery.id.lowercased()]
        }
    }

    private static func encodeDepositWithExpiry(
        vault: String,
        asset: String,
        amount: BigUInt,
        memo: String,
        selector: String = "44bc937b"
    ) -> Data {
        func padWord(_ hex: String) -> String {
            let trimmed = hex.hasPrefix("0x") || hex.hasPrefix("0X") ? String(hex.dropFirst(2)) : hex
            return String(repeating: "0", count: max(0, 64 - trimmed.count)) + trimmed.lowercased()
        }

        let memoBytes = Array(memo.utf8)
        let paddedByteLen = ((memoBytes.count + 31) / 32) * 32
        let memoHex = memoBytes.map { String(format: "%02x", $0) }.joined()
            + String(repeating: "00", count: max(0, paddedByteLen - memoBytes.count))

        let fullHex = selector
            + padWord(vault)
            + padWord(asset)
            + padWord(String(amount, radix: 16))
            + padWord(String(5 * 32, radix: 16))
            + padWord(String(1_792_135_482, radix: 16))
            + padWord(String(memoBytes.count, radix: 16))
            + memoHex

        return Self.hexData(fullHex)
    }

    private static func replacingWord(in data: Data, wordIndex: Int, hexWord: String) -> Data {
        var bytes = [UInt8](data)
        let replacement = [UInt8](Self.hexData(hexWord))
        let start = 4 + wordIndex * 32
        bytes.replaceSubrange(start ..< (start + 32), with: replacement)
        return Data(bytes)
    }

    private static func hexData(_ hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            let byte = UInt8(hex[index ..< next], radix: 16)!
            data.append(byte)
            index = next
        }
        return data
    }
}
