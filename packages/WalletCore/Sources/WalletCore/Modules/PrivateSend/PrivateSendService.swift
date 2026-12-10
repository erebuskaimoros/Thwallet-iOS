import Combine
import Foundation
import HsToolKit
import MarketKit

public final class PrivateSendService {
    private let api: USwapMultiSwapApi
    private let assetRepository: (String) -> USwapAssetRepository
    private let commitRequestBuilder: (String) -> USwapCommitRequestBuilder
    private let tokenManager: PrivateSendTokenManager

    // The token manager is injected, not built here: it is the single source of truth for "can this
    // token be sent privately", and a second instance would mean a second repository dictionary and a
    // second subscription to the same registry.syncPublisher. The confidential provider registry is
    // reached only through it — this service never consults the registry directly.
    public init(
        api: USwapMultiSwapApi,
        tokenManager: PrivateSendTokenManager,
        assetRepository: @escaping (String) -> USwapAssetRepository,
        commitRequestBuilder: @escaping (String) -> USwapCommitRequestBuilder
    ) {
        self.api = api
        self.tokenManager = tokenManager
        self.assetRepository = assetRepository
        self.commitRequestBuilder = commitRequestBuilder
    }

    // Synchronous by contract: called from the pre-send render path, it reads only already-synced
    // caches and must never trigger or await a fetch.
    public func isSupported(token: Token) -> Bool {
        tokenManager.supports(token: token)
    }

    public func supportedProviderIds(token: Token) -> [String] {
        tokenManager.supportedProviderIds(token: token)
    }

    public func sync() {
        tokenManager.sync()
    }

    public var syncPublisher: AnyPublisher<Void, Never> {
        tokenManager.syncPublisher
    }

    // Kept public for testing and for a future price-preview surface. The send flow itself only
    // ever calls `preview(request:)` and `commit(preview:)`. The amount is the exact output the
    // recipient receives.
    public func quote(token: Token, amount: Decimal) async throws -> PrivateSendQuote {
        try await bestRoute(token: token, amount: amount).quote
    }

