import MarketKit

// Same-chain EVM DEX aggregator (`PANCAKESWAP_API`) on TC Aggregator v3.
// Non-catalog provider supporting BSC, Ethereum, and Base; assets follow the same
// native sentinel / ERC-20 contract encoding as 1inch, Uniswap, and Barter.
public final class PancakeSwapUSwapSubProvider: DefaultUSwapSubProvider {
    private static let nativeAsset = "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    private static let supportedBlockchains: Set<BlockchainType> = [
        .binanceSmartChain,
        .ethereum,
        .base,
    ]

    override public func supports(tokenIn: Token, tokenOut: Token) -> Bool {
        super.supports(tokenIn: tokenIn, tokenOut: tokenOut)
            && tokenIn.blockchainType == tokenOut.blockchainType
            && Self.supportedBlockchains.contains(tokenIn.blockchainType)
    }

    override func asset(token: Token) -> String? {
        guard Self.supportedBlockchains.contains(token.blockchainType) else {
            return nil
        }

        switch token.type {
        case .native:
            return Self.nativeAsset
        case let .eip20(address):
            return address
        default:
            return nil
        }
    }
}
