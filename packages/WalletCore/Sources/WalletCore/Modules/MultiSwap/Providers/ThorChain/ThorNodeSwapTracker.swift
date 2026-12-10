import Foundation
import HsToolKit
import MarketKit
import ObjectMapper

/// Direct THORNode swap tracker using `GET {thorNodeBaseUrl}/tx/status/{hash}`.
/// Replaces the removed Unstoppable `/v3/track/thorchain` endpoint for native direct THORChain swaps
/// (records with `providerSwapId == nil`). Matches Android's deterministic tracking state machine.
enum ThorNodeSwapTracker {
    static let blankTxId = "0000000000000000000000000000000000000000000000000000000000000000"
    private static let thorChainBaseUnitDivisor = Decimal(100_000_000)

    private static let evmThorChains: Set<String> = [
        "ETH", "BSC", "AVAX", "ARB", "BASE", "POL", "OP", "GNO", "FTM",
    ]

    private static let thorChainToChainId: [String: String] = [
        "BTC": "bitcoin",
        "BCH": "bitcoincash",
        "LTC": "litecoin",
        "DOGE": "dogecoin",
        "DASH": "dash",
        "ZEC": "zcash",
        "ETH": "1",
        "BSC": "56",
        "AVAX": "43114",
        "ARB": "42161",
        "BASE": "8453",
        "POL": "137",
        "OP": "10",
        "GNO": "100",
        "FTM": "250",
        "THOR": "thorchain-1",
        "MAYA": "mayachain-mainnet-v1",
        "SOL": "solana",
        "XRP": "ripple",
        "TRON": "728126428",
        "XLM": "stellar",
        "NEAR": "near",
        "TON": "ton",
    ]

    /// Normalizes a transaction hash before querying THORNode `/tx/status/{hash}`:
    /// 1. Trim whitespace/newlines.
    /// 2. Strip leading `0x` / `0X` (Bifrost strips `0x`; sending `0x` causes a silent 200 miss!).
    /// 3. Uppercase 64-char hex (and Cosmos indexed `<64hex>-<idx>`); preserve base58 Solana case verbatim.
    static func normalizeTxHash(_ hash: String) -> String {
        var trimmed = hash.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            trimmed = String(trimmed.dropFirst(2))
        }

        if isHexTxId(trimmed) {
            return trimmed.uppercased()
        }

