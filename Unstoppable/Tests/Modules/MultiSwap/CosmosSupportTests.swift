import BigInt
import Combine
import Foundation
import MarketKit
import ObjectMapper
import RxSwift
import Testing
import ThorChainKit
@testable import WalletCore

struct CosmosSupportTests {
    private static let userAddress = "cosmos19rl4cm2hmr8afy4kldpxz3fka4jguq0auqdal4"
    private static let vaultAddress = "cosmos10y356csjsefu3gtqe505he6p40a8dm7kmqr0nx"
    private static let thorAddress = "thor1le9eykyndunax8k24w8fykd8ndx35w2h27c008"
    private static let mayaAddress = "maya1le9eykyndunax8k24w8fykd8ndx35w2h2fxreh"
    private static let btcDest = "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq"

    // MARK: - Asset & Explorer Mapping

    @Test func uSwapAssetRepositoryMapsOnlyNativeGaiaAtom() {
        let assetMap = USwapAssetRepository.assetMap(
            tokens: [
                .init(chain: "GAIA", chainId: "cosmoshub-4", address: nil, identifier: "GAIA.ATOM"),
                .init(chain: "GAIA", chainId: "cosmoshub-4", address: nil, identifier: "GAIA.USDC"),
                .init(chain: "GAIA", chainId: "cosmoshub-4", address: nil, identifier: "ibc/27394FB092D2ECCD56123C74F36E4C1F926001CEADA9CA97EA622B25F41E5EB2"),
            ],
            includeAsset: { _ in true }
        )

        let nativeKey = USwapAssetRepository.catalogKey(tokenQuery: TokenQuery(blockchainType: .cosmos, tokenType: .native))
        #expect(assetMap == [nativeKey: "GAIA.ATOM"])
    }

    @Test func swapLegsBuilderResolvesCosmosMintscanExplorerUrl() {
        let txHash = "AABBCCDD00112233445566778899AABBCCDD00112233445566778899AABBCCDD"
        let expected = "https://www.mintscan.io/cosmos/tx/\(txHash)"

        #expect(SwapLegsBuilder.defaultChainExplorerUrl(chainId: "cosmoshub-4", hash: txHash) == expected)
        #expect(SwapLegsBuilder.defaultChainExplorerUrl(chainId: "GAIA", hash: txHash) == expected)
        #expect(SwapLegsBuilder.defaultBlockchainExplorerUrl(blockchainType: .cosmos, hash: txHash) == expected)
    }

    // MARK: - Swap Provider Eligibility

    @Test func swapProviderResolverAcceptsNativeCosmosOnThorChainOnly() {
        let atomNative = Self.atomToken()
        let cosmosNonNative = Token(
            coin: Coin(uid: "cosmos-ibc", name: "IBC Token", code: "IBC"),
            blockchain: Blockchain(type: .cosmos, name: "Cosmos Hub", explorerUrl: nil),
            type: .thorChainAsset(denom: "ibc/abc"),
            decimals: 6
        )

        #expect(SwapProviderResolver.supportsThorChainDeposit(token: atomNative, providerId: USwapProviderInfo.thorChain.id))
        #expect(!SwapProviderResolver.supportsThorChainDeposit(token: cosmosNonNative, providerId: USwapProviderInfo.thorChain.id))
        #expect(!SwapProviderResolver.supportsThorChainDeposit(token: atomNative, providerId: USwapProviderInfo.maya.id))
        #expect(!SwapProviderResolver.supportsThorChainDeposit(token: atomNative, providerId: USwapProviderInfo.thorChainMemoless.id))
        #expect(!SwapProviderResolver.supportsThorChainMemoless(token: atomNative))
    }

    // MARK: - THORChain v3 Final Quote Builder & Broadcaster

    @Test func gaiaAtomSellWithCosmosMemoAndInboundVaultBuildsBankSend() throws {
        let atom = Self.atomToken()
        let memo = "=:BTC.BTC:\(Self.btcDest):27504/1/0"

        let resolved = try USwapThorChainFinalQuoteBuilder.resolveKind(
            tokenIn: atom,
            execution: .thorchainDeposit(
                chain: "GAIA",
                inboundAddress: Self.vaultAddress,
                memo: memo,
                delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
            )
        )

        #expect(resolved.memo == memo)
        if case let .send(recipient) = resolved.kind {
            #expect(recipient.raw == Self.vaultAddress)
            #expect(recipient.network == .cosmosMainnet)
        } else {
            Issue.record("Expected bank .send for GAIA.ATOM sell with inboundAddress")
        }
    }

