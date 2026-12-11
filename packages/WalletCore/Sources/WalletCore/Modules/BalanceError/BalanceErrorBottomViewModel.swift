import Combine
import MarketKit

class BalanceErrorBottomViewModel: ObservableObject {
    private let adapterManager = Core.shared.adapterManager
    private let btcBlockchainManager = Core.shared.btcBlockchainManager
    private let evmBlockchainManager = Core.shared.evmBlockchainManager
    private let reachabilityManager = Core.shared.reachabilityManager

    let item: Item

    init(wallet: Wallet, error: String) {
        var sourceType: SourceType?

        if let blockchain = btcBlockchainManager.blockchain(token: wallet.token) {
            sourceType = .btc(blockchain: blockchain)
        } else if let blockchain = evmBlockchainManager.blockchain(token: wallet.token) {
            sourceType = .evm(blockchain: blockchain)
        } else if wallet.token.blockchainType == .tron {
            sourceType = .evm(blockchain: wallet.token.blockchain)
        } else if wallet.token.blockchainType == .monero {
            sourceType = .monero(blockchain: wallet.token.blockchain)
        } else if wallet.token.blockchainType == .zano {
            sourceType = .zano(blockchain: wallet.token.blockchain)
        } else if wallet.token.blockchainType == .zcash {
            sourceType = .zcash(blockchain: wallet.token.blockchain)
        } else if wallet.token.blockchainType == .thorChain || wallet.token.blockchainType == .mayaChain || wallet.token.blockchainType == .cosmos {
            let endpointManager: ThorChainEndpointManager
            switch wallet.token.blockchainType {
            case .mayaChain: endpointManager = Core.shared.mayaChainEndpointManager
            case .cosmos: endpointManager = Core.shared.cosmosEndpointManager
            default: endpointManager = Core.shared.thorChainEndpointManager
            }
            sourceType = Self.thorChainSourceType(blockchain: wallet.token.blockchain, endpointManager: endpointManager)
        }

        item = Item(wallet: wallet, error: error, sourceType: sourceType)
    }

    static func thorChainSourceType(blockchain: Blockchain, endpointManager: ThorChainEndpointManager) -> SourceType? {
        endpointManager.hasEndpointChoice ? .thorChain(blockchain: blockchain) : nil
    }

    func refresh(wallet: Wallet) {
        adapterManager.refresh(wallet: wallet)
    }
}

extension BalanceErrorBottomViewModel {
    struct Item: Identifiable {
        let wallet: Wallet
        let error: String
        let sourceType: SourceType?

        var id: String {
            wallet.id
        }
    }

    enum SourceType {
        case btc(blockchain: Blockchain)
        case evm(blockchain: Blockchain)
        case monero(blockchain: Blockchain)
        case zano(blockchain: Blockchain)
        case zcash(blockchain: Blockchain)
        case thorChain(blockchain: Blockchain)
    }
}