        return trimmed
    }

    private static func isHexTxId(_ value: String) -> Bool {
        let parts = value.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let head = parts[0]
        guard head.count == 64, head.utf8.allSatisfy(isAsciiHexDigit) else {
            return false
        }
        if parts.count == 2 {
            let tail = parts[1]
            return !tail.isEmpty && tail.utf8.allSatisfy { (48 ... 57).contains($0) }
        }
        return true
    }

    private static func isAsciiHexDigit(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 70).contains(byte) || (97 ... 102).contains(byte)
    }

    static func normalizeAddress(_ address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("bitcoincash:") {
            return String(lower.dropFirst("bitcoincash:".count))
        }
        return lower
    }

    static func isRefundOutTx(_ tx: TxStatusResponse.Tx) -> Bool {
        tx.memo?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("REFUND") == true
    }

    static func isUserPayoutOutTx(
        _ tx: TxStatusResponse.Tx,
        expectedToAddress: String?,
        expectedToAsset: String?
    ) -> Bool {
        guard !isRefundOutTx(tx) else {
            return false
        }

        if let expectedToAddress = nonEmpty(expectedToAddress) {
            guard let actualTo = nonEmpty(tx.toAddress),
                  normalizeAddress(actualTo) == normalizeAddress(expectedToAddress)
            else {
                return false
            }
        }

        if let expectedToAsset = nonEmpty(expectedToAsset) {
            return tx.coins.contains { $0.asset.caseInsensitiveCompare(expectedToAsset) == .orderedSame }
        }

        return !tx.coins.isEmpty
    }

    static func track(
        swap: Swap,
        baseUrl: String,
        networkManager: NetworkManager,
        expectedFromAsset: String?,
        expectedToAsset: String?
    ) async -> Swap {
        guard let rawHash = nonEmpty(swap.txHash) else {
            return swap
        }

        let normalizedHash = normalizeTxHash(rawHash)
        guard !normalizedHash.isEmpty else {
            return swap
        }

        let trimmedBase = baseUrl.hasSuffix("/") ? String(baseUrl.dropLast()) : baseUrl
        let url = "\(trimmedBase)/tx/status/\(normalizedHash)"

        do {
            let response: TxStatusResponse = try await networkManager.fetch(url: url)
            return apply(
                response: response,
                to: swap,
                normalizedInboundHash: normalizedHash,
                expectedFromAsset: expectedFromAsset,
                expectedToAsset: expectedToAsset
            )
        } catch {
            // Transient 5xx / 429 / network errors AND 400 (malformed hash) must leave persisted status unchanged.
            print("[ThorNodeSwapTracker] track failed for \(normalizedHash): \(error)")
            return swap
        }
    }

    static func apply(
        response: TxStatusResponse,
        to swap: Swap,
        normalizedInboundHash: String,
        expectedFromAsset: String?,
        expectedToAsset: String?
    ) -> Swap {
        let stages = response.stages
        let toAddress = nonEmpty(swap.toAddress)
        let targetAsset = nonEmpty(expectedToAsset) ?? nonEmpty(swap.toAsset)

        let userOutTxs = response.outTxs.filter {
            isUserPayoutOutTx($0, expectedToAddress: toAddress, expectedToAsset: targetAsset)
        }
        let refundOutTxs = response.outTxs.filter(isRefundOutTx)
        let hasPlannedRefund = response.plannedOutTxs.contains { $0.refund }
        let hasPlannedUserPayout = response.plannedOutTxs.contains { planned in
            guard !planned.refund else { return false }
            if let toAddress {
                return normalizeAddress(planned.toAddress) == normalizeAddress(toAddress)
            }
            return true
        }

        let inboundFinalised = stages.inboundObserved.completed
            && stages.inboundFinalised?.completed == true
            && stages.inboundConfirmationCounted?.completed != false

        // Step B: Evaluate strictly top-to-bottom.
        let newStatus: Swap.Status
        if !inboundFinalised {
            newStatus = (!stages.inboundObserved.completed && nonEmpty(swap.txHash) != nil) ? .signed : .notStarted
        } else if stages.swapStatus?.pending == true || stages.swapFinalised?.completed == false {
            newStatus = .swapping
        } else if let outboundSigned = stages.outboundSigned, !outboundSigned.completed {
            newStatus = .swapping
        } else {
            // Outbound settled (`outbound_signed == nil || outbound_signed.completed == true`)
            if !userOutTxs.isEmpty {
                newStatus = .completed
            } else if !hasPlannedUserPayout && (!refundOutTxs.isEmpty || hasPlannedRefund) {
                newStatus = .refunded
            } else if !response.plannedOutTxs.isEmpty && response.outTxs.isEmpty {
                newStatus = .swapping
            } else if response.plannedOutTxs.isEmpty && response.outTxs.isEmpty {
                newStatus = .failed
            } else if stages.outboundSigned?.completed == true && response.outTxs.contains(where: { !isRefundOutTx($0) }) {
                newStatus = .completed
            } else {
                newStatus = swap.status
            }
        }

        var updated = swap
        updated.status = newStatus
        updated.pauseReason = nil

        let resolvedFromAsset = response.tx?.coins.first?.asset ?? nonEmpty(expectedFromAsset) ?? swap.fromAsset
        let resolvedToAsset = firstMatchingAsset(in: userOutTxs, expectedToAsset: targetAsset)
            ?? response.plannedOutTxs.first(where: { !$0.refund })?.coin.asset
            ?? targetAsset

        if let resolvedFromAsset {
            updated.fromAsset = resolvedFromAsset
        }
        if let resolvedToAsset {
            updated.toAsset = resolvedToAsset
        }

        // Amount out: ONLY on `.completed` from `userOutTxs` (never sum refundOutTxs), ALWAYS / 1e8.
        if newStatus == .completed {
            let totalOut = summedAmountOut(in: userOutTxs, expectedToAsset: targetAsset)
            if totalOut > 0 {
                updated.amountOut = totalOut
            }
        }

        updated.legs = buildLegs(
            response: response,
            swap: updated,
            normalizedInboundHash: normalizedInboundHash,
            inboundFinalised: inboundFinalised,
            status: newStatus,
            userOutTxs: userOutTxs,
            refundOutTxs: refundOutTxs,
            fromAsset: resolvedFromAsset ?? swap.tokenIn.coin.code,
            toAsset: resolvedToAsset ?? swap.tokenOut.coin.code
        )

        return updated
    }

    private static func firstMatchingAsset(in txs: [TxStatusResponse.Tx], expectedToAsset: String?) -> String? {
        for tx in txs {
            if let expectedToAsset {
                if let match = tx.coins.first(where: { $0.asset.caseInsensitiveCompare(expectedToAsset) == .orderedSame }) {
                    return match.asset
                }
            } else if let first = tx.coins.first {
                return first.asset
            }
        }
        return nil
    }

    static func summedAmountOut(in userOutTxs: [TxStatusResponse.Tx], expectedToAsset: String?) -> Decimal {
        var sumBaseUnits: Decimal = 0

        for tx in userOutTxs {
            for coin in tx.coins {
                if let expectedToAsset,
                   coin.asset.caseInsensitiveCompare(expectedToAsset) != .orderedSame
                {
                    continue
                }
                if let rawAmount = Decimal(string: coin.amount), rawAmount > 0 {
                    sumBaseUnits += rawAmount
                }
            }
        }

        return sumBaseUnits / thorChainBaseUnitDivisor
    }

    static func sanitizedOutboundHash(_ txId: String?, chain: String?) -> String {
        guard let trimmed = nonEmpty(txId),
              trimmed.caseInsensitiveCompare(blankTxId) != .orderedSame
        else {
            return ""
        }

        if let chain, evmThorChains.contains(chain.uppercased()), !trimmed.lowercased().hasPrefix("0x") {
            return "0x" + trimmed.lowercased()
        }

        return trimmed
    }

    private static func chainId(for thorChain: String?, fallbackToken: Token) -> String {
        if let thorChain, let mapped = thorChainToChainId[thorChain.uppercased()] {
            return mapped
        }
        return USwapAssetRepository.blockchainTypeMap.first(where: { $0.value == fallbackToken.blockchainType })?.key
            ?? fallbackToken.blockchainType.uid
    }

    private static func buildLegs(
        response: TxStatusResponse,
        swap: Swap,
        normalizedInboundHash: String,
        inboundFinalised: Bool,
        status: Swap.Status,
        userOutTxs: [TxStatusResponse.Tx],
        refundOutTxs: [TxStatusResponse.Tx],
        fromAsset: String,
        toAsset: String
    ) -> [Swap.Leg] {
        var legs = [Swap.Leg]()

        // 1. Deposit leg
        let depositChainId = chainId(for: response.tx?.chain, fallbackToken: swap.tokenIn)
        let depositHash = nonEmpty(swap.txHash) ?? sanitizedOutboundHash(response.tx?.id, chain: response.tx?.chain)
        legs.append(
            Swap.Leg(
                status: inboundFinalised ? .completed : .pending,
                type: USwapMultiSwapProvider.legTypeNativeSend,
                chainId: depositChainId,
                txHash: depositHash,
                fromAsset: fromAsset,
                toAsset: fromAsset
            )
        )

        // 2. Swap leg on THORChain
        let swapPending = response.stages.swapStatus?.pending == true || response.stages.swapFinalised?.completed == false
        let swapLegStatus: Swap.Status
        if !inboundFinalised {
            swapLegStatus = .pending
        } else if swapPending {
            swapLegStatus = .swapping
        } else if status == .failed {
            swapLegStatus = .failed
        } else if status == .refunded {
            swapLegStatus = .refunded
        } else {
            swapLegStatus = .completed
        }

        legs.append(
            Swap.Leg(
                status: swapLegStatus,
                type: USwapMultiSwapProvider.legTypeSwap,
                chainId: "thorchain-1",
                txHash: normalizedInboundHash,
                fromAsset: fromAsset,
                toAsset: toAsset
            )
        )

        // 3. Outbound leg(s)
        if !userOutTxs.isEmpty {
            for outTx in userOutTxs {
                let asset = outTx.coins.first?.asset ?? toAsset
                legs.append(
                    Swap.Leg(
                        status: .completed,
                        type: USwapMultiSwapProvider.legTypeNativeSend,
                        chainId: chainId(for: outTx.chain, fallbackToken: swap.tokenOut),
                        txHash: sanitizedOutboundHash(outTx.id, chain: outTx.chain),
                        fromAsset: asset,
                        toAsset: asset,
                        isRefund: false
                    )
                )
            }
            for refundTx in refundOutTxs {
                let asset = refundTx.coins.first?.asset ?? fromAsset
                legs.append(
                    Swap.Leg(
                        status: .refunded,
                        type: USwapMultiSwapProvider.legTypeNativeSend,
                        chainId: chainId(for: refundTx.chain, fallbackToken: swap.tokenIn),
                        txHash: sanitizedOutboundHash(refundTx.id, chain: refundTx.chain),
                        fromAsset: asset,
                        toAsset: asset,
                        isRefund: true
                    )
                )
            }
        } else if !refundOutTxs.isEmpty {
            for refundTx in refundOutTxs {
                let asset = refundTx.coins.first?.asset ?? fromAsset
                legs.append(
                    Swap.Leg(
                        status: .refunded,
                        type: USwapMultiSwapProvider.legTypeNativeSend,
                        chainId: chainId(for: refundTx.chain, fallbackToken: swap.tokenIn),
                        txHash: sanitizedOutboundHash(refundTx.id, chain: refundTx.chain),
                        fromAsset: asset,
                        toAsset: asset,
                        isRefund: true
                    )
                )
            }
        } else if !response.plannedOutTxs.isEmpty {
            for planned in response.plannedOutTxs {
                let asset = planned.coin.asset
                legs.append(
                    Swap.Leg(
                        status: .pending,
                        type: USwapMultiSwapProvider.legTypeNativeSend,
                        chainId: chainId(for: planned.chain, fallbackToken: planned.refund ? swap.tokenIn : swap.tokenOut),
                        txHash: "",
                        fromAsset: asset,
                        toAsset: asset,
                        isRefund: planned.refund ? true : nil
                    )
                )
            }
        }

        return legs
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

extension ThorNodeSwapTracker {
    struct TxStatusResponse: ImmutableMappable {
        let tx: Tx?
        let plannedOutTxs: [PlannedOutTx]
        let outTxs: [Tx]
        let stages: Stages

        init(tx: Tx?, plannedOutTxs: [PlannedOutTx], outTxs: [Tx], stages: Stages) {
            self.tx = tx
            self.plannedOutTxs = plannedOutTxs
            self.outTxs = outTxs
            self.stages = stages
        }

        init(map: Map) throws {
            tx = try? map.value("tx")
            plannedOutTxs = (try? map.value("planned_out_txs")) ?? []
            outTxs = (try? map.value("out_txs")) ?? []
            stages = try map.value("stages")
        }

        struct Coin: ImmutableMappable {
            let asset: String
            let amount: String
            // Metadata only — NEVER used as divisor (THORNode amounts are always 1e8 base units).
            let decimals: Int?

            init(asset: String, amount: String, decimals: Int? = nil) {
                self.asset = asset
                self.amount = amount
                self.decimals = decimals
            }

            init(map: Map) throws {
                asset = try map.value("asset")
                amount = try map.value("amount")
                decimals = try? map.value("decimals")
            }
        }

        struct Tx: ImmutableMappable {
            let id: String?
            let chain: String?
            let fromAddress: String?
            let toAddress: String?
            let coins: [Coin]
            let memo: String?

            init(id: String?, chain: String?, fromAddress: String? = nil, toAddress: String?, coins: [Coin], memo: String?) {
                self.id = id
                self.chain = chain
                self.fromAddress = fromAddress
                self.toAddress = toAddress
                self.coins = coins
                self.memo = memo
            }

            init(map: Map) throws {
                id = try? map.value("id")
                chain = try? map.value("chain")
                fromAddress = try? map.value("from_address")
                toAddress = try? map.value("to_address")
                coins = (try? map.value("coins")) ?? []
                memo = try? map.value("memo")
            }
        }

        struct PlannedOutTx: ImmutableMappable {
            let chain: String
            let toAddress: String
            let coin: Coin
            let refund: Bool

            init(chain: String, toAddress: String, coin: Coin, refund: Bool) {
                self.chain = chain
                self.toAddress = toAddress
                self.coin = coin
                self.refund = refund
            }

            init(map: Map) throws {
                chain = try map.value("chain")
                toAddress = try map.value("to_address")
                coin = try map.value("coin")
                refund = (try? map.value("refund")) ?? false
            }
        }

        struct Stages: ImmutableMappable {
            let inboundObserved: InboundObserved
            let inboundConfirmationCounted: StageCompleted?
            let inboundFinalised: StageCompleted?
            let swapStatus: SwapStatus?
            let swapFinalised: StageCompleted?
            let outboundDelay: StageCompleted?
            let outboundSigned: OutboundSigned?

            init(
                inboundObserved: InboundObserved,
                inboundConfirmationCounted: StageCompleted? = nil,
                inboundFinalised: StageCompleted? = nil,
                swapStatus: SwapStatus? = nil,
                swapFinalised: StageCompleted? = nil,
                outboundDelay: StageCompleted? = nil,
                outboundSigned: OutboundSigned? = nil
            ) {
                self.inboundObserved = inboundObserved
                self.inboundConfirmationCounted = inboundConfirmationCounted
                self.inboundFinalised = inboundFinalised
                self.swapStatus = swapStatus
                self.swapFinalised = swapFinalised
                self.outboundDelay = outboundDelay
                self.outboundSigned = outboundSigned
            }

            init(map: Map) throws {
                inboundObserved = try map.value("inbound_observed")
                inboundConfirmationCounted = try? map.value("inbound_confirmation_counted")
                inboundFinalised = try? map.value("inbound_finalised")
                swapStatus = try? map.value("swap_status")
                swapFinalised = try? map.value("swap_finalised")
                outboundDelay = try? map.value("outbound_delay")
                outboundSigned = try? map.value("outbound_signed")
            }
        }

        struct InboundObserved: ImmutableMappable {
            let started: Bool?
            let preConfirmationCount: Int64?
            let finalCount: Int64?
            let completed: Bool

            init(started: Bool? = nil, preConfirmationCount: Int64? = nil, finalCount: Int64? = nil, completed: Bool) {
                self.started = started
                self.preConfirmationCount = preConfirmationCount
                self.finalCount = finalCount
                self.completed = completed
            }

            init(map: Map) throws {
                started = try? map.value("started")
                preConfirmationCount = try? map.value("pre_confirmation_count")
                finalCount = try? map.value("final_count")
                completed = try map.value("completed")
            }
        }

        struct StageCompleted: ImmutableMappable {
            let completed: Bool

            init(completed: Bool) {
                self.completed = completed
            }

            init(map: Map) throws {
                completed = try map.value("completed")
            }
        }

        struct SwapStatus: ImmutableMappable {
            let pending: Bool

            init(pending: Bool) {
                self.pending = pending
            }

            init(map: Map) throws {
                pending = try map.value("pending")
            }
        }

        struct OutboundSigned: ImmutableMappable {
            let scheduledOutboundHeight: Int64?
            let blocksSinceScheduled: Int64?
            let completed: Bool

            init(scheduledOutboundHeight: Int64? = nil, blocksSinceScheduled: Int64? = nil, completed: Bool) {
                self.scheduledOutboundHeight = scheduledOutboundHeight
                self.blocksSinceScheduled = blocksSinceScheduled
                self.completed = completed
            }

            init(map: Map) throws {
                scheduledOutboundHeight = try? map.value("scheduled_outbound_height")
                blocksSinceScheduled = try? map.value("blocks_since_scheduled")
                completed = try map.value("completed")
            }
        }
    }
}