    @Test func gaiaAtomSellRejectsMissingInboundAddressAndNeverBuildsDeposit() {
        let atom = Self.atomToken()
        let memo = "=:BTC.BTC:\(Self.btcDest):27504/1/0"

        for inbound in ["", "   "] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                    tokenIn: atom,
                    execution: .thorchainDeposit(
                        chain: "GAIA",
                        inboundAddress: inbound,
                        memo: memo,
                        delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
                    )
                )
            }
        }

        // Wrong-chain HRP inbound address must be rejected
        #expect(throws: ThorChainKit.AddressError.wrongHrp(expected: "cosmos", actual: "thor")) {
            _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                tokenIn: atom,
                execution: .thorchainDeposit(
                    chain: "GAIA",
                    inboundAddress: Self.thorAddress,
                    memo: memo,
                    delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
                )
            )
        }

        // Non-cosmos_memo delivery kind on Cosmos Hub must be rejected
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                tokenIn: atom,
                execution: .thorchainDeposit(
                    chain: "GAIA",
                    inboundAddress: Self.vaultAddress,
                    memo: memo,
                    delivery: .init(kind: "utxo_op_return", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
                )
            )
        }

        // Non-native Cosmos token must be rejected
        let nonNative = Token(
            coin: Coin(uid: "ibc", name: "IBC", code: "IBC"),
            blockchain: Blockchain(type: .cosmos, name: "Cosmos Hub", explorerUrl: nil),
            type: .thorChainAsset(denom: "ibc/abc"),
            decimals: 6
        )
        #expect(throws: USwapMultiSwapProvider.SwapError.unsupportedTokenIn) {
            _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                tokenIn: nonNative,
                execution: .thorchainDeposit(
                    chain: "GAIA",
                    inboundAddress: Self.vaultAddress,
                    memo: memo,
                    delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
                )
            )
        }
    }

    @Test func finalQuoteBuilderRejectsWhitespacePaddedUppercaseInboundAndMismatchedChain() throws {
        let atom = Self.atomToken()
        let rune = Token(
            coin: Coin(uid: "thorchain", name: "THORChain", code: "RUNE"),
            blockchain: Blockchain(type: .thorChain, name: "THORChain", explorerUrl: nil),
            type: .native,
            decimals: 8
        )
        let memo = "=:BTC.BTC:\(Self.btcDest):27504/1/0"
        let delivery = USwapMultiSwapApi.Delivery(
            kind: "cosmos_memo",
            router: nil,
            approval: nil,
            shieldedMemoAddress: nil,
            unsignedTx: nil
        )

        // Whitespace-padded and uppercase inbound addresses must be rejected on both builders
        for badInbound in [
            " \(Self.vaultAddress) ",
            " \(Self.vaultAddress)",
            "\(Self.vaultAddress)\n",
            Self.vaultAddress.uppercased(),
        ] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                    tokenIn: atom,
                    execution: .thorchainDeposit(
                        chain: "GAIA",
                        inboundAddress: badInbound,
                        memo: memo,
                        delivery: delivery
                    )
                )
            }
            #expect(throws: BaseThorChainMultiSwapProvider.SwapError.noInboundAddress) {
                _ = try BaseThorChainMultiSwapProvider.validateCosmosFamilyInboundAddress(badInbound, network: .cosmosMainnet)
            }
        }

        // Cross-chain or malformed execution.chain must be rejected
        for mismatchedChain in ["THOR", "MAYA", "BTC", " GAIA ", "UNKNOWN"] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                    tokenIn: atom,
                    execution: .thorchainDeposit(
                        chain: mismatchedChain,
                        inboundAddress: Self.vaultAddress,
                        memo: memo,
                        delivery: delivery
                    )
                )
            }
        }
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                tokenIn: rune,
                execution: .thorchainDeposit(
                    chain: "GAIA",
                    inboundAddress: "",
                    memo: memo,
                    delivery: delivery
                )
            )
        }
    }

    @Test func finalQuoteBuilderHandlesCosmosTransferRoutesAndStubPreviewsStrictly() throws {
        let atom = Self.atomToken()
        let memo = "order-ref-991"

        // Transfer commit with canonical cosmos1... deposit address and text memo
        let withMemo = try USwapThorChainFinalQuoteBuilder.resolveKind(
            tokenIn: atom,
            execution: .transfer(
                chain: "GAIA",
                depositAddress: Self.vaultAddress,
                amount: 10,
                attachment: .text(memo),
                unsignedTx: nil
            )
        )
        #expect(withMemo.memo == memo)
        if case let .send(recipient) = withMemo.kind {
            #expect(recipient.raw == Self.vaultAddress)
            #expect(recipient.network == .cosmosMainnet)
        } else {
            Issue.record("Expected .send for Cosmos transfer route with memo")
        }

        // Transfer commit without attachment produces empty memo
        let withoutMemo = try USwapThorChainFinalQuoteBuilder.resolveKind(
            tokenIn: atom,
            execution: .transfer(
                chain: "cosmoshub-4",
                depositAddress: Self.vaultAddress,
                amount: 10,
                attachment: nil,
                unsignedTx: nil
            )
        )
        #expect(withoutMemo.memo == "")
        if case let .send(recipient) = withoutMemo.kind {
            #expect(recipient.raw == Self.vaultAddress)
        } else {
            Issue.record("Expected .send for Cosmos transfer route without memo")
        }

        // Transfer preview (execution == nil) carrying stub deposit address
        let stubResolved = try USwapThorChainFinalQuoteBuilder.resolveKind(
            tokenIn: atom,
            execution: nil,
            deposit: .init(address: Self.vaultAddress, attachment: nil, isStub: true)
        )
        #expect(stubResolved.memo == "")
        if case let .send(recipient) = stubResolved.kind {
            #expect(recipient.raw == Self.vaultAddress)
        } else {
            Issue.record("Expected .send for Cosmos transfer stub preview")
        }

        // Non-cosmos1 deposit address on transfer route must be rejected
        #expect(throws: ThorChainKit.AddressError.wrongHrp(expected: "cosmos", actual: "thor")) {
            _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                tokenIn: atom,
                execution: .transfer(
                    chain: "GAIA",
                    depositAddress: Self.thorAddress,
                    amount: 10,
                    attachment: .text(memo),
                    unsignedTx: nil
                )
            )
        }

        // Whitespace-padded, uppercase, wrong chain, or empty text memo on transfer route rejected
        for badAddress in [" \(Self.vaultAddress) ", Self.vaultAddress.uppercased(), ""] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                    tokenIn: atom,
                    execution: .transfer(
                        chain: "GAIA",
                        depositAddress: badAddress,
                        amount: 10,
                        attachment: nil,
                        unsignedTx: nil
                    )
                )
            }
        }
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                tokenIn: atom,
                execution: .transfer(
                    chain: "THOR",
                    depositAddress: Self.vaultAddress,
                    amount: 10,
                    attachment: nil,
                    unsignedTx: nil
                )
            )
        }
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                tokenIn: atom,
                execution: .transfer(
                    chain: "GAIA",
                    depositAddress: Self.vaultAddress,
                    amount: 10,
                    attachment: .text("   "),
                    unsignedTx: nil
                )
            )
        }

        // Unsupported attachment kinds must be rejected
        for unsupported in [
            USwapMultiSwapApi.Attachment.destinationTag("12345"),
            USwapMultiSwapApi.Attachment.unknown(type: "custom", value: "abc"),
        ] {
            #expect(throws: USwapMultiSwapApi.Attachment.AttachmentError.unsupported) {
                _ = try USwapThorChainFinalQuoteBuilder.resolveKind(
                    tokenIn: atom,
                    execution: .transfer(
                        chain: "GAIA",
                        depositAddress: Self.vaultAddress,
                        amount: 10,
                        attachment: unsupported,
                        unsignedTx: nil
                    )
                )
            }
        }
    }

    @Test func broadcasterEnforcesCosmosMaxApprovedFeeBeforeSigningOrBroadcasting() async throws {
        let atom = Self.atomToken()
        let account = Account(
            id: "cosmos-fee-pin-test",
            level: 0,
            name: "Cosmos",
            type: .cosmosAddress(address: Self.userAddress),
            origin: .restored,
            backedUp: true,
            fileBackedUp: false
        )
        let broadcaster = ThorChainSwapBroadcaster(
            account: account,
            activeAccountProvider: { account },
            clientProvider: { _ in nil }
        )
        let cosmosVault = try ThorChainKit.Address(Self.vaultAddress, network: .cosmosMainnet)
        let memo = "=:BTC.BTC:\(Self.btcDest):27504/1/0"

        // Final quote carries maxApprovedFee on Cosmos executable (and nil on THORChain)
        let confirmedFee = Decimal(string: "0.005")! // 5_000 uatom
        let finalQuote = ThorChainSwapFinalQuote(
            amountIn: 10,
            expectedAmountOut: 1,
            recipient: nil,
            slippage: 1,
            kind: .send(recipient: cosmosVault),
            memo: memo,
            fee: confirmedFee,
            transactionError: nil,
            toAddress: Self.btcDest
        )
        let builtExecutable = try #require(finalQuote.executable(tokenIn: atom) as? ThorChainExecutable)
        #expect(builtExecutable.maxApprovedFee == confirmedFee)

        // Fresh quote nativeFee exceeds maxApprovedFee (5_001 > 5_000) -> MUST throw feeIncreased BEFORE send()
        let increasedClient = StubThorChainSwapClient(quotedNativeFee: BigUInt(5_001))
        let increasedPrepared = ThorChainPrepared(
            account: account,
            client: increasedClient,
            token: atom,
            kind: .send(recipient: cosmosVault),
            denom: .uatom,
            amount: .exact(BigUInt(10_000_000)),
            memo: memo,
            maxApprovedFee: confirmedFee
        )
        await #expect(throws: ThorChainSwapBroadcasterError.feeIncreased) {
            _ = try await broadcaster.submit(increasedPrepared)
        }
        #expect(!increasedClient.sendCalled)

        // Exact precision: 0.0050009 floors to 5_000 uatom, so 5_001 still fails and 5_000 succeeds
        #expect(throws: ThorChainSwapBroadcasterError.feeIncreased) {
            try ThorChainSwapBroadcaster.validateCosmosApprovedFee(
                quoteNativeFee: BigUInt(5_001),
                blockchainType: .cosmos,
                maxApprovedFee: Decimal(string: "0.0050009")!
            )
        }
        try ThorChainSwapBroadcaster.validateCosmosApprovedFee(
            quoteNativeFee: BigUInt(7_501),
            blockchainType: .cosmos,
            maxApprovedFee: Decimal(string: "0.007501")!
        )

        // Fresh quote nativeFee <= maxApprovedFee (exact 5_000 and lower 1_500) -> succeeds and broadcasts
        for acceptableFee in [BigUInt(5_000), BigUInt(1_500)] {
            let okClient = StubThorChainSwapClient(quotedNativeFee: acceptableFee, txHash: "TX_OK_\(acceptableFee)")
            let okPrepared = ThorChainPrepared(
                account: account,
                client: okClient,
                token: atom,
                kind: .send(recipient: cosmosVault),
                denom: .uatom,
                amount: .exact(BigUInt(10_000_000)),
                memo: memo,
                maxApprovedFee: confirmedFee
            )
            let result = try await broadcaster.submit(okPrepared)
            #expect(okClient.sendCalled)
            #expect(result.txHash == "TX_OK_\(acceptableFee)")
        }
    }

    @Test func transferSwapPreviewCommitSubmitPreservesCosmosFeeCeilingAndRejectsSpike() async throws {
        let atom = Self.atomToken()
        let btc = Token(
            coin: Coin(uid: "bitcoin", name: "Bitcoin", code: "BTC"),
            blockchain: Blockchain(type: .bitcoin, name: "Bitcoin", explorerUrl: nil),
            type: .native,
            decimals: 8
        )
        let account = Account(
            id: "cosmos-transfer-fee-ceiling",
            level: 0,
            name: "Cosmos",
            type: .cosmosAddress(address: Self.userAddress),
            origin: .restored,
            backedUp: true,
            fileBackedUp: false
        )

        // 1. Fee spike between preview (0.005 ATOM) and commit (0.05 ATOM) -> commit MUST reject with .feeIncreased
        let previewFee = Decimal(string: "0.005")! // 5_000 uatom
        let spikedFee = Decimal(string: "0.05")!   // 50_000 uatom
        var currentFee = previewFee
        let spikeBuilder = USwapThorChainFinalQuoteBuilder { _ in
            USwapThorChainFinalQuoteBuilder.AdapterSnapshot(
                fee: currentFee,
                isNativeCoin: true,
                availableBalance: 100,
                runeAvailableBalance: 100
            )
        }
        let previewResponse = USwapMultiSwapApi.SwapResponse(
            expectedBuyAmount: 1,
            minBuyAmount: Decimal(string: "0.99")!,
            buyAsset: "BTC.BTC",
            estimatedTime: 60,
            execution: nil,
            uuid: nil,
            approvalSpender: nil,
            previewToken: "cosmos-preview-1",
            stubDepositAddress: Self.vaultAddress
        )
        let commitResponse = USwapMultiSwapApi.CommitResponse(
            status: "ok",
            uuid: "swap-uuid-1",
            sellAmount: 10,
            expectedBuyAmount: 1,
            minBuyAmount: Decimal(string: "0.99")!,
            expiresAt: nil,
            replayed: false,
            execution: .transfer(
                chain: "GAIA",
                depositAddress: Self.vaultAddress,
                amount: 10,
                attachment: .text("order-ref-1"),
                unsignedTx: nil
            )
        )
        let spikeProvider = USwapMultiSwapProvider(
            subProvider: StubCosmosTransferSubProvider(
                previewResponse: previewResponse,
                commitResponse: commitResponse,
                destinationAddress: Self.btcDest
            ),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [spikeBuilder])
        )

        let previewQuote = try await spikeProvider.confirmationQuote(
            multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 1),
            tokenIn: atom,
            tokenOut: btc,
            amountIn: 10,
            slippage: 1,
            recipient: nil,
            transactionSettings: nil
        )
        let thorPreview = try #require(previewQuote as? ThorChainSwapFinalQuote)
        #expect(thorPreview.fee == previewFee)
        #expect(thorPreview.approvedFee == previewFee)

        // Simulate feemarket spike before commit rebuild
        currentFee = spikedFee
        await #expect(throws: ThorChainSwapBroadcasterError.feeIncreased) {
            _ = try await spikeProvider.commit(finalQuote: previewQuote)
        }

        // 2. Preview (0.005 ATOM) -> commit at lower fee (0.002 ATOM) preserves original 0.005 ATOM ceiling on executable
        //    and broadcaster.submit still enforces <= 5_000 uatom (rejecting 5_001 uatom, accepting 5_000 uatom).
        let loweredFee = Decimal(string: "0.002")! // 2_000 uatom
        currentFee = previewFee
        let okProvider = USwapMultiSwapProvider(
            subProvider: StubCosmosTransferSubProvider(
                previewResponse: previewResponse,
                commitResponse: commitResponse,
                destinationAddress: Self.btcDest
            ),
            rateQuoteFactory: USwapRateQuoteFactory(builders: []),
            finalQuoteFactory: USwapFinalQuoteFactory(builders: [spikeBuilder])
        )
        let previewQuote2 = try await okProvider.confirmationQuote(
            multiSwapQuote: MultiSwapQuote(expectedBuyAmount: 1),
            tokenIn: atom,
            tokenOut: btc,
            amountIn: 10,
            slippage: 1,
            recipient: nil,
            transactionSettings: nil
        )
        currentFee = loweredFee
        let commitment = try await okProvider.commit(finalQuote: previewQuote2)
        let executable = try #require(commitment.quote.executable(tokenIn: atom) as? ThorChainExecutable)
        #expect(executable.maxApprovedFee == previewFee)

        let spikeAtSubmitClient = StubThorChainSwapClient(quotedNativeFee: BigUInt(5_001))
        let spikeBroadcaster = ThorChainSwapBroadcaster(
            account: account,
            activeAccountProvider: { account },
            clientProvider: { wallet in
                wallet == Wallet(token: atom, account: account) ? spikeAtSubmitClient : nil
            }
        )
        let preparedSpike = try await spikeBroadcaster.prepare(executable)
        await #expect(throws: ThorChainSwapBroadcasterError.feeIncreased) {
            _ = try await spikeBroadcaster.submit(preparedSpike)
        }
        #expect(!spikeAtSubmitClient.sendCalled)

        let okSubmitClient = StubThorChainSwapClient(quotedNativeFee: BigUInt(5_000), txHash: "COSMOS_TRANSFER_OK")
        let okBroadcaster = ThorChainSwapBroadcaster(
            account: account,
            activeAccountProvider: { account },
            clientProvider: { wallet in
                wallet == Wallet(token: atom, account: account) ? okSubmitClient : nil
            }
        )
        let preparedOk = try await okBroadcaster.prepare(executable)
        let broadcastResult = try await okBroadcaster.submit(preparedOk)
        #expect(okSubmitClient.sendCalled)
        #expect(broadcastResult.txHash == "COSMOS_TRANSFER_OK")
    }

    @Test func broadcasterRejectsAccountSwitchAndResolvesAdapterByConfirmingAccountWallet() async throws {
        let atom = Self.atomToken()
        let cosmosVault = try ThorChainKit.Address(Self.vaultAddress, network: .cosmosMainnet)
        let executable = ThorChainExecutable(
            token: atom,
            kind: .send(recipient: cosmosVault),
            amount: 5,
            memo: "=:BTC.BTC:\(Self.btcDest):27504/1/0",
            maxApprovedFee: Decimal(string: "0.005")!
        )
        let confirmingAccount = Account(
            id: "account-a",
            level: 0,
            name: "Account A",
            type: .cosmosAddress(address: Self.userAddress),
            origin: .restored,
            backedUp: true,
            fileBackedUp: false
        )
        let otherAccount = Account(
            id: "account-b",
            level: 0,
            name: "Account B",
            type: .cosmosAddress(address: Self.vaultAddress),
            origin: .restored,
            backedUp: true,
            fileBackedUp: false
        )

        var activeAccount: Account? = confirmingAccount
        var queriedWallets = [Wallet]()
        let clientA = StubThorChainSwapClient(quotedNativeFee: BigUInt(3_000), txHash: "TX_ACCOUNT_A")
        let broadcaster = ThorChainSwapBroadcaster(
            account: confirmingAccount,
            activeAccountProvider: { activeAccount },
            clientProvider: { wallet in
                queriedWallets.append(wallet)
                return wallet == Wallet(token: atom, account: confirmingAccount) ? clientA : nil
            }
        )

        // 1. Account switched BEFORE prepare -> rejects with dataMismatch without looking up an adapter
        activeAccount = otherAccount
        await #expect(throws: SwapBroadcasterError.dataMismatch) {
            _ = try await broadcaster.prepare(executable)
        }
        #expect(queriedWallets.isEmpty)

        // 2. Active account matches -> resolves explicitly against Wallet(token: atom, account: confirmingAccount)
        activeAccount = confirmingAccount
        let prepared = try await broadcaster.prepare(executable)
        #expect(queriedWallets == [Wallet(token: atom, account: confirmingAccount)])

        // 3. Account switches AFTER prepare and BEFORE submit -> submit rejects with dataMismatch, never calls send()
        activeAccount = otherAccount
        await #expect(throws: SwapBroadcasterError.dataMismatch) {
            _ = try await broadcaster.submit(prepared)
        }
        #expect(!clientA.sendCalled)

        // 4. Prepared payload from a different account -> rejected even when activeAccount matches broadcaster
        activeAccount = confirmingAccount
        let mismatchedPrepared = ThorChainPrepared(
            account: otherAccount,
            client: clientA,
            token: atom,
            kind: executable.kind,
            denom: .uatom,
            amount: .exact(BigUInt(5_000_000)),
            memo: executable.memo,
            maxApprovedFee: executable.maxApprovedFee
        )
        await #expect(throws: SwapBroadcasterError.dataMismatch) {
            _ = try await broadcaster.submit(mismatchedPrepared)
        }
        #expect(!clientA.sendCalled)

        // 5. Account switches MID-QUOTE right before send() -> rejected before send() is invoked
        var midFlightActive: Account? = confirmingAccount
        let midFlightClient = StubThorChainSwapClient(
            quotedNativeFee: BigUInt(3_000),
            txHash: "TX_SHOULD_NOT_SEND",
            onQuote: { midFlightActive = otherAccount }
        )
        let midFlightBroadcaster = ThorChainSwapBroadcaster(
            account: confirmingAccount,
            activeAccountProvider: { midFlightActive },
            clientProvider: { _ in midFlightClient }
        )
        let midFlightPrepared = try await midFlightBroadcaster.prepare(executable)
        await #expect(throws: SwapBroadcasterError.dataMismatch) {
            _ = try await midFlightBroadcaster.submit(midFlightPrepared)
        }
        #expect(!midFlightClient.sendCalled)
    }

    @Test func preSendHandlerPublishesFeeAdjustedBalanceAndSendHandlerEnforcesBigUIntAffordability() async throws {
        let atom = Self.atomToken()
        let stubAdapter = StubThorChainPreSendAdapter(
            balanceData: BalanceData(balance: Decimal(string: "10")!),
            fee: Decimal(string: "0.005")!,
            isNativeCoin: true,
            runeAvailableBalance: Decimal(string: "10")!
        )
        let preSendHandler = ThorChainPreSendHandler(token: atom, adapter: stubAdapter)

        // Initial balance reserves native fee: 10 - 0.005 = 9.995 ATOM
        #expect(preSendHandler.balance == Decimal(string: "9.995")!)

        // Live balanceDataUpdatedObservable emissions MUST also subtract native fee (and clamp at 0)
        var cancellables = Set<AnyCancellable>()
        let stream = AsyncStream<Decimal> { continuation in
            preSendHandler.balancePublisher
                .sink { continuation.yield($0) }
                .store(in: &cancellables)
        }
        var iterator = stream.makeAsyncIterator()

        stubAdapter.balanceSubject.onNext(BalanceData(balance: Decimal(string: "12.5")!))
        let firstEmitted = await iterator.next()
        #expect(firstEmitted == Decimal(string: "12.495")!)

        stubAdapter.balanceSubject.onNext(BalanceData(balance: Decimal(string: "0.003")!))
        let clampedEmitted = await iterator.next()
        #expect(clampedEmitted == 0)

        // Non-native token does NOT deduct native fee from token balance
        let tokenAdapter = StubThorChainPreSendAdapter(
            balanceData: BalanceData(balance: Decimal(string: "50")!),
            fee: Decimal(string: "0.02")!,
            isNativeCoin: false,
            runeAvailableBalance: Decimal(string: "1")!
        )
        let tokenPreSendHandler = ThorChainPreSendHandler(token: atom, adapter: tokenAdapter)
        #expect(tokenPreSendHandler.balance == Decimal(string: "50")!)
        let tokenStream = AsyncStream<Decimal> { continuation in
            tokenPreSendHandler.balancePublisher
                .sink { continuation.yield($0) }
                .store(in: &cancellables)
        }
        var tokenIterator = tokenStream.makeAsyncIterator()
        tokenAdapter.balanceSubject.onNext(BalanceData(balance: Decimal(string: "42")!))
        let tokenEmitted = await tokenIterator.next()
        #expect(tokenEmitted == Decimal(string: "42")!)

        // SendHandler confirmation affordability: exact BigUInt arithmetic (amountBaseUnits + nativeFee <= availableBaseUnits)
        // Exact boundary passes: 9_995_000 + 5_000 == 10_000_000
        try ThorChainSendHandler.validateAffordability(
            amountBaseUnits: BigUInt(9_995_000),
            nativeFee: BigUInt(5_000),
            availableBaseUnits: BigUInt(10_000_000),
            nativeAvailableBaseUnits: BigUInt(10_000_000),
            isNativeCoin: true
        )
        // Fee increase makes max send unaffordable: 9_995_000 + 5_001 > 10_000_000 -> insufficientBalance
        #expect(throws: ThorChainKit.SendError.insufficientBalance) {
            try ThorChainSendHandler.validateAffordability(
                amountBaseUnits: BigUInt(9_995_000),
                nativeFee: BigUInt(5_001),
                availableBaseUnits: BigUInt(10_000_000),
                nativeAvailableBaseUnits: BigUInt(10_000_000),
                isNativeCoin: true
            )
        }
        // Precision beyond IEEE-754 Double (2^53 + 1): exact BigUInt catches a 1-uatom shortfall
        let beyondDouble = BigUInt(1) << 60
        #expect(throws: ThorChainKit.SendError.insufficientBalance) {
            try ThorChainSendHandler.validateAffordability(
                amountBaseUnits: beyondDouble,
                nativeFee: BigUInt(1),
                availableBaseUnits: beyondDouble,
                nativeAvailableBaseUnits: beyondDouble,
                isNativeCoin: true
            )
        }
        // Non-native send requires both token balance >= amount and native balance >= nativeFee
        try ThorChainSendHandler.validateAffordability(
            amountBaseUnits: BigUInt(100),
            nativeFee: BigUInt(5_000),
            availableBaseUnits: BigUInt(100),
            nativeAvailableBaseUnits: BigUInt(5_000),
            isNativeCoin: false
        )
        #expect(throws: ThorChainKit.SendError.insufficientBalance) {
            try ThorChainSendHandler.validateAffordability(
                amountBaseUnits: BigUInt(100),
                nativeFee: BigUInt(5_001),
                availableBaseUnits: BigUInt(100),
                nativeAvailableBaseUnits: BigUInt(5_000),
                isNativeCoin: false
            )
        }

        // Unaffordable ThorChainSendData reports canSend == false
        let errorSendData = ThorChainSendData(
            token: atom,
            baseToken: atom,
            quote: nil,
            transactionError: ThorChainKit.SendError.insufficientBalance
        )
        #expect(!errorSendData.canSend)
    }

    @Test func broadcasterAcceptsCosmosBankSendAndRejectsDeposit() throws {
        let atom = Self.atomToken()
        let account = Account(
            id: "cosmos-broadcaster-test",
            level: 0,
            name: "Cosmos",
            type: .cosmosAddress(address: Self.userAddress),
            origin: .restored,
            backedUp: true,
            fileBackedUp: false
        )

        #expect(ThorChainSwapBroadcaster.make(blockchainType: .cosmos, account: account) != nil)
        #expect(try ThorChainSwapBroadcaster.denom(for: atom) == .uatom)

        let cosmosVault = try ThorChainKit.Address(Self.vaultAddress, network: .cosmosMainnet)
        let thorVault = try ThorChainKit.Address(Self.thorAddress, network: .mainnet)
        let memo = "=:BTC.BTC:\(Self.btcDest):27504/1/0"

        try ThorChainSwapBroadcaster.validateExecutable(
            ThorChainExecutable(token: atom, kind: .send(recipient: cosmosVault), amount: 50, memo: memo)
        )

        #expect(throws: SwapBroadcasterError.dataMismatch) {
            try ThorChainSwapBroadcaster.validateExecutable(
                ThorChainExecutable(token: atom, kind: .deposit(asset: .atom), amount: 50, memo: memo)
            )
        }

        #expect(throws: SwapBroadcasterError.dataMismatch) {
            try ThorChainSwapBroadcaster.validateExecutable(
                ThorChainExecutable(token: atom, kind: .send(recipient: thorVault), amount: 50, memo: memo)
            )
        }

        let nonNative = Token(
            coin: Coin(uid: "ibc", name: "IBC", code: "IBC"),
            blockchain: Blockchain(type: .cosmos, name: "Cosmos Hub", explorerUrl: nil),
            type: .thorChainAsset(denom: "ibc/abc"),
            decimals: 6
        )
        #expect(throws: SwapBroadcasterError.dataMismatch) {
            _ = try ThorChainSwapBroadcaster.denom(for: nonNative)
        }
    }

    // MARK: - SwapSuspension & Memo Destination Verification

    @Test func canonicalAssetIdAndSuspensionMatchGaiaAtom() throws {
        let atom = Self.atomToken()
        let btc = Token(
            coin: Coin(uid: "bitcoin", name: "Bitcoin", code: "BTC"),
            blockchain: Blockchain(type: .bitcoin, name: "Bitcoin", explorerUrl: nil),
            type: .native,
            decimals: 8
        )

        #expect(CanonicalAssetId.of(token: atom) == "GAIA.ATOM")
        #expect(CanonicalAssetId.chain(of: "GAIA.ATOM") == "GAIA")

        let chainRule = try SwapSuspension(JSONString: #"{"kind":"chain","side":"sell","chain":"GAIA"}"#)
        let index = SwapSuspensionIndex(byProvider: ["THORCHAIN": [chainRule]])

        #expect(index.isSuspended(providerId: "THORCHAIN", tokenIn: atom, tokenOut: btc))
        #expect(!index.isSuspended(providerId: "THORCHAIN", tokenIn: btc, tokenOut: atom))
    }

    @Test func swapMemoValidatesCosmosDestinationCaseInsensitively() throws {
        try ThorChainSwapMemo.validate(
            "=:GAIA.ATOM:\(Self.userAddress):0/1/0",
            expectedDestination: Self.userAddress,
            blockchainType: .cosmos
        )
        try ThorChainSwapMemo.validate(
            "=:GAIA.ATOM:\(Self.userAddress.uppercased()):0/1/0",
            expectedDestination: Self.userAddress,
            blockchainType: .cosmos
        )
        #expect(throws: ThorChainSwapMemo.ValidationError.destinationMismatch) {
            try ThorChainSwapMemo.validate(
                "=:GAIA.ATOM:Cosmos19rl4cm2hmr8afy4kldpxz3fka4jguq0auqdal4:0/1/0",
                expectedDestination: Self.userAddress,
                blockchainType: .cosmos
            )
        }
        #expect(throws: ThorChainSwapMemo.ValidationError.destinationMismatch) {
            try ThorChainSwapMemo.validate(
                "=:GAIA.ATOM:\(Self.vaultAddress):0/1/0",
                expectedDestination: Self.userAddress,
                blockchainType: .cosmos
            )
        }
    }

    // MARK: - Endpoints, Watch Accounts, Auto-Enable & History

    @Test func cosmosEndpointProviderExposesFourLiveFamiliesWithoutMidgard() throws {
        let configuration = try CosmosEndpointConfigurationProvider().configuration()

        #expect(configuration.value.families.map(\.id) == ["PublicNode", "Polkachu", "Keplr", "LavenderFive"])
        #expect(configuration.value.families.map(\.cosmosRestURL.absoluteString) == [
            "https://cosmos-rest.publicnode.com",
            "https://cosmos-api.polkachu.com",
            "https://lcd-cosmoshub.keplr.app",
            "https://rest.lavenderfive.com/cosmoshub",
        ])
        #expect(configuration.value.families.map(\.cometBftURL.absoluteString) == [
            "https://cosmos-rpc.publicnode.com",
            "https://cosmos-rpc.polkachu.com",
            "https://rpc-cosmoshub.keplr.app",
            "https://rpc.lavenderfive.com/cosmoshub",
        ])
        #expect(configuration.value.midgardURLs.isEmpty)
        #expect(configuration.approvedMainnetHosts == [
            "cosmos-rest.publicnode.com",
            "cosmos-rpc.publicnode.com",
            "cosmos-api.polkachu.com",
            "cosmos-rpc.polkachu.com",
            "lcd-cosmoshub.keplr.app",
            "rpc-cosmoshub.keplr.app",
            "rest.lavenderfive.com",
            "rpc.lavenderfive.com",
        ])

        let endpointManager = ThorChainEndpointManager(
            endpointProvider: CosmosEndpointConfigurationProvider(),
            blockchainType: .cosmos
        )
        #expect(endpointManager.hasEndpointChoice)
        #expect(endpointManager.backup.blockchainTypeId == "cosmos")
        #expect(endpointManager.backup.familyId == "PublicNode")

        // Cross-chain "Keplr" backup must NEVER overwrite another chain's endpoint manager
        let thorEndpointManager = ThorChainEndpointManager(
            endpointProvider: ThorChainEndpointConfigurationProvider(),
            blockchainType: .thorChain
        )
        #expect(try thorEndpointManager.endpointFamily().id == "Rorcual")

        let cosmosKeplrBackup = ThorChainEndpointManager.EndpointBackup(
            familyId: "Keplr",
            blockchainTypeId: BlockchainType.cosmos.uid
        )
        thorEndpointManager.restore(backup: cosmosKeplrBackup)
        #expect(try thorEndpointManager.endpointFamily().id == "Rorcual")

        let thorKeplrBackup = ThorChainEndpointManager.EndpointBackup(
            familyId: "Keplr",
            blockchainTypeId: BlockchainType.thorChain.uid
        )
        endpointManager.restore(backup: thorKeplrBackup)
        #expect(try endpointManager.endpointFamily().id == "PublicNode")

        // Same-chain "Keplr" backup still restores properly
        endpointManager.restore(backup: cosmosKeplrBackup)
        #expect(try endpointManager.endpointFamily().id == "Keplr")
    }

    @Test func cosmosWatchAccountAndAddressParserAreScopedToCosmosOnly() {
        let watchType = AccountType.cosmosAddress(address: Self.userAddress)
        let atomNative = Self.atomToken()
        let cosmosNonNative = Token(
            coin: Coin(uid: "ibc", name: "IBC", code: "IBC"),
            blockchain: Blockchain(type: .cosmos, name: "Cosmos Hub", explorerUrl: nil),
            type: .thorChainAsset(denom: "ibc/abc"),
            decimals: 6
        )
        let runeNative = Token(
            coin: Coin(uid: "thorchain", name: "THORChain", code: "RUNE"),
            blockchain: Blockchain(type: .thorChain, name: "THORChain", explorerUrl: nil),
            type: .native,
            decimals: 8
        )

        #expect(watchType.supports(token: atomNative))
        #expect(!watchType.supports(token: cosmosNonNative))
        #expect(!watchType.supports(token: runeNative))
        #expect(BlockchainType.cosmos.supports(accountType: watchType))
        #expect(!BlockchainType.thorChain.supports(accountType: watchType))
        #expect(!BlockchainType.mayaChain.supports(accountType: watchType))
        #expect(BlockchainType.cosmos.description == "ATOM")
        #expect(BlockchainType.cosmos.blockTime == nil)
        #expect(BlockchainType.cosmos.memoType == .onChainPublic)
        #expect(BlockchainType.cosmos.memoMaxBytes == 250)
        #expect(!BlockchainType.cosmos.memoRidesOpReturn)

        let parserChain = AddressParserChain()
        parserChain.append(handlers: AddressParserFactory.parserChainHandlers(blockchainType: .cosmos))
        var parsed: WalletCore.Address?
        _ = parserChain.handle(address: Self.userAddress.uppercased()).subscribe(onSuccess: { parsed = $0 }, onError: { _ in })
        #expect(parsed?.blockchainType == .cosmos)

        for rejected in [Self.thorAddress, Self.mayaAddress, "not-an-address"] {
            var result: WalletCore.Address?
            _ = parserChain.handle(address: rejected).subscribe(onSuccess: { result = $0 }, onError: { _ in })
            #expect(result == nil, "\(rejected) must not parse as a Cosmos Hub address")
        }
    }

    @Test func cosmosAutoEnableQueriesAlwaysReturnsEmpty() throws {
        let ibcDenom = try ThorChainKit.Denom(rawValue: "ibc/27394FB092D2ECCD56123C74F36E4C1F926001CEADA9CA97EA622B25F41E5EB2")
        let queries = ThorChainKitManager.autoEnableQueries(
            denoms: [.uatom, ibcDenom],
            nativeDenom: .uatom,
            existingTokenTypeIds: [],
            blockchainType: .cosmos
        )
        #expect(queries.isEmpty)
    }

    @Test func cosmosTransactionAdapterAndConverterUseMintscanAndSixDecimals() throws {
        let address = try ThorChainKit.Address(Self.userAddress, network: .cosmosMainnet)
        let endpoints = try ThorChainKit.EndpointConfiguration(
            families: [
                ThorChainKit.EndpointFamilyDescriptor(
                    id: "cosmos-test",
                    cosmosRestURL: URL(string: "https://cosmos-rest.example")!,
                    cometBftURL: URL(string: "https://cosmos-rpc.example")!
                ),
            ],
            midgardURLs: []
        )
        let kit = try ThorChainKit.Kit.instance(
            address: address,
            walletId: "cosmos-tx-test-\(UUID().uuidString)",
            endpoints: endpoints
        )
        let wrapper = ThorChainKitWrapper(thorChainKit: kit, signer: nil)
        let source = TransactionSource(blockchainType: .cosmos, meta: nil)
        let atom = Self.atomToken()
        let txAdapter = ThorChainTransactionsAdapter(
            thorChainKitWrapper: wrapper,
            source: source,
            baseToken: atom,
            coinManager: EmptyCoinManager()
        )

        #expect(txAdapter.explorerTitle == "Mintscan")
        #expect(txAdapter.explorerUrl(transactionHash: "DEAD1234") == "https://www.mintscan.io/cosmos/tx/DEAD1234")

        let converter = ThorChainTransactionConverter(
            source: source,
            baseToken: atom,
            coinManager: EmptyCoinManager(),
            thorChainKitWrapper: wrapper
        )
        let tx = ThorChainKit.Transaction(
            transactionId: ThorChainKit.TransactionID(hash: String(repeating: "B", count: 64))!,
            blockHeight: 20_000_000,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            type: "send",
            status: "success",
            memo: "=:BTC.BTC:\(Self.btcDest)",
            incoming: [
                ThorChainKit.CoinTransfer(address: Self.userAddress, asset: "uatom", amount: BigUInt(50_000_000)),
            ],
            outgoing: [
                ThorChainKit.CoinTransfer(address: Self.vaultAddress, asset: "uatom", amount: BigUInt(50_000_000)),
                ThorChainKit.CoinTransfer(address: Self.userAddress, asset: "ibc/UNKNOWN", amount: BigUInt(1_000_000)),
            ]
        )

        let records = converter.transactionRecords(from: tx)
        #expect(records.count == 2)

        let outgoing = try #require(records.compactMap { $0 as? ThorChainOutgoingTransactionRecord }.first)
        #expect(outgoing.value.token == atom)
        #expect(outgoing.value.value == -50)
        #expect(outgoing.to == Self.vaultAddress)

        let incomingIbc = try #require(records.compactMap { $0 as? ThorChainIncomingTransactionRecord }.first)
        #expect(incomingIbc.value.token == nil)
        #expect(incomingIbc.value.value == 1)
    }

    // MARK: - Helpers

    private static func atomToken() -> Token {
        Token(
            coin: Coin(uid: "cosmos", name: "Cosmos", code: "ATOM"),
            blockchain: Blockchain(type: .cosmos, name: "Cosmos Hub", explorerUrl: nil),
            type: .native,
            decimals: 6
        )
    }
}

