import MarketKit
import Testing
@testable import WalletCore

struct USwapAssetMappingTests {
    // The server omits "solana" from `supportedChainIds` on THORCHAIN even though `SOL.SOL` is
    // listed in `tokens[]`; `USwapAssetRepository` indexes `tokens[]` directly so SOL.SOL resolves.
    @Test func solanaNativeTokenMapsFromTokensList() {
        let assetMap = USwapAssetRepository.assetMap(
            tokens: [.init(chain: "SOL", chainId: "solana", address: nil, identifier: "SOL.SOL")],
            includeAsset: { _ in true }
        )

        let query = TokenQuery(blockchainType: .solana, tokenType: .native)
        #expect(assetMap[USwapAssetRepository.catalogKey(tokenQuery: query)] == "SOL.SOL")
    }

    // The server calls the XRP Ledger "ripple"; without the row the chain is dropped silently and
    // the swap never even asks for a quote.
    @Test func rippleChainMapsToNativeXrp() {
        let assetMap = USwapAssetRepository.assetMap(
            tokens: [.init(chain: "Ripple", chainId: "ripple", address: nil, identifier: "XRP.XRP")],
            includeAsset: { _ in true }
        )

        #expect(assetMap[BlockchainType.xrp.nativeTokenQueries[0].id.lowercased()] == "XRP.XRP")
    }

    // Only native XRP is quotable: an issued currency carries an issuer in `address` (Android parity)
    @Test func xrpIssuedCurrencyIsNotMapped() {
        let assetMap = USwapAssetRepository.assetMap(
            tokens: [.init(chain: "Ripple", chainId: "ripple", address: "rMxCKbEDwqr76QuheSUMdEGf4B9xJ8m5De", identifier: "XRP.RLUSD")],
            includeAsset: { _ in true }
        )

        #expect(assetMap.isEmpty)
    }

    // native NEAR has no contract; the server routes it through wrap.near itself (Android parity)
    @Test func nearChainMapsNativeWithoutAddress() {
        let assetMap = USwapAssetRepository.assetMap(
            tokens: [.init(chain: "Near", chainId: "near", address: nil, identifier: "NEAR.NEAR")],
            includeAsset: { _ in true }
        )

        #expect(assetMap[BlockchainType.near.nativeTokenQueries[0].id.lowercased()] == "NEAR.NEAR")
    }

    @Test func nearContractMapsToNep141() {
        let contract = "usdt.tether-token.near"
        let assetMap = USwapAssetRepository.assetMap(
            tokens: [.init(chain: "Near", chainId: "near", address: contract, identifier: "NEAR.USDT-USDT.TETHER-TOKEN.NEAR")],
            includeAsset: { _ in true }
        )

        let query = TokenQuery(blockchainType: .near, tokenType: .nep141(contractId: contract))
        #expect(assetMap[query.id.lowercased()] == "NEAR.USDT-USDT.TETHER-TOKEN.NEAR")
    }

    // Android SwapSuspension: the chain code and the upper-cased contract
    @Test func nearCanonicalIds() {
        let blockchain = Blockchain(type: .near, name: "Near Protocol", explorerUrl: nil)
        let near = Token(coin: Coin(uid: "near", name: "NEAR", code: "NEAR"), blockchain: blockchain, type: .native, decimals: 24)
        let usdt = Token(coin: Coin(uid: "tether", name: "Tether", code: "USDT"), blockchain: blockchain, type: .nep141(contractId: "usdt.tether-token.near"), decimals: 6)

        #expect(CanonicalAssetId.of(token: near) == "NEAR.NEAR")
        #expect(CanonicalAssetId.of(token: usdt) == "NEAR.USDT.TETHER-TOKEN.NEAR")
    }

    @Test func arcCanonicalNativeId() {
        let blockchain = Blockchain(type: .arc, name: "Arc", explorerUrl: nil)
        let usdc = Token(coin: Coin(uid: "usd-coin", name: "USDC", code: "USDC"), blockchain: blockchain, type: .native, decimals: 6)

        #expect(CanonicalAssetId.of(token: usdc) == "ARC.USDC")
    }

