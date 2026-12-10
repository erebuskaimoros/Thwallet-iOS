import Foundation

public final class USwapTracker {
    private let api: USwapMultiSwapApi
    private let shouldSimulateFailure: () -> Bool
    private let trackApiRequest: (USwapMultiSwapApi.TrackRequest) async throws -> USwapMultiSwapApi.TrackResponse
    private let legacyThorNodeTrack: (Swap, String?, String?) async -> Swap

    public init(api: USwapMultiSwapApi, shouldSimulateFailure: @escaping () -> Bool) {
        self.api = api
        self.shouldSimulateFailure = shouldSimulateFailure
        trackApiRequest = { request in
            try await api.track(request)
        }
        legacyThorNodeTrack = { swap, expectedFromAsset, expectedToAsset in
            await ThorNodeSwapTracker.track(
                swap: swap,
                baseUrl: ThorChainMultiSwapProvider.defaultBaseUrl,
                networkManager: api.networkManager,
                expectedFromAsset: expectedFromAsset,
                expectedToAsset: expectedToAsset
            )
        }
    }

    internal init(
        api: USwapMultiSwapApi,
        shouldSimulateFailure: @escaping () -> Bool,
        trackApiRequest: @escaping (USwapMultiSwapApi.TrackRequest) async throws -> USwapMultiSwapApi.TrackResponse,
        legacyThorNodeTrack: @escaping (Swap, String?, String?) async -> Swap
    ) {
        self.api = api
        self.shouldSimulateFailure = shouldSimulateFailure
        self.trackApiRequest = trackApiRequest
        self.legacyThorNodeTrack = legacyThorNodeTrack
    }

    /// Legacy direct THORNode swaps share `providerId == "THORCHAIN"` with aggregator-routed swaps,
    /// but carry no aggregator order id (`providerSwapId == nil`). Fall back to direct THORNode
    /// `GET /thorchain/tx/status/{hash}` for those records while aggregator swaps (`providerSwapId != nil`)
    /// track via `POST /v3/track { uuid, inboundTxHash? }`.
    static func usesLegacyThorNodeTracker(swap: Swap) -> Bool {
        guard swap.providerId == USwapProviderInfo.thorChain.id,
              swap.operation != .splitSwap
        else {
            return false
        }

        let providerSwapId = swap.providerSwapId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return providerSwapId == nil || providerSwapId?.isEmpty == true
    }

    public func track(
        swap: Swap,
        request: USwapMultiSwapApi.TrackRequest
    ) async throws -> Swap {
        try await track(
            swap: swap,
            request: request,
            expectedFromAsset: swap.fromAsset,
            expectedToAsset: swap.toAsset
        )
    }

    internal func track(
        swap: Swap,
        request: USwapMultiSwapApi.TrackRequest,
        expectedFromAsset: String?,
        expectedToAsset: String?
    ) async throws -> Swap {
        if Self.usesLegacyThorNodeTracker(swap: swap) {
            return await legacyThorNodeTrack(swap, expectedFromAsset, expectedToAsset)
        }

        // TC Aggregator v3 /v3/track enforces a strict schema: ONLY `{ uuid, inboundTxHash? }`
        // (and `/v3/split/track`: `{ splitUuid, inboundTxHash? }`). Any extra field returns 400,
        // so never inject debug flags or extra parameters into the wire body.
        let response = try await trackApiRequest(request)

        var swap = swap
        swap.status = Swap.Status(rawValue: response.status) ?? .unknown
        // The v3 pre-observation body (`signed` / `not_started` / `committing`) carries no assets; keep the saved ones.
        if let fromAsset = response.fromAsset {
            swap.fromAsset = fromAsset
        }
        if let toAsset = response.toAsset {
            swap.toAsset = toAsset
        }
        swap.pauseReason = swap.status == .actionRequired ? response.pauseReason : nil
        swap.legs = response.legs.map(Self.leg)
        if let outputs = response.outputs {
            swap.outputs = outputs.map { output in
                Swap.Output(
                    index: output.index,
                    status: Swap.Status(rawValue: output.status) ?? .unknown,
                    toAddress: output.toAddress,
                    fromAmount: output.fromAmount,
                    toAmount: output.toAmount,
                    legs: output.legs.map(Self.leg)
                )
            }
        }

        if swap.status == .completed, let toAmount = response.toAmount {
            swap.amountOut = toAmount
        }

        if shouldSimulateFailure() {
            swap.status = .actionRequired
            swap.pauseReason = Swap.PauseReason.aml.rawValue
        }

        return swap
    }

    private static func leg(_ leg: USwapMultiSwapApi.TrackResponse.Leg) -> Swap.Leg {
        Swap.Leg(
            status: Swap.Status(rawValue: leg.status) ?? .unknown,
            type: leg.type,
            chainId: leg.chainId,
            txHash: leg.txHash,
            fromAsset: leg.fromAsset,
            toAsset: leg.toAsset,
            isRefund: leg.isRefund,
            pauseReason: leg.pauseReason
        )
    }
}