    // No side effects: prices the route for the confirmation screen (re-run silently every
    // `PrivateSendData.quoteLifetime`). The order is created by `commit(preview:)` when the user
    // slides. Under the synchronous-pre-send decision nothing else ever holds a bare PrivateSendQuote.
    public func preview(request: PrivateSendRequest) async throws -> PrivateSendPreview {
        let token = request.token
        let providerIds = supportedProviderIds(token: token)

        guard !providerIds.isEmpty else {
            throw PrivateSendUnavailableReason.tokenUnsupported
        }

        // /v3/rate exists here only to *choose* a provider for /v3/preview to price against: every
        // economic value below already prefers the preview response and treats the rate quote as a
        // fallback. With a single candidate there is nothing to select between, so the round trip is
        // pure latency on the screen where the user is already waiting. The fan-out is not removed —
        // it runs again the moment a second confidential provider maps this token.
        let sessionId = UUID().uuidString
        var route: Route?

        if providerIds.count > 1 {
            route = try await bestRoute(token: token, amount: request.amount, sessionId: sessionId)
        }

        let providerId = route?.quote.providerId ?? providerIds[0]
        let builder = commitRequestBuilder(providerId)

        // The provider's own identifier for the token, in case two confidential providers name it
        // differently. Without a rate response there is no second source for it, and no identifier at
        // all is exactly what `isSupported(token:)` gates the toggle on, so the reason matches.
        guard let asset = assetRepository(providerId).asset(token: token) ?? route?.asset else {
            throw PrivateSendUnavailableReason.tokenUnsupported
        }

        guard let refundAddress = try await builder.refundAddress(token: token), !refundAddress.isEmpty else {
            // Omitting it forfeits the buffer refund, which lands on the success path too.
            throw PrivateSendError.missingRefundAddress
        }

        let swapRequest = USwapMultiSwapApi.SwapRequest(
            sellAsset: asset,
            buyAsset: asset,
            // The same exact-output AmountSpec the quote used: re-sending sellAmount would silently
            // change the contract from "deliver exactly X" to "spend exactly Y".
            amount: .buy(request.amount),
            slippage: MultiSwapSlippage.default,
            chainId: builder.chainId(token: token),
            providerId: providerId,
            destinationAddress: request.recipient,
            // Omitted deliberately: optional for transfer providers, and handing the provider the
            // sender's address defeats the point of a private send.
            sourceAddress: nil,
            refundAddress: refundAddress,
            sessionId: sessionId
            // No `networkFee`: the deposit is a plain transfer built and priced locally.
        )

        let response: USwapMultiSwapApi.SwapResponse

        do {
            response = try await api.preview(swapRequest)
        } catch {
            // Wrapped exactly like the `/v3/rate` call in `bestRoute`: a raw NetworkManager
            // .ResponseError carries the pretty-printed server response body in its
            // `errorDescription`, and this error is rendered verbatim on the confirmation screen.
            // Only authored reasons may leave this method. `reason(networkError:)` reads the
            // structured provider-error fields out of the failure body, so a below-minimum amount
            // still names the floor even when no /v3/rate call was made.
            throw Self.reason(networkError: error)
        }

        guard let previewToken = response.previewToken, !previewToken.isEmpty else {
            throw PrivateSendError.missingPreviewToken
        }

        // The inner send is estimated against the stub so the confirmation screen shows a network
        // fee. A provider that already names the deposit account at preview is estimated against
        // that instead; with neither there is nothing to show and nothing to send.
        guard let stubDepositAddress = Self.nonEmpty(response.stubDepositAddress) ?? Self.nonEmpty(response.execution?.depositAddress) else {
            throw PrivateSendUnavailableReason.noDepositEstimate
        }

        // Never substituted with the entered amount: in exact-output mode that is the *output*, a
        // structurally different quantity.
        guard let depositAmount = response.sellAmount ?? route?.quote.sellAmount else {
            throw PrivateSendError.missingDepositAmount
        }

        // The floor check below only sees this when the provider states one, so a transfer of nothing
        // is refused on its own terms (Android PrivateSendManager)
        guard depositAmount > 0 else {
            throw PrivateSendError.depositBelowMinimum
        }

        // Nil when /v3/preview omits it and there is no rate quote to fall back on. That is a known,
        // handled state, not a substitutable one: `PrivateSendPreview.privateFee` then over-states the
        // fee from `depositAmount` — shown as an upper bound rather than substituted with a guess.
        let minSellAmount = response.minSellAmount ?? route?.quote.minSellAmount

        // A deposit below the floor is refunded whole and no swap happens.
        if let minSellAmount, depositAmount < minSellAmount {
            throw PrivateSendError.depositBelowMinimum
        }

        // Never falls back to the entered amount: in exact-output mode that is the *output* the user
        // asked for, not a value the provider has agreed to deliver.
        let amountOut = response.expectedBuyAmount > 0 ? response.expectedBuyAmount : (route?.quote.expectedBuyAmount ?? 0)

        guard amountOut > 0 else {
            throw PrivateSendError.invalidAmountOut
        }

        // Exact output: a re-priced amount would silently deliver the recipient something else, so a
        // preview promising anything but the requested amount is never shown (mirrors CrossPay).
        guard amountOut == request.amount else {
            throw PrivateSendError.invalidAmountOut
        }

        let minAmountOut = response.minBuyAmount ?? route?.quote.minBuyAmount

        if route == nil, let minAmountOut, minAmountOut != amountOut {
            // The same contractual check `bestRoute` runs on the rate quote, kept alive on the path
            // that never asks for one. A discrepancy is a provider bug worth a log, not a reason to
            // refuse the preview. The amounts are deliberately not logged: they are live transfer
            // values for an in-flight private send.
            Core.instance?.logError(message: "PrivateSend: minBuyAmount != expectedBuyAmount (provider: \(providerId))", save: false)
        }

        return PrivateSendPreview(
            request: request,
            previewToken: previewToken,
            providerId: providerId,
            depositAmount: depositAmount,
            minSellAmount: minSellAmount,
            amountOut: amountOut,
            minAmountOut: minAmountOut,
            stubDepositAddress: stubDepositAddress,
            refundAddress: refundAddress,
            // Nil is acceptable: PrivateSendData simply omits the "arrives in" row.
            estimatedTime: response.estimatedTime ?? route?.quote.estimatedTime,
            previewedAt: Date(),
            sessionId: sessionId
        )
    }