private struct EmptyCoinManager: ICoinManager {
    func token(query _: TokenQuery) throws -> Token? { nil }
}

private final class StubThorChainSwapClient: IThorChainSwapClient {
    let isStandardCosmos: Bool
    let quotedNativeFee: BigUInt
    let txHash: String
    private let onQuote: (() -> Void)?
    private(set) var sendCalled = false

    init(
        isStandardCosmos: Bool = true,
        quotedNativeFee: BigUInt,
        txHash: String = "AABB",
        onQuote: (() -> Void)? = nil
    ) {
        self.isStandardCosmos = isStandardCosmos
        self.quotedNativeFee = quotedNativeFee
        self.txHash = txHash
        self.onQuote = onQuote
    }

    func quote(
        kind _: ThorChainExecutable.Kind,
        denom _: ThorChainKit.Denom,
        amount _: ThorChainKit.SendAmount,
        memo _: String
    ) async throws -> ThorChainSwapQuotedTransaction {
        onQuote?()
        return ThorChainSwapQuotedTransaction(nativeFee: quotedNativeFee) {
            self.sendCalled = true
            return BroadcastResult(txHash: self.txHash, trackingHandle: nil)
        }
    }
}

private struct StubCosmosTransferSubProvider: USwapSubProvider {
    let previewResponse: USwapMultiSwapApi.SwapResponse
    let commitResponse: USwapMultiSwapApi.CommitResponse
    let destinationAddress: String

