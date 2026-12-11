import Foundation
import MarketKit

struct SwapLegsBuilder {
    typealias Leg = SwapInfoViewModel.Leg

    private let chainExplorerUrl: (String, String) -> String?
    private let blockchainExplorerUrl: (BlockchainType, String) -> String?

    init(
        chainExplorerUrl: @escaping (String, String) -> String? = SwapLegsBuilder.defaultChainExplorerUrl,
        blockchainExplorerUrl: @escaping (BlockchainType, String) -> String? = SwapLegsBuilder.defaultBlockchainExplorerUrl
    ) {
        self.chainExplorerUrl = chainExplorerUrl
        self.blockchainExplorerUrl = blockchainExplorerUrl
    }

    func legs(swap: Swap) -> [Leg] {
        guard let fromAsset = swap.fromAsset, let toAsset = swap.toAsset, let swapLegs = swap.legs else {
            if swap.status == .actionRequired {
                return actionRequiredLegs(swap: swap, existingLegs: [])
            }
            return []
        }

        if swap.operation == .splitSwap, let outputs = swap.outputs, !outputs.isEmpty {
            return splitLegs(swap: swap, outputs: outputs, fromAsset: fromAsset, toAsset: toAsset)
        }

        if swap.status == .actionRequired {
            return actionRequiredLegs(swap: swap, existingLegs: swapLegs)
        }

        return swapLegs.map { leg(swap: swap, leg: $0, fromAsset: fromAsset, toAsset: toAsset) }
    }

    // Every output reports its share of the one deposit tx as its own deposit leg: those collapse into a
    // single shared step on top, followed by each recipient's own steps, numbered by recipient
    private func splitLegs(swap: Swap, outputs: [Swap.Output], fromAsset: String, toAsset: String) -> [Leg] {
        let isDeposit: (Swap.Leg) -> Bool = { $0.type == USwapMultiSwapProvider.legTypeNativeSend && $0.isRefund != true && $0.fromAsset == fromAsset }

        var depositGroups = [(txHash: String, legs: [Swap.Leg])]()
        for depositLeg in outputs.flatMap(\.legs).filter(isDeposit) {
            if let index = depositGroups.firstIndex(where: { $0.txHash == depositLeg.txHash }) {
                depositGroups[index].legs.append(depositLeg)
            } else {
                depositGroups.append((txHash: depositLeg.txHash, legs: [depositLeg]))
            }
        }

        let depositLegs = depositGroups.compactMap { group -> Leg? in
            guard let first = group.legs.first else {
                return nil
            }

            return Leg(
                title: "swap_info.deposit".localized(swap.tokenIn.coin.code),
                status: group.legs.first(where: { $0.status != .completed })?.status ?? .completed,
                // the broadcast deposit stands in for a group the track reports without a hash
                url: group.txHash.isEmpty ? depositUrl(swap: swap) : chainExplorerUrl(first.chainId, group.txHash)
            )
        }

        let outputLegs = outputs.flatMap { output in
            output.legs.filter { !isDeposit($0) }.map { leg(swap: swap, leg: $0, fromAsset: fromAsset, toAsset: toAsset, recipientNumber: output.index + 1) }
        }

        return depositLegs + outputLegs
    }

    private func leg(swap: Swap, leg: Swap.Leg, fromAsset: String, toAsset: String, recipientNumber: Int? = nil) -> Leg {
        var title = "swap_info.unknown".localized

        if leg.type == USwapMultiSwapProvider.legTypeNativeSend {
            if leg.isRefund == true {
                title = "swap_info.status.refunded".localized
            } else if leg.fromAsset == fromAsset {
                title = "swap_info.deposit".localized(swap.tokenIn.coin.code)
            } else if leg.toAsset == toAsset {
                let code = recipientNumber.map { "\(swap.tokenOut.coin.code) \($0)" } ?? swap.tokenOut.coin.code
                title = "swap_info.receive".localized(code)
            }
        } else if leg.type == USwapMultiSwapProvider.legTypeSwap {
            title = recipientNumber.map { "\("swap_info.swap".localized) \($0)" } ?? "swap_info.swap".localized
        }

        return Leg(
            title: title,
            status: leg.status,
            url: explorerUrl(leg: leg)
        )
    }