    // The only call with side effects: creates the order for a previewed route. Every failure is an
    // authored reason the handler toasts before re-previewing; the token is never retried. The
    // deposit address and attachment only exist from here on.
    public func commit(preview: PrivateSendPreview) async throws -> PrivateSendOrder {
        // Never create an order from a cancelled task.
        try Task.checkCancellation()

        let commit: USwapMultiSwapApi.CommitResponse

        do {
            commit = try await api.commit(.init(previewToken: preview.previewToken, sessionId: preview.sessionId))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // `commitError(networkError:)` reads the server's discriminator and the provider refusal
            // out of the failure body; `reason(networkError:)` turns both into an authored reason.
            // The body itself is never interpolated into anything the user sees.
            throw Self.reason(networkError: USwapMultiSwapApi.commitError(networkError: error))
        }

        guard let uuid = commit.uuid, !uuid.isEmpty else {
            throw PrivateSendError.missingUuid
        }

        guard let execution = commit.execution, case let .transfer(chain, depositAddress, amount, attachment, _) = execution else {
            throw PrivateSendError.unsupportedExecution
        }

        // TC Aggregator v3 `execution.chain` uses chain codes ("ETH", "BTC", "SOL", …), while
        // legacy payloads may send chain IDs ("1", "bitcoin"). Resolve both forms.
        if let executionBlockchainType = USwapAssetRepository.blockchainType(forChain: chain), executionBlockchainType != preview.request.token.blockchainType {
            throw PrivateSendError.chainMismatch
        }

        // Exact output: the server decides what to deposit, and the committed order is a fresh quote,
        // so the commit's figure is the one to transfer. Never the entered amount (the *output*).
        guard let depositAmount = amount ?? commit.sellAmount else {
            throw PrivateSendError.missingDepositAmount
        }

        // Every committed amount present must be positive, not just the one transferred: a commit
        // whose `sellAmount` is zero or below has no valid deposit even if `execution.amount` is set.
        for committedAmount in [amount, commit.sellAmount].compactMap({ $0 }) {
            guard committedAmount > 0 else {
                throw PrivateSendError.depositBelowMinimum
            }
        }

        // The slide authorized the previewed ceiling and nothing above it: an order that wants more
        // is refused like any other failed commit (it expires unfunded) and the screen re-previews.
        guard depositAmount <= preview.depositAmount else {
            throw PrivateSendError.depositAboveQuoted
        }

        // A deposit below the floor is refunded whole and no swap happens.
        if let minSellAmount = preview.minSellAmount, depositAmount < minSellAmount {
            throw PrivateSendError.depositBelowMinimum
        }

        // The effective output is the commit's figure, or the preview's when the commit omits it.
        let amountOut = commit.expectedBuyAmount ?? preview.amountOut

        guard amountOut > 0 else {
            throw PrivateSendError.invalidAmountOut
        }

        // Private send is exact-output: an order delivering anything other than the amount the user
        // asked to send — whether the commit states it or it falls back to the preview's — is
        // rejected as a rate change (a fresh preview follows) rather than proceeding with a
        // different delivery.
        guard amountOut == preview.request.amount else {
            throw PrivateSendUnavailableReason.rateChanged
        }

        return PrivateSendOrder(
            preview: preview,
            depositAmount: depositAmount,
            amountOut: amountOut,
            minAmountOut: commit.minBuyAmount ?? preview.minAmountOut,
            depositAddress: depositAddress,
            attachment: attachment,
            providerSwapId: uuid
        )
    }