    var info: USwapProviderInfo { .near }
    var syncPublisher: AnyPublisher<Void, Never>? { nil }

    func slippageSupported(tokenIn _: Token, tokenOut _: Token) -> Bool { true }
    func supports(tokenIn _: Token, tokenOut _: Token) -> Bool { true }

    func rate(input _: USwapRateInput) async throws -> USwapRateResult {
        throw USwapMultiSwapProvider.SwapError.noRoutes
    }

    func preview(input _: USwapPreviewInput) async throws -> USwapPreviewResult {
        USwapPreviewResult(response: previewResponse, refundAddress: nil, destinationAddress: destinationAddress)
    }

    func commit(previewToken _: String) async throws -> USwapMultiSwapApi.CommitResponse {
        commitResponse
    }

    func reportSigned(uuid _: String, inboundTxHash _: String) async throws {}
    func validateTrustedProvider(tokenIn _: Token, amountIn _: Decimal) async throws -> Bool? { nil }
    func track(swap: Swap) async throws -> Swap { swap }
}

private final class StubThorChainPreSendAdapter: IThorChainPreSendAdapter {
    let stateSubject = PublishSubject<AdapterState>()
    let balanceSubject = PublishSubject<BalanceData>()
    var balanceState: AdapterState = .synced
    var balanceData: BalanceData
    var fee: Decimal
    var isNativeCoin: Bool
    var runeAvailableBalance: Decimal

    init(balanceData: BalanceData, fee: Decimal, isNativeCoin: Bool, runeAvailableBalance: Decimal) {
        self.balanceData = balanceData
        self.fee = fee
        self.isNativeCoin = isNativeCoin
        self.runeAvailableBalance = runeAvailableBalance
    }

    var balanceStateUpdatedObservable: Observable<AdapterState> { stateSubject.asObservable() }
    var balanceDataUpdatedObservable: Observable<BalanceData> { balanceSubject.asObservable() }
}
