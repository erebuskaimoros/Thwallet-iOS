public struct USwapProviderInfo: Equatable {
    public let id: String
    public let name: String
    public let icon: String
    public let preciseEstimateTime: Bool
    public let requireTerms: Bool
    // Routes through a confidential rail. The private send flow offers a provider only when both the server
    // (ConfidentialProviderRegistry) and this flag mark it confidential; the swap screen lists it like any other.
    public let confidential: Bool
    // Takes a unified ZEC address as the refund target. Not published by /v3/providers, so declared here:
    // transfer venues validate a ZEC refund as transparent (QuickEx and StealthEX reject `u1`), Maya refunds to
    // the memo's address (Sapling receiver), 1Click to an Orchard one.
    public let acceptsUnifiedZcashRefund: Bool

    public init(id: String, name: String, icon: String, preciseEstimateTime: Bool = true, requireTerms: Bool, confidential: Bool = false, acceptsUnifiedZcashRefund: Bool = false) {
        self.id = id
        self.name = name
        self.icon = icon
        self.preciseEstimateTime = preciseEstimateTime
        self.requireTerms = requireTerms
        self.confidential = confidential
        self.acceptsUnifiedZcashRefund = acceptsUnifiedZcashRefund
    }
}

public extension USwapProviderInfo {
    static let near = USwapProviderInfo(
        id: "NEAR",
        name: "Near",
        icon: "swap_provider_near",
        requireTerms: true,
        acceptsUnifiedZcashRefund: true
    )

    static let barter = USwapProviderInfo(
        id: "BARTER",
        name: "Barter",
        icon: "swap_provider_barter",
        requireTerms: true
    )

    static let stellarDex = USwapProviderInfo(
        id: "STELLAR_DEX",
        name: "Stellar DEX",
        icon: "stellar_stellar_32",
        requireTerms: true
    )

    static let circle = USwapProviderInfo(
        id: "CIRCLE",
        name: "Circle CCTP",
        icon: "swap_provider_circle",
        requireTerms: true
    )

    static let jupiter = USwapProviderInfo(
        id: "JUPITER",
        name: "Jupiter",
        icon: "swap_provider_jupiter",
        requireTerms: true
    )

    static let lifi = USwapProviderInfo(
        id: "LIFI",
        name: "LI.FI",
        icon: "swap_provider_lifi",
        requireTerms: true
    )

    static let oneInch = USwapProviderInfo(
        id: "ONEINCH",
        name: "1inch",
        icon: "swap_provider_1inch",
        requireTerms: true
    )

    static let uniswap = USwapProviderInfo(
        id: "UNISWAP",
        name: "Uniswap",
        icon: "swap_provider_uniswap",
        requireTerms: true
    )

    static let pancakeSwap = USwapProviderInfo(
        id: "PANCAKESWAP_API",
        name: "PancakeSwap",
        icon: "arrow_swap_24",
        requireTerms: true
    )

    static let thorChain = USwapProviderInfo(
        id: "THORCHAIN",
        name: "THORChain",
        icon: "swap_provider_thorchain",
        requireTerms: true,
        acceptsUnifiedZcashRefund: false
    )

    static let thorChainMemoless = USwapProviderInfo(
        id: "THORCHAIN_MEMOLESS",
        name: "THORChain Memoless",
        icon: "swap_provider_thorchain",
        requireTerms: true,
        acceptsUnifiedZcashRefund: false
    )

    static let maya = USwapProviderInfo(
        id: "MAYACHAIN",
        name: "Maya Protocol",
        icon: "swap_provider_maya",
        requireTerms: true,
        acceptsUnifiedZcashRefund: true
    )

    static let axelarIts = USwapProviderInfo(
        id: "AXELAR_ITS",
        name: "Axelar ITS",
        icon: "swap_provider_axelar",
        requireTerms: true
    )

    // Privacy-routed transfer provider offered in normal Swap (exactOutput: false on TC v3,
    // so ConfidentialProviderRegistry excludes it from exact-output PrivateSend).
    static let houdiniPrivate = USwapProviderInfo(
        id: "HOUDINI_PRIVATE",
        name: "Houdini Swap",
        icon: "arrow_swap_24",
        preciseEstimateTime: false,
        requireTerms: true,
        confidential: true,
        acceptsUnifiedZcashRefund: false
    )
}