    // Reports the broadcast hash to the backend. Best-effort for the caller: /v3/track carries the
    // hash as a fallback.
    public func reportSigned(uuid: String, inboundTxHash: String, sessionId: String? = nil) async throws {
        _ = try await api.signed(.init(uuid: uuid, inboundTxHash: inboundTxHash, sessionId: sessionId))
    }
}

private extension PrivateSendService {
    struct Route {
        let quote: PrivateSendQuote
        let asset: String
    }

    func bestRoute(token: Token, amount: Decimal, sessionId: String? = nil) async throws -> Route {
        let providerIds = supportedProviderIds(token: token)

        guard !providerIds.isEmpty else {
            throw PrivateSendUnavailableReason.tokenUnsupported
        }

        // Same token both sides, so one asset lookup suffices — and naming the confidential
        // providers explicitly is what keeps exact-output providerErrors noise-free, since every
        // non-NEAR provider would otherwise decline to price backwards.
        guard let asset = providerIds.compactMap({ assetRepository($0).asset(token: token) }).first else {
            throw PrivateSendUnavailableReason.tokenUnsupported
        }

        let builder = commitRequestBuilder(providerIds[0])

        let request = USwapMultiSwapApi.RateRequest(
            sellAsset: asset,
            buyAsset: asset,
            amount: .buy(amount),
            slippage: MultiSwapSlippage.default,
            chainId: builder.chainId(token: token),
            providerIds: providerIds,
            sessionId: sessionId
        )

        let result: USwapMultiSwapApi.RateResult

        do {
            result = try await api.rate(request)
        } catch {
            throw Self.reason(networkError: error)
        }

        guard let best = Self.cheapestRoute(quotes: result.quotes, providerIds: providerIds),
              let sellAmount = best.sellAmount
        else {
            // No routes and nothing recognisable in providerErrors still means no route. Only the
            // eligible venues' errors count (plus unattributed server errors with empty providerId).
            let allowedIds = Set(providerIds.map { $0.uppercased() })
            let eligibleErrors = result.providerErrors.filter { $0.providerId.isEmpty || allowedIds.contains($0.providerId.uppercased()) }
            throw Self.reason(providerErrors: eligibleErrors) ?? .noRoute
        }

        if let minBuyAmount = best.minBuyAmount, minBuyAmount != best.expectedBuyAmount {
            // Contractual in exact-output mode; a discrepancy is a provider bug worth a log, not a
            // reason to refuse the route. The amounts themselves are deliberately NOT logged: they
            // are live transfer values for an in-flight private send, and unlinkability is the whole
            // point of the feature.
            Core.instance?.logError(message: "PrivateSend: minBuyAmount != expectedBuyAmount (provider: \(best.providerId))", save: false)
        }

        let quote = PrivateSendQuote(
            providerId: best.providerId.isEmpty ? providerIds[0] : best.providerId,
            sellAmount: sellAmount,
            minSellAmount: best.minSellAmount,
            expectedBuyAmount: best.expectedBuyAmount,
            minBuyAmount: best.minBuyAmount,
            estimatedTime: best.estimatedTime,
            quotedAt: Date()
        )

        return Route(quote: quote, asset: asset)
    }