    // TC Aggregator v3 `execution.chain` returns short chain codes ("ETH", "BSC", "BTC", "SOL", "MAYA", "THOR", ...)
    // while `/v3/tokens` and `/v3/track` use chainIds ("1", "56", "bitcoin", "solana", ...). Both must resolve cleanly.
    @Test func blockchainTypeResolvesChainCodesAndChainIds() {
        let expected: [(String, BlockchainType)] = [
            ("ETH", .ethereum),
            ("eth", .ethereum),
            ("1", .ethereum),
            ("BSC", .binanceSmartChain),
            ("56", .binanceSmartChain),
            ("BTC", .bitcoin),
            ("bitcoin", .bitcoin),
            ("BCH", .bitcoinCash),
            ("LTC", .litecoin),
            ("DOGE", .dogecoin),
            ("DASH", .dash),
            ("ZEC", .zcash),
            ("SOL", .solana),
            ("solana", .solana),
            ("ARB", .arbitrumOne),
            ("AVAX", .avalanche),
            ("BASE", .base),
            ("POL", .polygon),
            ("MATIC", .polygon),
            ("OP", .optimism),
            ("GNO", .gnosis),
            ("THOR", .thorChain),
            ("thorchain-1", .thorChain),
            ("MAYA", .mayaChain),
            ("mayachain-mainnet-v1", .mayaChain),
            ("GAIA", .cosmos),
            ("cosmoshub-4", .cosmos),
            ("XLM", .stellar),
            ("XRP", .xrp),
            ("ripple", .xrp),
            ("TRON", .tron),
            ("TON", .ton),
            ("NEAR", .near),
            ("XMR", .monero),
            ("ZANO", .zano),
        ]

        for (raw, expectedType) in expected {
            #expect(USwapAssetRepository.blockchainType(forChain: raw) == expectedType)
        }

        #expect(USwapAssetRepository.blockchainType(forChain: "UNKNOWN_CHAIN") == nil)
    }

    // Android USwapProvider parity: EVM contracts arrive checksummed from /v3/tokens while coin DB uses lowercase.
    @Test func checksummedEvmContractAddressMapsToLowercaseKey() {
        let checksummed = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
        let assetMap = USwapAssetRepository.assetMap(
            tokens: [.init(chain: "Ethereum", chainId: "1", address: checksummed, identifier: "ETH.USDC-0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48")],
            includeAsset: { _ in true }
        )

        let lowercaseQuery = TokenQuery(blockchainType: .ethereum, tokenType: .eip20(address: checksummed.lowercased()))
        let checksummedQuery = TokenQuery(blockchainType: .ethereum, tokenType: .eip20(address: checksummed))

        #expect(assetMap[USwapAssetRepository.catalogKey(tokenQuery: lowercaseQuery)] == "ETH.USDC-0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48")
        #expect(assetMap[USwapAssetRepository.catalogKey(tokenQuery: checksummedQuery)] == "ETH.USDC-0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48")
        #expect(assetMap.keys.allSatisfy { $0 == $0.lowercased() })
    }

    @Test func normalizeStoredAssetMapReKeysLegacyChecksummedEvmKeys() {
        let checksummed = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
        let tronBase58 = "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t"
        let legacyKey = TokenQuery(blockchainType: .ethereum, tokenType: .eip20(address: checksummed)).id
        let tronKey = TokenQuery(blockchainType: .tron, tokenType: .eip20(address: tronBase58)).id

        let normalized = USwapAssetRepository.normalizeStoredAssetMap([
            legacyKey: "ETH.USDC-\(checksummed)",
            tronKey: "TRON.USDT-\(tronBase58)",
        ])

        let lowercaseEthKey = USwapAssetRepository.catalogKey(tokenQuery: TokenQuery(blockchainType: .ethereum, tokenType: .eip20(address: checksummed.lowercased())))
        let canonicalTronKey = USwapAssetRepository.catalogKey(tokenQuery: TokenQuery(blockchainType: .tron, tokenType: .eip20(address: tronBase58)))

        #expect(normalized[lowercaseEthKey] == "ETH.USDC-\(checksummed)")
        #expect(normalized[canonicalTronKey] == "TRON.USDT-\(tronBase58)")
    }
}