    private func actionRequiredLegs(swap: Swap, existingLegs: [Swap.Leg]) -> [Leg] {
        if isSingleChain(swap: swap) {
            // the swap's own leg when the track reports one with a hash, else any other leg with one but a refund,
            // else the one transaction of a direct swap, as the wallet broadcast it
            let hashedLegs = existingLegs.filter { !$0.txHash.isEmpty && $0.isRefund != true }
            let swapLeg = hashedLegs.first { $0.type == USwapMultiSwapProvider.legTypeSwap }

            return [
                Leg(
                    title: "swap_info.swap".localized,
                    status: .failed,
                    url: (swapLeg ?? hashedLegs.first).flatMap(explorerUrl(leg:)) ?? depositUrl(swap: swap)
                ),
            ]
        }

        let depositLeg = existingLegs.first { $0.type == USwapMultiSwapProvider.legTypeNativeSend && $0.isRefund != true && $0.fromAsset == swap.fromAsset }
        let swapLeg = existingLegs.first { $0.type == USwapMultiSwapProvider.legTypeSwap }

        return [
            Leg(
                title: "swap_info.deposit".localized(swap.tokenIn.coin.code),
                status: .completed,
                // the wallet broadcast the deposit itself: its hash stands in for a leg the track reports without one
                url: depositLeg.flatMap(explorerUrl(leg:)) ?? depositUrl(swap: swap)
            ),
            Leg(
                title: "swap_info.swap".localized,
                status: .failed,
                url: swapLeg.flatMap(explorerUrl(leg:))
            ),
        ]
    }

    private func isSingleChain(swap: Swap) -> Bool {
        swap.tokenIn.blockchainType == swap.tokenOut.blockchainType
    }

    private func explorerUrl(leg: Swap.Leg) -> String? {
        guard !leg.txHash.isEmpty else {
            return nil
        }

        return chainExplorerUrl(leg.chainId, leg.txHash)
    }

    private func depositUrl(swap: Swap) -> String? {
        guard let txHash = swap.txHash, !txHash.isEmpty else {
            return nil
        }

        return blockchainExplorerUrl(swap.tokenIn.blockchainType, txHash)
    }

    static func defaultChainExplorerUrl(chainId: String, hash: String) -> String? {
        switch chainId {
        case "thorchain-1": return "https://thorchain.net/tx/" + hash
        case "mayachain-mainnet-v1": return "https://www.mayascan.org/tx/" + hash
        case "cosmoshub-4": return "https://www.mintscan.io/cosmos/tx/" + hash
        case "near": return "https://nearblocks.io/txns/" + hash
        case "solana": return "https://solscan.io/tx/" + hash
        case "ripple": return "https://xrpscan.com/tx/" + hash
        default: ()
        }

        guard let blockchainType = USwapAssetRepository.blockchainType(forChain: chainId) else {
            return nil
        }

        return defaultBlockchainExplorerUrl(blockchainType: blockchainType, hash: hash)
    }

    static func defaultBlockchainExplorerUrl(blockchainType: BlockchainType, hash: String) -> String? {
        if blockchainType.isEvm {
            return Core.shared.evmSyncSourceManager.syncSource(blockchainType: blockchainType).transactionSource.transactionUrl(hash: hash)
        }

        switch blockchainType {
        case .bitcoin: return "https://blockchair.com/bitcoin/transaction/" + hash
        case .bitcoinCash: return "https://blockchair.com/bitcoin-cash/transaction/" + hash
        case .dash: return "https://blockchair.com/dash/transaction/" + hash
        case .dogecoin: return "https://blockchair.com/dogecoin/transaction/" + hash
        case .ecash: return "https://blockchair.com/ecash/transaction/" + hash
        case .litecoin: return "https://blockchair.com/litecoin/transaction/" + hash
        case .monero: return "https://blockchair.com/monero/transaction/" + hash
        case .zcash: return "https://blockchair.com/zcash/transaction/" + hash
        case .stellar: return "https://stellar.expert/explorer/public/tx/" + hash
        case .ton: return "https://tonviewer.com/transaction/" + hash
        case .zano: return "https://explorer.zano.org/transaction/" + hash
        case .tron: return "https://tronscan.org/#/transaction/" + hash
        case .solana: return "https://solscan.io/tx/" + hash
        case .xrp: return "https://xrpscan.com/tx/" + hash
        case .mayaChain: return "https://www.mayascan.org/tx/" + hash
        case .thorChain: return "https://thorchain.net/tx/" + hash
        case .cosmos: return "https://www.mintscan.io/cosmos/tx/" + hash
        default: return nil
        }
    }
}