    static func nonEmpty(_ string: String?) -> String? {
        string.flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension PrivateSendService {
    /// Picks the eligible exact-output route with the lowest `exactOutputCost` (`expectedSellAmount`
    /// when positive, else `sellAmount`), ignoring routes without a positive `sellAmount`.
    static func cheapestRoute(quotes: [USwapMultiSwapApi.RateQuote], providerIds: [String]) -> USwapMultiSwapApi.RateQuote? {
        let allowedIds = Set(providerIds.map { $0.uppercased() })
        return quotes
            .filter { ($0.sellAmount ?? 0) > 0 && ($0.providerId.isEmpty || allowedIds.contains($0.providerId.uppercased())) }
            .min { ($0.exactOutputCost ?? .greatestFiniteMagnitude) < ($1.exactOutputCost ?? .greatestFiniteMagnitude) }
    }

    // The one mapping from provider errors to authored reasons, shared by every surface that produces
    // them: the `providerErrors` array of a /v3/rate envelope and the single error body of a failed
    // /v3/preview or /v3/commit. Returns nil when nothing in the errors is recognisable, so each
    // caller can decide its own fallback (`.noRoute` for an empty rate response, the HTTP status for a failed preview)
    // instead of a second copy of this logic drifting from the first.
    static func reason(providerErrors: [USwapMultiSwapApi.ProviderError]) -> PrivateSendUnavailableReason? {
        if providerErrors.contains(where: { $0.errorCode == USwapMultiSwapApi.addressBlacklistedErrorCode }) {
            return .addressBlacklisted
        }

        let minimumCodes: Set<String> = ["amountOutOfRange", "amountTooSmall"]
        let minimums = providerErrors
            .filter { $0.errorCode.map(minimumCodes.contains) ?? false }
            .compactMap(\.minimumAmount)

        if let minimum = minimums.min() {
            return .belowMinimum(amount: minimum)
        }

        let maximumCodes: Set<String> = ["amountOutOfRange", "amountTooBig"]
        let maximums = providerErrors
            .filter { $0.errorCode.map(maximumCodes.contains) ?? false }
            .compactMap(\.maximumAmount)

        if let maximum = maximums.max() {
            return .aboveMaximum(amount: maximum)
        }

        if providerErrors.contains(where: { $0.errorCode == "providerSuspended" || $0.errorCode == "assetSuspended" }) {
            return .providerSuspended
        }

        if providerErrors.contains(where: { $0.errorCode == "rateExpired" }) {
            return .previewExpired
        }

        let exactOutputDeclined = providerErrors.contains {
            $0.errorCode == "routeNotFound" && ($0.message?.lowercased().contains("exact output") ?? false)
        }

        if exactOutputDeclined {
            return .exactOutputUnsupported
        }

        let routeLevelCodes: Set<String> = ["amountOutOfRange", "amountTooSmall", "amountTooBig", "routeNotFound", "fixedRateUnavailable"]
        let recognised = providerErrors.contains { providerError in providerError.errorCode.map(routeLevelCodes.contains) ?? false }

        return recognised ? .noRoute : nil
    }

    static func reason(networkError: Error) -> PrivateSendUnavailableReason {
        if USwapMultiSwapApi.isAddressBlacklisted(networkError) {
            return .addressBlacklisted
        }

        // A failed /v3/commit: the server's discriminator first (the price moved / the token is stale),
        // then the provider refusal it may carry (same fields as a /v3/rate providerError), then the
        // HTTP status. Anything else is a refusal with no authored reason beyond "could not start".
        if let commitError = networkError as? USwapMultiSwapApi.CommitError {
            switch commitError.status {
            case "rate_changed":
                return .rateChanged
            case "refresh_required":
                return .previewExpired
            default:
                break
            }

            if let providerError = commitError.providerError, let reason = reason(providerErrors: [providerError]) {
                return reason
            }

            return commitError.httpStatus == 503 ? .providerSuspended : .commitRejected
        }

        guard let statusCode = USwapMultiSwapApi.httpStatusCode(from: networkError) else {
            // No HTTP response at all: a transport failure.
            return .networkError(networkError)
        }

        if statusCode == 503 {
            return .providerSuspended
        }

        if statusCode == 409 {
            return .previewExpired
        }

        // Handle 404 { "providerErrors": [...] } from POST /v3/rate as well as single-error preview bodies.
        let rateErrors = USwapMultiSwapApi.rateProviderErrors(json: USwapMultiSwapApi.responseJson(from: networkError))
        if !rateErrors.isEmpty, let reason = reason(providerErrors: rateErrors) {
            return reason
        }

        if let providerError = USwapMultiSwapApi.providerError(networkError: networkError),
           let reason = reason(providerErrors: [providerError])
        {
            return reason
        }

        if statusCode == 404 {
            return .noRoute
        }

        return .networkError(networkError)
    }
}
