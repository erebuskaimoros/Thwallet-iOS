import Foundation
import MarketKit

/// Groups eligible `USwapMultiSwapProvider` instances by `(sellAsset, buyAsset, chainId)` so a
/// single user price query fires ONE batched `POST /v3/rate` per distinct asset-encoding group
/// instead of one request per provider (staying well within TC Aggregator v3's 60 req/min per-IP
/// `/v3/rate` rate limit).
enum USwapRateBatcher {
    struct Batch {
        let key: USwapBatchRateKey
        let providers: [USwapMultiSwapProvider]
        let api: USwapMultiSwapApi
    }

    struct Partition {
        let batches: [Batch]
        let standalone: [IMultiSwapProvider]
    }

    /// Splits `providers` into batched USwap groups (grouped by `(sellAsset, buyAsset, chainId)`
    /// while preserving encounter order — including aggregator-routed `THORCHAIN`) and standalone
    /// non-USwap providers.
    static func partition(
        providers: [IMultiSwapProvider],
        tokenIn: Token,
        tokenOut: Token
    ) -> Partition {
        var batches = [Batch]()
        var batchIndexByKey = [USwapBatchRateKey: Int]()
        var standalone = [IMultiSwapProvider]()

        for provider in providers {
            if let uSwapProvider = provider as? USwapMultiSwapProvider,
               let key = uSwapProvider.batchRateKey(tokenIn: tokenIn, tokenOut: tokenOut),
               let api = uSwapProvider.batchApi
            {
                if let existingIndex = batchIndexByKey[key] {
                    let existing = batches[existingIndex]
                    batches[existingIndex] = Batch(
                        key: existing.key,
                        providers: existing.providers + [uSwapProvider],
                        api: existing.api
                    )
                } else {
                    batchIndexByKey[key] = batches.count
                    batches.append(Batch(key: key, providers: [uSwapProvider], api: api))
                }
            } else {
                standalone.append(provider)
            }
        }

        return Partition(batches: batches, standalone: standalone)
    }

    /// Executes one batched `POST /v3/rate` for `batch` and builds each provider's `MultiSwapQuote`.
    static func execute(
        batch: Batch,
        tokenIn: Token,
        tokenOut: Token,
        amountIn: Decimal,
        sessionId: String?
    ) async -> [MultiSwapViewModel.Quote] {
        // Pre-warm destination address cache (best-effort) so preview/commit reuses the same address.
        for provider in batch.providers {
            await provider.prepareBatchRate(tokenIn: tokenIn, tokenOut: tokenOut)
        }

        let request = USwapMultiSwapApi.RateRequest(
            sellAsset: batch.key.sellAsset,
            buyAsset: batch.key.buyAsset,
            sellAmount: amountIn,
            slippage: MultiSwapSlippage.default,
            chainId: batch.key.chainId,
            providerIds: batch.providers.map(\.id),
            sessionId: sessionId
        )

        let result: USwapMultiSwapApi.RateResult
        do {
            result = try await batch.api.rate(request)
        } catch {
            print("BATCH QUOTE ERROR (\(batch.providers.map(\.id).joined(separator: ","))): \(error)")
            return []
        }

        let providersById = Dictionary(
            batch.providers.map { ($0.id.uppercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // If the backend ever emits multiple routes for the same provider id, keep the best rate.
        var bestByProviderId = [String: USwapMultiSwapApi.RateQuote]()
        for rateQuote in result.quotes {
            let key = rateQuote.providerId.uppercased()
            guard !key.isEmpty, providersById[key] != nil else {
                continue
            }
            if let existing = bestByProviderId[key], existing.expectedBuyAmount >= rateQuote.expectedBuyAmount {
                continue
            }
            bestByProviderId[key] = rateQuote
        }

        return await withTaskGroup(of: MultiSwapViewModel.Quote?.self) { group in
            for (providerKey, rateQuote) in bestByProviderId {
                guard let provider = providersById[providerKey] else { continue }
                group.addTask {
                    do {
                        let built = try await provider.buildQuote(
                            from: rateQuote,
                            tokenIn: tokenIn,
                            tokenOut: tokenOut,
                            amountIn: amountIn,
                            sessionId: sessionId
                        )
                        return MultiSwapViewModel.Quote(provider: provider, quote: built)
                    } catch {
                        print("QUOTE BUILD ERROR: \(provider.id): \(error)")
                        return nil
                    }
                }
            }

            var quotes = [MultiSwapViewModel.Quote]()
            for await quote in group {
                if let quote {
                    quotes.append(quote)
                }
            }
            return quotes
        }
    }
}
