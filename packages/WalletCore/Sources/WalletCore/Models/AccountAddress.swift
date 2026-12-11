import EvmKit
import MarketKit
import ThorChainKit
import TronKit

public enum AccountAddress {
    private static var providers: [IAccountAddressProvider] = [AccountAddressProvider()]

    public static func register(_ provider: IAccountAddressProvider) {
        providers.insert(provider, at: 0)
    }

    static func evmAddress(account: Account, blockchainType: BlockchainType) throws -> EvmKit.Address {
        for provider in providers {
            if let address = try provider.evmAddress(account: account, blockchainType: blockchainType) {
                return address
            }
        }

        throw AdapterError.unsupportedAccount
    }

    static func tronAddress(account: Account) throws -> TronKit.Address {
        for provider in providers {
            if let address = try provider.tronAddress(account: account) {
                return address
            }
        }

        throw AdapterError.unsupportedAccount
    }

    static func thorChainAddress(account: Account) throws -> ThorChainKit.Address {
        for provider in providers {
            if let address = try provider.thorChainAddress(account: account) {
                return address
            }
        }

        throw AdapterError.unsupportedAccount
    }

    // Provider chain is single-network (THOR mainnet); other Cosmos/thornode-family networks
    // derive directly from the seed with their own coin type and hrp, or take the watched address.
    static func thorChainAddress(account: Account, network: ThorChainKit.Network) throws -> ThorChainKit.Address {
        guard network != .mainnet else {
            return try thorChainAddress(account: account)
        }

        switch (account.type, network) {
        case let (.mayaChainAddress(address), .mayaMainnet):
            return try ThorChainKit.Address(address, network: network)
        case let (.cosmosAddress(address), .cosmosMainnet):
            return try ThorChainKit.Address(address, network: network)
        default:
            break
        }

        guard let seed = account.type.mnemonicSeed else {
            throw AdapterError.unsupportedAccount
        }

        return try ThorChainKit.Signer.address(seed: seed, network: network)
    }
}

public protocol IAccountAddressProvider {
    func evmAddress(account: Account, blockchainType: BlockchainType) throws -> EvmKit.Address?
    func tronAddress(account: Account) throws -> TronKit.Address?
    func thorChainAddress(account: Account) throws -> ThorChainKit.Address?
}
