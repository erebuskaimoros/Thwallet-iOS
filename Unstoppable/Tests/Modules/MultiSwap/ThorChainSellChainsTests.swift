import BigInt
import CryptoKit
import Foundation
import HsCryptoKit
import MarketKit
import ObjectMapper
import SolanaKit
import Testing
import TronKit
@testable import WalletCore
import XrpKit

// Cross-platform parity tests for THORChain `thorchain_deposit` sell chains on iOS:
// 1. XRP: local `XrpKit.sendXrp` with XRPL `Memos` (zero kit fork), byte-budget & native-only guards,
//    and `.transfer` remaining strictly `destinationTag`-only.
// 2. SOL: local Legacy Solana wire transaction builder (SystemProgram Transfer + SPL Memo v2) and
//    strict Legacy/V0 validator enforcing zero ALTs, single fee-payer signer, exact transfer & memo.
// 3. TRON: strict protobuf (`raw_data_hex`) + `SHA256(raw_data_hex) == txID` + JSON cross-check for
//    live-shaped `TRON.TRX` (`TransferContract` + `raw_data.data`), `TRON.USDT` (`TriggerSmartContract`
//    `a9059cbb` + `raw_data.data` with omitted `call_value`), and router `depositWithExpiry`, plus
//    `call_value: 0` fee-estimation normalization and `transferIntent == nil` for `.thorchainDeposit`.
struct ThorChainSellChainsTests {
    // MARK: - XRP `thorchain_deposit`

    @Test func xrpThorChainDepositBuildsMemoExecutableAndOmitsDestinationTag() async throws {
        let memo = "=:BTC.BTC:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq:240909"
        let execution = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "XRP",
            inboundAddress: Self.xrpVault,
            memo: memo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let input = Self.makeInput(tokenIn: Self.xrpToken, amountIn: 200, execution: execution)
        let adapter = StubSendXrpAdapter(availableXrpBalance: 500)

        let quote = try await USwapXrpFinalQuoteBuilder.buildThorChainDeposit(
            input: input,
            adapter: adapter,
            network: .mainNet
        )

        #expect(quote.transactionError == nil)
        #expect(quote.canSwap)

        let executable = try #require(quote.executable(tokenIn: Self.xrpToken) as? XrpExecutable)
        #expect(executable.token == Self.xrpToken)
        #expect(executable.address == Self.xrpVault)
        #expect(executable.amount == 200)
        #expect(executable.destinationTag == nil)
        #expect(executable.memo == memo)
    }

    @Test func xrpThorChainDepositEnforcesMemoByteBudgetNativeOnlyAndTagFreeVault() async throws {
        // Exact boundary of XrpKit's 1024-byte XRPL `Memos` cap:
        // 23B framing + 2B VL length (193...12480) + 999B UTF-8 = 1024B (accepted); 1000B = 1025B (rejected).
        let maxValidMemo = String(repeating: "a", count: 999)
        let oversizedMemo = String(repeating: "a", count: 1000)

        #expect(USwapXrpFinalQuoteBuilder.serializedMemosByteCount(memoUtf8Count: 999) == 1024)
        #expect(USwapXrpFinalQuoteBuilder.serializedMemosByteCount(memoUtf8Count: 1000) == 1025)

        let okExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "XRP",
            inboundAddress: Self.xrpVault,
            memo: maxValidMemo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let okValidated = try USwapXrpFinalQuoteBuilder.validatedThorChainDeposit(
            execution: okExec,
            tokenIn: Self.xrpToken,
            amountIn: 10
        )
        #expect(okValidated.inboundAddress == Self.xrpVault)
        #expect(okValidated.memo == maxValidMemo)

        // Oversized memo rejected
        let oversizedExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "XRP",
            inboundAddress: Self.xrpVault,
            memo: oversizedMemo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try USwapXrpFinalQuoteBuilder.validatedThorChainDeposit(execution: oversizedExec, tokenIn: Self.xrpToken, amountIn: 10)
        }

        // Empty / whitespace / untrimmed memos rejected
        for badMemo in ["", "   ", " =:BTC.BTC:bc1qdest", "=:BTC.BTC:bc1qdest\n"] {
            let badExec = USwapMultiSwapApi.Execution.thorchainDeposit(
                chain: "XRP",
                inboundAddress: Self.xrpVault,
                memo: badMemo,
                delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
            )
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try USwapXrpFinalQuoteBuilder.validatedThorChainDeposit(execution: badExec, tokenIn: Self.xrpToken, amountIn: 10)
            }
        }

        // Non-native XRP issued token rejected
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try USwapXrpFinalQuoteBuilder.validatedThorChainDeposit(execution: okExec, tokenIn: Self.xrpIssuedToken, amountIn: 10)
        }

        // Non-positive amount rejected
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try USwapXrpFinalQuoteBuilder.validatedThorChainDeposit(execution: okExec, tokenIn: Self.xrpToken, amountIn: 0)
        }

        // X-address and untrimmed vault addresses rejected directly on `.thorchainDeposit`
        for badInbound in [Self.xrpVaultXAddressWithTag42, " \(Self.xrpVault)", "\(Self.xrpVault) "] {
            let badVaultExec = USwapMultiSwapApi.Execution.thorchainDeposit(
                chain: "XRP",
                inboundAddress: badInbound,
                memo: "=:BTC.BTC:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq",
                delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
            )
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try USwapXrpFinalQuoteBuilder.validatedThorChainDeposit(execution: badVaultExec, tokenIn: Self.xrpToken, amountIn: 50)
            }
        }
        let taggedVaultExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "XRP",
            inboundAddress: Self.xrpVaultXAddressWithTag42,
            memo: "=:BTC.BTC:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq",
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let taggedInput = Self.makeInput(tokenIn: Self.xrpToken, amountIn: 50, execution: taggedVaultExec)
        await #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try await USwapXrpFinalQuoteBuilder.buildThorChainDeposit(
                input: taggedInput,
                adapter: StubSendXrpAdapter(availableXrpBalance: 500),
                network: .mainNet
            )
        }
    }

    @Test func xrpTransferRouteRemainsStrictlyDestinationTagOnly() async throws {
        let adapter = StubSendXrpAdapter(availableXrpBalance: 500)

        // Valid `.transfer` with destinationTag succeeds with `memo == nil`
        let tagExec = USwapMultiSwapApi.Execution.transfer(
            chain: "XRP",
            depositAddress: Self.xrpVault,
            amount: 50,
            attachment: .destinationTag("987654"),
            unsignedTx: nil
        )
        let tagDeposit = USwapFinalQuoteFactory.Input.Deposit(address: Self.xrpVault, attachment: .destinationTag("987654"), isStub: false)
        let tagQuote = try await USwapXrpFinalQuoteBuilder.buildTransfer(
            input: Self.makeInput(tokenIn: Self.xrpToken, amountIn: 50, execution: tagExec, deposit: tagDeposit),
            adapter: adapter,
            deposit: tagDeposit,
            network: .mainNet
        )
        let tagExecutable = try #require(tagQuote.executable(tokenIn: Self.xrpToken) as? XrpExecutable)
        #expect(tagExecutable.destinationTag == 987_654)
        #expect(tagExecutable.memo == nil)

        // `.transfer` carrying a `.text` memo MUST still fail with `AttachmentError.unsupported`
        let textExec = USwapMultiSwapApi.Execution.transfer(
            chain: "XRP",
            depositAddress: Self.xrpVault,
            amount: 50,
            attachment: .text("should-not-ride-transfer"),
            unsignedTx: nil
        )
        let textDeposit = USwapFinalQuoteFactory.Input.Deposit(address: Self.xrpVault, attachment: .text("should-not-ride-transfer"), isStub: false)
        await #expect(throws: USwapMultiSwapApi.Attachment.AttachmentError.unsupported) {
            _ = try await USwapXrpFinalQuoteBuilder.buildTransfer(
                input: Self.makeInput(tokenIn: Self.xrpToken, amountIn: 50, execution: textExec, deposit: textDeposit),
                adapter: adapter,
                deposit: textDeposit,
                network: .mainNet
            )
        }
    }

    // MARK: - SOL `thorchain_deposit`

    @Test func solanaLocalVaultDepositBuilderProducesValidLegacyTxAndPassesKitAndValidator() throws {
        let memo = "=:b:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq:240909/0/2"
        let amount = Decimal(string: "1.25")!
        let expectedLamports: UInt64 = 1_250_000_000

        let execution = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "SOL",
            inboundAddress: Self.solVault,
            memo: memo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )

        let rawTx = try USwapSolanaFinalQuoteBuilder.thorChainDepositTransaction(
            execution: execution,
            tokenIn: Self.solToken,
            amountIn: amount,
            sourceAddress: Self.solWallet
        )

        // Passes strict validator
        try ThorChainSolanaDeposit.validateVaultDeposit(
            rawTransaction: rawTx,
            sourceAddress: Self.solWallet,
            inboundAddress: Self.solVault,
            expectedLamports: expectedLamports,
            expectedMemo: memo
        )

        // Deserializes cleanly through `SolanaKit.SolanaSerializer` and `SolanaKit.Kit.estimateFee`
        let (signatures, message) = try SolanaSerializer.deserialize(transactionData: rawTx)
        #expect(signatures.count == 1)
        #expect(signatures[0] == Data(repeating: 0, count: 64))
        #expect(message.header.numRequiredSignatures == 1)
        #expect(message.header.numReadonlySignedAccounts == 0)
        #expect(message.header.numReadonlyUnsignedAccounts == 2)
        #expect(message.accountKeys.map(\.base58) == [
            Self.solWallet,
            Self.solVault,
            ThorChainSolanaDeposit.systemProgramId,
            ThorChainSolanaDeposit.memoProgramV2Id,
        ])
        #expect(message.recentBlockhash == Data(repeating: 0, count: 32))
        #expect(message.instructions.count == 2)
        #expect(message.addressLookupTables.isEmpty)

        let fee = try SolanaKit.Kit.estimateFee(rawTransaction: rawTx)
        #expect(fee > 0)

        // Long memo (> 127 bytes -> 2-byte compact-u16 length prefix, up to 566 bytes) also builds & validates
        let longMemo = "=:b:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq:" + String(repeating: "9", count: 519)
        #expect(longMemo.utf8.count == 566)
        let longTx = try ThorChainSolanaDeposit.buildVaultDepositTransaction(
            sourceAddress: Self.solWallet,
            inboundAddress: Self.solVault,
            lamports: expectedLamports,
            memo: longMemo
        )
        try ThorChainSolanaDeposit.validateVaultDeposit(
            rawTransaction: longTx,
            sourceAddress: Self.solWallet,
            inboundAddress: Self.solVault,
            expectedLamports: expectedLamports,
            expectedMemo: longMemo
        )
    }

    @Test func solanaValidatorAcceptsComputeBudgetMemoV1AndAltFreeV0Transactions() throws {
        let memo = "=:BTC.BTC:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq"
        let lamports: UInt64 = 2_000_000_000

        // Server-style Legacy tx: ComputeBudget + SystemProgram Transfer + Memo v1 (0 accounts)
        let computeBudgetIx = Self.solInstruction(programIdIndex: 2, accounts: [], data: [2, 0x40, 0x0d, 0x03, 0x00])
        let transferIx = Self.solInstruction(programIdIndex: 3, accounts: [0, 1], data: Self.solTransferData(lamports: lamports))
        let memoV1Ix = Self.solInstruction(programIdIndex: 4, accounts: [], data: Array(memo.utf8))
        let legacyServerTx = try Self.makeSolanaTx(
            versionedV0: false,
            accountKeys: [
                Self.solWallet,
                Self.solVault,
                ThorChainSolanaDeposit.computeBudgetProgramId,
                ThorChainSolanaDeposit.systemProgramId,
                ThorChainSolanaDeposit.memoProgramV1Id,
            ],
            readonlyUnsignedCount: 3,
            instructions: [computeBudgetIx, transferIx, memoV1Ix]
        )

        let serverExecution = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "SOL",
            inboundAddress: Self.solVault,
            memo: memo,
            delivery: .init(
                kind: "solana",
                router: nil,
                approval: nil,
                shieldedMemoAddress: nil,
                unsignedTx: .init(
                    kind: "solana",
                    json: [:],
                    innerTx: nil,
                    message: legacyServerTx.base64EncodedString(),
                    psbt: nil,
                    xdr: nil
                )
            )
        )
        let validatedServerTx = try USwapSolanaFinalQuoteBuilder.thorChainDepositTransaction(
            execution: serverExecution,
            tokenIn: Self.solToken,
            amountIn: 2,
            sourceAddress: Self.solWallet
        )
        #expect(validatedServerTx == legacyServerTx)

        // Versioned V0 transaction with 0 Address Lookup Tables is accepted
        let v0NoAltTx = try Self.makeSolanaTx(
            versionedV0: true,
            accountKeys: [
                Self.solWallet,
                Self.solVault,
                ThorChainSolanaDeposit.systemProgramId,
                ThorChainSolanaDeposit.memoProgramV2Id,
            ],
            readonlyUnsignedCount: 2,
            instructions: [
                Self.solInstruction(programIdIndex: 2, accounts: [0, 1], data: Self.solTransferData(lamports: lamports)),
                Self.solInstruction(programIdIndex: 3, accounts: [0], data: Array(memo.utf8)),
            ],
            altCount: 0
        )
        try ThorChainSolanaDeposit.validateVaultDeposit(
            rawTransaction: v0NoAltTx,
            sourceAddress: Self.solWallet,
            inboundAddress: Self.solVault,
            expectedLamports: lamports,
            expectedMemo: memo
        )
    }

    @Test func solanaValidatorRejectsAltExtraInstructionsAndTamperedFields() throws {
        let memo = "=:BTC.BTC:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq"
        let lamports: UInt64 = 1_000_000_000
        let transferIx = Self.solInstruction(programIdIndex: 2, accounts: [0, 1], data: Self.solTransferData(lamports: lamports))
        let memoIx = Self.solInstruction(programIdIndex: 3, accounts: [0], data: Array(memo.utf8))
        let baseKeys = [
            Self.solWallet,
            Self.solVault,
            ThorChainSolanaDeposit.systemProgramId,
            ThorChainSolanaDeposit.memoProgramV2Id,
        ]

        // 1. V0 with non-empty Address Lookup Table MUST be rejected
        let v0WithAlt = try Self.makeSolanaTx(
            versionedV0: true,
            accountKeys: baseKeys,
            readonlyUnsignedCount: 2,
            instructions: [transferIx, memoIx],
            altCount: 1
        )
        // 2. Wrong fee payer (accountKeys[0] != sourceAddress)
        let wrongFeePayer = try Self.makeSolanaTx(
            versionedV0: false,
            accountKeys: [Self.solAttacker, Self.solVault, ThorChainSolanaDeposit.systemProgramId, ThorChainSolanaDeposit.memoProgramV2Id],
            readonlyUnsignedCount: 2,
            instructions: [transferIx, memoIx]
        )
        // 3. Wrong vault recipient
        let wrongVault = try Self.makeSolanaTx(
            versionedV0: false,
            accountKeys: [Self.solWallet, Self.solAttacker, ThorChainSolanaDeposit.systemProgramId, ThorChainSolanaDeposit.memoProgramV2Id],
            readonlyUnsignedCount: 2,
            instructions: [transferIx, memoIx]
        )
        // 4. Wrong lamports
        let wrongAmount = try Self.makeSolanaTx(
            versionedV0: false,
            accountKeys: baseKeys,
            readonlyUnsignedCount: 2,
            instructions: [
                Self.solInstruction(programIdIndex: 2, accounts: [0, 1], data: Self.solTransferData(lamports: lamports + 1)),
                memoIx,
            ]
        )
        // 5. Tampered memo
        let wrongMemo = try Self.makeSolanaTx(
            versionedV0: false,
            accountKeys: baseKeys,
            readonlyUnsignedCount: 2,
            instructions: [
                transferIx,
                Self.solInstruction(programIdIndex: 3, accounts: [0], data: Array("=:BTC.BTC:bc1qattacker".utf8)),
            ]
        )
        // 6. Extra transfer instruction (draining funds twice)
        let extraTransfer = try Self.makeSolanaTx(
            versionedV0: false,
            accountKeys: baseKeys,
            readonlyUnsignedCount: 2,
            instructions: [transferIx, transferIx, memoIx]
        )
        // 7. Extra disallowed program instruction (SPL Token program)
        let disallowedProgram = try Self.makeSolanaTx(
            versionedV0: false,
            accountKeys: baseKeys + [Self.solSplTokenProgram],
            readonlyUnsignedCount: 3,
            instructions: [
                transferIx,
                memoIx,
                Self.solInstruction(programIdIndex: 4, accounts: [0, 1], data: [3, 1, 0, 0, 0, 0, 0, 0, 0]),
            ]
        )
        // 8. Multiple required signatures
        let multiSig = try Self.makeSolanaTx(
            versionedV0: false,
            sigCount: 2,
            numRequiredSignatures: 2,
            accountKeys: baseKeys,
            readonlyUnsignedCount: 2,
            instructions: [transferIx, memoIx]
        )
        // 9. Trailing garbage byte
        var withTrailingByte = try ThorChainSolanaDeposit.buildVaultDepositTransaction(
            sourceAddress: Self.solWallet,
            inboundAddress: Self.solVault,
            lamports: lamports,
            memo: memo
        )
        withTrailingByte.append(0xFF)

        for badTx in [v0WithAlt, wrongFeePayer, wrongVault, wrongAmount, wrongMemo, extraTransfer, disallowedProgram, multiSig, withTrailingByte] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                try ThorChainSolanaDeposit.validateVaultDeposit(
                    rawTransaction: badTx,
                    sourceAddress: Self.solWallet,
                    inboundAddress: Self.solVault,
                    expectedLamports: lamports,
                    expectedMemo: memo
                )
            }
        }

        // SPL token refused on `.thorchainDeposit`
        let solExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "SOL",
            inboundAddress: Self.solVault,
            memo: memo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try USwapSolanaFinalQuoteBuilder.thorChainDepositTransaction(
                execution: solExec,
                tokenIn: Self.splUsdcToken,
                amountIn: 10,
                sourceAddress: Self.solWallet
            )
        }

        // Fractional lamport and UInt64 overflow rejected
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try ThorChainSolanaDeposit.exactLamports(from: Decimal(string: "0.0000000005")!)
        }
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try ThorChainSolanaDeposit.exactLamports(from: Decimal(string: "18446744073.709551616")!)
        }
        // Oversized memo (> 566 bytes) rejected
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try ThorChainSolanaDeposit.buildVaultDepositTransaction(
                sourceAddress: Self.solWallet,
                inboundAddress: Self.solVault,
                lamports: lamports,
                memo: String(repeating: "x", count: 567)
            )
        }
    }

    @Test func solanaValidatorEnforcesComputeBudgetCapExactUtf8MemoAndAllowedAccounts() throws {
        let memo = "=:BTC.BTC:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq"
        let lamports: UInt64 = 1_000_000_000
        let cbKeys = [
            Self.solWallet,
            Self.solVault,
            ThorChainSolanaDeposit.computeBudgetProgramId,
            ThorChainSolanaDeposit.systemProgramId,
            ThorChainSolanaDeposit.memoProgramV2Id,
        ]
        let tIx = Self.solInstruction(programIdIndex: 3, accounts: [0, 1], data: Self.solTransferData(lamports: lamports))
        let mIx = Self.solInstruction(programIdIndex: 4, accounts: [0], data: Array(memo.utf8))

        func cuLimitIx(_ units: UInt32) -> (UInt8, [UInt8], [UInt8]) {
            var data: [UInt8] = [2]
            var le = units.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            return Self.solInstruction(programIdIndex: 2, accounts: [], data: data)
        }
        func cuPriceIx(_ price: UInt64) -> (UInt8, [UInt8], [UInt8]) {
            var data: [UInt8] = [3]
            var le = price.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            return Self.solInstruction(programIdIndex: 2, accounts: [], data: data)
        }

        // Exact 0.1 SOL priority fee boundary passes: 100_000 CU * 1_000_000_000 microLamports = 10^14 microLamports = 0.1 SOL
        let exactCapTx = try Self.makeSolanaTx(
            versionedV0: false,
            accountKeys: cbKeys,
            readonlyUnsignedCount: 3,
            instructions: [cuLimitIx(100_000), cuPriceIx(1_000_000_000), tIx, mIx]
        )
        try ThorChainSolanaDeposit.validateVaultDeposit(
            rawTransaction: exactCapTx,
            sourceAddress: Self.solWallet,
            inboundAddress: Self.solVault,
            expectedLamports: lamports,
            expectedMemo: memo
        )

        // ComputeBudget abuse rejections:
        let lonePrice = try Self.makeSolanaTx(versionedV0: false, accountKeys: cbKeys, readonlyUnsignedCount: 3, instructions: [cuPriceIx(1_000), tIx, mIx])
        let overCapFee = try Self.makeSolanaTx(versionedV0: false, accountKeys: cbKeys, readonlyUnsignedCount: 3, instructions: [cuLimitIx(100_000), cuPriceIx(1_000_000_001), tIx, mIx])
        let msbPrice = try Self.makeSolanaTx(versionedV0: false, accountKeys: cbKeys, readonlyUnsignedCount: 3, instructions: [cuLimitIx(1), cuPriceIx(UInt64(Int64.max) + 1), tIx, mIx])
        let zeroLimit = try Self.makeSolanaTx(versionedV0: false, accountKeys: cbKeys, readonlyUnsignedCount: 3, instructions: [cuLimitIx(0), tIx, mIx])
        let overMaxLimit = try Self.makeSolanaTx(versionedV0: false, accountKeys: cbKeys, readonlyUnsignedCount: 3, instructions: [cuLimitIx(1_400_001), tIx, mIx])
        let duplicateLimit = try Self.makeSolanaTx(versionedV0: false, accountKeys: cbKeys, readonlyUnsignedCount: 3, instructions: [cuLimitIx(100_000), cuLimitIx(100_000), tIx, mIx])
        let disallowedDisc0 = try Self.makeSolanaTx(versionedV0: false, accountKeys: cbKeys, readonlyUnsignedCount: 3, instructions: [Self.solInstruction(programIdIndex: 2, accounts: [], data: [0, 1, 0, 0, 0, 1, 0, 0, 0]), tIx, mIx])
        let disallowedDisc1 = try Self.makeSolanaTx(versionedV0: false, accountKeys: cbKeys, readonlyUnsignedCount: 3, instructions: [Self.solInstruction(programIdIndex: 2, accounts: [], data: [1, 0, 0, 1, 0]), tIx, mIx])
        let disallowedDisc4 = try Self.makeSolanaTx(versionedV0: false, accountKeys: cbKeys, readonlyUnsignedCount: 3, instructions: [Self.solInstruction(programIdIndex: 2, accounts: [], data: [4, 0, 0, 1, 0]), tIx, mIx])
        // Extra unreferenced account key (even read-only) rejected
        let extraAccount = try Self.makeSolanaTx(
            versionedV0: false,
            accountKeys: [Self.solWallet, Self.solVault, ThorChainSolanaDeposit.systemProgramId, ThorChainSolanaDeposit.memoProgramV2Id, Self.solAttacker],
            readonlyUnsignedCount: 3,
            instructions: [
                Self.solInstruction(programIdIndex: 2, accounts: [0, 1], data: Self.solTransferData(lamports: lamports)),
                Self.solInstruction(programIdIndex: 3, accounts: [0], data: Array(memo.utf8)),
            ]
        )

        for badTx in [lonePrice, overCapFee, msbPrice, zeroLimit, overMaxLimit, duplicateLimit, disallowedDisc0, disallowedDisc1, disallowedDisc4, extraAccount] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                try ThorChainSolanaDeposit.validateVaultDeposit(
                    rawTransaction: badTx,
                    sourceAddress: Self.solWallet,
                    inboundAddress: Self.solVault,
                    expectedLamports: lamports,
                    expectedMemo: memo
                )
            }
        }

        // Exact UTF-8 byte comparison: NFD memo bytes MUST NOT match NFC expected memo
        let nfcMemo = "=:b:caf\u{00E9}"
        let nfdMemo = "=:b:cafe\u{0301}"
        #expect(nfcMemo == nfdMemo) // Swift String canonical equivalence is true
        #expect(Array(nfcMemo.utf8) != Array(nfdMemo.utf8))
        let nfdTx = try ThorChainSolanaDeposit.buildVaultDepositTransaction(
            sourceAddress: Self.solWallet,
            inboundAddress: Self.solVault,
            lamports: lamports,
            memo: nfdMemo
        )
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            try ThorChainSolanaDeposit.validateVaultDeposit(
                rawTransaction: nfdTx,
                sourceAddress: Self.solWallet,
                inboundAddress: Self.solVault,
                expectedLamports: lamports,
                expectedMemo: nfcMemo
            )
        }
    }

    // MARK: - TRON `thorchain_deposit`

    @Test func tronValidatesLiveShapedNativeTrxTransferContractWithTopLevelMemo() throws {
        let memo = "=:b:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq:240909"
        let owner = try TronKit.Address(address: Self.tronOwner)
        let vault = try TronKit.Address(address: Self.tronVault)
        let amountSun: Int64 = 1_000_000_000 // 1000 TRX

        let json = Self.makeTronTransferTxJson(
            owner: owner.raw,
            to: vault.raw,
            amountSun: amountSun,
            memo: memo
        )
        let execution = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "TRON",
            inboundAddress: Self.tronVault,
            memo: memo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )

        let validated = try ThorChainTronDeposit.validateVaultDeposit(
            jsonObject: json,
            execution: execution,
            tokenIn: Self.trxToken,
            amountIn: 1000,
            ownerAddress: owner
        )
        #expect(!validated.requiresFeeCallValueNormalization)
        #expect(validated.txID == Data(SHA256.hash(data: validated.rawDataHex)))
    }

    @Test func tronValidatesLiveShapedTrc20DirectTransferWithOmittedCallValueAndNormalizesFeeCopyOnly() throws {
        let memo = "=:b:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq:240909"
        let owner = try TronKit.Address(address: Self.tronOwner)
        let vault = try TronKit.Address(address: Self.tronVault)
        let usdt = try TronKit.Address(address: Self.tronUsdtContract)
        let amountRaw = BigUInt(200_000_000) // 200 USDT (6 decimals)
        let calldata = Self.encodeTrc20Transfer(recipient20: vault.nonPrefixed, amount: amountRaw)

        // Live `api.thorchain.org/v3` omits `"call_value"` on `TRON.USDT` `TriggerSmartContract`!
        let json = Self.makeTronTriggerSmartContractTxJson(
            owner: owner.raw,
            contract: usdt.raw,
            callValue: 0,
            includeJsonCallValue: false,
            calldata: calldata,
            topLevelMemo: memo
        )
        let execution = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "TRON",
            inboundAddress: Self.tronVault,
            memo: memo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )

        let validated = try ThorChainTronDeposit.validateVaultDeposit(
            jsonObject: json,
            execution: execution,
            tokenIn: Self.tronUsdtToken,
            amountIn: 200,
            ownerAddress: owner
        )
        #expect(validated.requiresFeeCallValueNormalization)

        // Normalized copy injects `"call_value": 0` for `TronKit@1.5.2` fee estimation without mutating original JSON
        let normalized = ThorChainTronDeposit.normalizingMissingCallValueForFeeEstimation(json)
        let origValue = (((json["raw_data"] as? [String: Any])?["contract"] as? [[String: Any]])?.first?["parameter"] as? [String: Any])?["value"] as? [String: Any]
        let normValue = (((normalized["raw_data"] as? [String: Any])?["contract"] as? [[String: Any]])?.first?["parameter"] as? [String: Any])?["value"] as? [String: Any]
        #expect(origValue?["call_value"] == nil)
        #expect((normValue?["call_value"] as? Int) == 0)

        // `TriggerSmartContract.parse(contract:)` parses the normalized fee-estimation contract cleanly
        let normalizedContract = (normalized["raw_data"] as? [String: Any])?["contract"]
        let parsedContract = try #require(try TriggerSmartContract.parse(contract: normalizedContract))
        #expect(parsedContract.ownTransaction(ownAddress: owner))

        // Original CreatedTransactionResponse preserves `raw_data.data` memo verbatim
        let created = try Mapper<CreatedTransactionResponse>().map(JSON: json)
        #expect(created.txID == validated.txID)
        #expect(created.rawDataHex == validated.rawDataHex)
        #expect((created.rawDataMap["data"] as? String) == Data(memo.utf8).map { String(format: "%02x", $0) }.joined())
    }

    @Test func tronValidatesRouterDepositWithExpiryForTrc20AndNativeTrx() throws {
        let memo = "=:BTC.BTC:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq:240909"
        let owner = try TronKit.Address(address: Self.tronOwner)
        let vault = try TronKit.Address(address: Self.tronVault)
        let router = try TronKit.Address(address: Self.tronRouter)
        let usdt = try TronKit.Address(address: Self.tronUsdtContract)
        let execution = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "TRON",
            inboundAddress: Self.tronVault,
            memo: memo,
            delivery: .init(kind: "tron", router: Self.tronRouter, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )

        // TRC-20 via router `depositWithExpiry` (`call_value == 0`)
        let tokenCalldata = Self.encodeDepositWithExpiry(
            vault20: vault.nonPrefixed,
            asset20: usdt.nonPrefixed,
            amount: BigUInt(250_000_000),
            memo: memo
        )
        let tokenJson = Self.makeTronTriggerSmartContractTxJson(
            owner: owner.raw,
            contract: router.raw,
            callValue: 0,
            includeJsonCallValue: true,
            calldata: tokenCalldata,
            topLevelMemo: nil
        )
        let tokenValidated = try ThorChainTronDeposit.validateVaultDeposit(
            jsonObject: tokenJson,
            execution: execution,
            tokenIn: Self.tronUsdtToken,
            amountIn: 250,
            ownerAddress: owner
        )
        #expect(!tokenValidated.requiresFeeCallValueNormalization)

        // Native TRX via router `depositWithExpiry` (`asset == 0x00..00`, `call_value == amount`)
        let nativeCalldata = Self.encodeDepositWithExpiry(
            vault20: vault.nonPrefixed,
            asset20: Data(repeating: 0, count: 20),
            amount: BigUInt(500_000_000),
            memo: memo
        )
        let nativeJson = Self.makeTronTriggerSmartContractTxJson(
            owner: owner.raw,
            contract: router.raw,
            callValue: 500_000_000,
            includeJsonCallValue: true,
            calldata: nativeCalldata,
            topLevelMemo: nil
        )
        _ = try ThorChainTronDeposit.validateVaultDeposit(
            jsonObject: nativeJson,
            execution: execution,
            tokenIn: Self.trxToken,
            amountIn: 500,
            ownerAddress: owner
        )
    }

    @Test func tronRejectsTamperedTxIdProtobufMismatchAddressesAmountsMemoAndVisibleTrue() throws {
        let memo = "=:b:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq:240909"
        let owner = try TronKit.Address(address: Self.tronOwner)
        let vault = try TronKit.Address(address: Self.tronVault)
        let attacker = try TronKit.Address(address: Self.tronAttacker)
        let usdt = try TronKit.Address(address: Self.tronUsdtContract)
        let trxExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "TRON",
            inboundAddress: Self.tronVault,
            memo: memo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )

        let validTrx = Self.makeTronTransferTxJson(owner: owner.raw, to: vault.raw, amountSun: 1_000_000_000, memo: memo)

        // 1. Tampered txID (SHA256(raw_data_hex) != txID)
        var badTxId = validTrx
        badTxId["txID"] = String(repeating: "00", count: 32)

        // 2. Protobuf vs JSON mismatch: JSON looks clean, but signed `raw_data_hex` + `txID` pay attacker!
        let attackerProto = Self.encodeTronRawTransfer(owner: owner.raw, to: attacker.raw, amount: 1_000_000_000, memo: memo)
        var splitBrain = validTrx
        splitBrain["raw_data_hex"] = Self.hex(attackerProto)
        splitBrain["txID"] = Self.hex(Data(SHA256.hash(data: attackerProto)))

        // 3. `visible: true` rejected
        var visibleTrue = validTrx
        visibleTrue["visible"] = true

        // 4. Wrong owner_address
        let wrongOwner = Self.makeTronTransferTxJson(owner: attacker.raw, to: vault.raw, amountSun: 1_000_000_000, memo: memo)

        // 5. Wrong to_address
        let wrongVault = Self.makeTronTransferTxJson(owner: owner.raw, to: attacker.raw, amountSun: 1_000_000_000, memo: memo)

        // 6. Wrong amount
        let wrongAmount = Self.makeTronTransferTxJson(owner: owner.raw, to: vault.raw, amountSun: 2_000_000_000, memo: memo)

        // 7. Tampered memo in `raw_data.data`
        let wrongMemo = Self.makeTronTransferTxJson(owner: owner.raw, to: vault.raw, amountSun: 1_000_000_000, memo: "=:b:bc1qattacker")

        // 8. Missing memo in `raw_data.data`
        let missingMemo = Self.makeTronTransferTxJson(owner: owner.raw, to: vault.raw, amountSun: 1_000_000_000, memo: nil)

        for badJson in [badTxId, splitBrain, visibleTrue, wrongOwner, wrongVault, wrongAmount, wrongMemo, missingMemo] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try ThorChainTronDeposit.validateVaultDeposit(
                    jsonObject: badJson,
                    execution: trxExec,
                    tokenIn: Self.trxToken,
                    amountIn: 1000,
                    ownerAddress: owner
                )
            }
        }

        // TRC-20 specific rejections:
        let usdtCalldata = Self.encodeTrc20Transfer(recipient20: vault.nonPrefixed, amount: BigUInt(200_000_000))
        // 9. Non-zero call_value on TRC-20 swap
        let nonZeroCallValue = Self.makeTronTriggerSmartContractTxJson(
            owner: owner.raw,
            contract: usdt.raw,
            callValue: 1,
            includeJsonCallValue: true,
            calldata: usdtCalldata,
            topLevelMemo: memo
        )
        // 10. Wrong TRC-20 recipient in `transfer(address,uint256)` calldata
        let wrongTrc20Recipient = Self.makeTronTriggerSmartContractTxJson(
            owner: owner.raw,
            contract: usdt.raw,
            callValue: 0,
            includeJsonCallValue: false,
            calldata: Self.encodeTrc20Transfer(recipient20: attacker.nonPrefixed, amount: BigUInt(200_000_000)),
            topLevelMemo: memo
        )
        // 11. Wrong TRC-20 contract address
        let wrongTrc20Contract = Self.makeTronTriggerSmartContractTxJson(
            owner: owner.raw,
            contract: attacker.raw,
            callValue: 0,
            includeJsonCallValue: false,
            calldata: usdtCalldata,
            topLevelMemo: memo
        )
        // 12. `TransferContract` submitted for a TRC-20 swap
        for badTrc20 in [nonZeroCallValue, wrongTrc20Recipient, wrongTrc20Contract, validTrx] {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try ThorChainTronDeposit.validateVaultDeposit(
                    jsonObject: badTrc20,
                    execution: trxExec,
                    tokenIn: Self.tronUsdtToken,
                    amountIn: 200,
                    ownerAddress: owner
                )
            }
        }
    }

    @Test func tronRejectsProtobufSmugglingDuplicateFieldsHeaderDivergenceUnicodeAndAbiOverlap() throws {
        let memo = "=:b:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq:240909"
        let owner = try TronKit.Address(address: Self.tronOwner)
        let vault = try TronKit.Address(address: Self.tronVault)
        let router = try TronKit.Address(address: Self.tronRouter)
        let attacker = try TronKit.Address(address: Self.tronAttacker)
        let usdt = try TronKit.Address(address: Self.tronUsdtContract)
        let trxExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "TRON",
            inboundAddress: Self.tronVault,
            memo: memo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let baseTrx = Self.makeTronTransferTxJson(owner: owner.raw, to: vault.raw, amountSun: 1_000_000_000, memo: memo)

        func withRawProto(_ proto: Data, mutatingJson: ((inout [String: Any]) -> Void)? = nil) -> [String: Any] {
            var copy = baseTrx
            copy["raw_data_hex"] = Self.hex(proto)
            copy["txID"] = Self.hex(Data(SHA256.hash(data: proto)))
            mutatingJson?(&copy)
            return copy
        }

        // 1. 32-bit tag truncation smuggling inside TransferContract: `(1 << 32) | ((2 << 3) | 2)` + attacker to_address
        var smuggledTransferPayload = Data()
        smuggledTransferPayload.append(Self.protoBytesField(1, owner.raw))
        smuggledTransferPayload.append(Self.protoBytesField(2, vault.raw))
        smuggledTransferPayload.append(Self.protoVarintField(3, 1_000_000_000))
        smuggledTransferPayload.append(Self.protoVarint((UInt64(1) << 32) | ((2 << 3) | 2)))
        smuggledTransferPayload.append(Self.protoVarint(UInt64(attacker.raw.count)))
        smuggledTransferPayload.append(attacker.raw)
        let smuggledTransferProto = Self.wrapTronRaw(contractType: 1, typeUrl: "type.googleapis.com/protocol.TransferContract", innerPayload: smuggledTransferPayload, memo: memo)

        // 2. 32-bit tag truncation smuggling a 2nd Contract in Transaction.raw: `(1 << 32) | ((11 << 3) | 2)`
        var smuggledRawProto = Self.encodeTronRawTransfer(owner: owner.raw, to: vault.raw, amount: 1_000_000_000, memo: memo)
        smuggledRawProto.append(Self.protoVarint((UInt64(1) << 32) | ((11 << 3) | 2)))
        smuggledRawProto.append(Self.protoVarint(0))

        // 3. Unknown field in TransferContract (field 99)
        var unknownFieldPayload = Data()
        unknownFieldPayload.append(Self.protoBytesField(1, owner.raw))
        unknownFieldPayload.append(Self.protoBytesField(2, vault.raw))
        unknownFieldPayload.append(Self.protoVarintField(3, 1_000_000_000))
        unknownFieldPayload.append(Self.protoVarintField(99, 1))
        let unknownFieldProto = Self.wrapTronRaw(contractType: 1, typeUrl: "type.googleapis.com/protocol.TransferContract", innerPayload: unknownFieldPayload, memo: memo)

        // 4. Duplicate singular field in TransferContract (two `to_address` fields)
        var dupFieldPayload = Data()
        dupFieldPayload.append(Self.protoBytesField(1, owner.raw))
        dupFieldPayload.append(Self.protoBytesField(2, attacker.raw))
        dupFieldPayload.append(Self.protoBytesField(2, vault.raw))
        dupFieldPayload.append(Self.protoVarintField(3, 1_000_000_000))
        let dupFieldProto = Self.wrapTronRaw(contractType: 1, typeUrl: "type.googleapis.com/protocol.TransferContract", innerPayload: dupFieldPayload, memo: memo)

        // 5. Duplicate field 10 (`data`) in Transaction.raw
        var dupRawDataProto = Self.encodeTronRawTransfer(owner: owner.raw, to: vault.raw, amount: 1_000_000_000, memo: memo)
        dupRawDataProto.append(Self.protoBytesField(10, Data(memo.utf8)))

        // 6. Contract.type > Int32.max truncation (`(1 << 32) | 1`)
        var validTransferPayload = Data()
        validTransferPayload.append(Self.protoBytesField(1, owner.raw))
        validTransferPayload.append(Self.protoBytesField(2, vault.raw))
        validTransferPayload.append(Self.protoVarintField(3, 1_000_000_000))
        let truncatedTypeProto = Self.wrapTronRaw(contractType: (UInt64(1) << 32) | 1, typeUrl: "type.googleapis.com/protocol.TransferContract", innerPayload: validTransferPayload, memo: memo)

        // 7. Omitted `"visible"` rejected
        var omittedVisible = baseTrx
        omittedVisible.removeValue(forKey: "visible")

        // 8. Top-level `"Error"` rejected
        var topLevelError = baseTrx
        topLevelError["Error"] = "CONTRACT_VALIDATE_ERROR"

        // 9. JSON `Permission_id: 2` rejected
        var jsonPermissionId = baseTrx
        if var rd = jsonPermissionId["raw_data"] as? [String: Any],
           var contracts = rd["contract"] as? [[String: Any]]
        {
            contracts[0]["Permission_id"] = 2
            rd["contract"] = contracts
            jsonPermissionId["raw_data"] = rd
        }

        // 10. Non-empty JSON `raw_data.auths` & `raw_data.scripts` rejected
        var jsonAuths = baseTrx
        if var rd = jsonAuths["raw_data"] as? [String: Any] {
            rd["auths"] = [["account": ["address": attacker.hex]]]
            jsonAuths["raw_data"] = rd
        }
        var jsonScripts = baseTrx
        if var rd = jsonScripts["raw_data"] as? [String: Any] {
            rd["scripts"] = "deadbeef"
            jsonScripts["raw_data"] = rd
        }

        // 11. JSON-vs-protobuf `fee_limit` / `expiration` divergence rejected
        var badFeeLimitJson = baseTrx
        if var rd = badFeeLimitJson["raw_data"] as? [String: Any] {
            rd["fee_limit"] = 999_999_999
            badFeeLimitJson["raw_data"] = rd
        }
        var badExpirationJson = baseTrx
        if var rd = badExpirationJson["raw_data"] as? [String: Any] {
            rd["expiration"] = 1_796_941_999_000
            badExpirationJson["raw_data"] = rd
        }

        let badTrxCases: [[String: Any]] = [
            withRawProto(smuggledTransferProto),
            withRawProto(smuggledRawProto),
            withRawProto(unknownFieldProto),
            withRawProto(dupFieldProto),
            withRawProto(dupRawDataProto),
            withRawProto(truncatedTypeProto),
            omittedVisible,
            topLevelError,
            jsonPermissionId,
            jsonAuths,
            jsonScripts,
            badFeeLimitJson,
            badExpirationJson,
        ]
        for badJson in badTrxCases {
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try ThorChainTronDeposit.validateVaultDeposit(
                    jsonObject: badJson,
                    execution: trxExec,
                    tokenIn: Self.trxToken,
                    amountIn: 1000,
                    ownerAddress: owner
                )
            }
        }

        // 12. NFC vs NFD UTF-8 memo byte mismatch rejected on TRON
        let nfcMemo = "=:b:caf\u{00E9}"
        let nfdMemo = "=:b:cafe\u{0301}"
        let nfcExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "TRON",
            inboundAddress: Self.tronVault,
            memo: nfcMemo,
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let nfdTxJson = Self.makeTronTransferTxJson(owner: owner.raw, to: vault.raw, amountSun: 1_000_000_000, memo: nfdMemo)
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try ThorChainTronDeposit.validateVaultDeposit(
                jsonObject: nfdTxJson,
                execution: nfcExec,
                tokenIn: Self.trxToken,
                amountIn: 1000,
                ownerAddress: owner
            )
        }

        // 13. `depositWithExpiry` overlapping `memoOffset` (< 160 or unaligned) & non-zero upper ABI address bytes rejected
        let routerExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "TRON",
            inboundAddress: Self.tronVault,
            memo: memo,
            delivery: .init(kind: "tron", router: Self.tronRouter, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let overlappingOffsetCalldata = Self.encodeDepositWithExpiry(
            vault20: vault.nonPrefixed,
            asset20: usdt.nonPrefixed,
            amount: BigUInt(250_000_000),
            memo: memo,
            memoOffset: 64
        )
        let unalignedOffsetCalldata = Self.encodeDepositWithExpiry(
            vault20: vault.nonPrefixed,
            asset20: usdt.nonPrefixed,
            amount: BigUInt(250_000_000),
            memo: memo,
            memoOffset: 164
        )
        var dirtyUpperTrc20 = Self.encodeTrc20Transfer(recipient20: vault.nonPrefixed, amount: BigUInt(200_000_000))
        dirtyUpperTrc20[4] = 0x01 // non-zero upper 12 bytes in recipient address word

        for badRouterCalldata in [overlappingOffsetCalldata, unalignedOffsetCalldata] {
            let badJson = Self.makeTronTriggerSmartContractTxJson(
                owner: owner.raw,
                contract: router.raw,
                callValue: 0,
                includeJsonCallValue: true,
                calldata: badRouterCalldata,
                topLevelMemo: nil
            )
            #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
                _ = try ThorChainTronDeposit.validateVaultDeposit(
                    jsonObject: badJson,
                    execution: routerExec,
                    tokenIn: Self.tronUsdtToken,
                    amountIn: 250,
                    ownerAddress: owner
                )
            }
        }

        let dirtyUpperJson = Self.makeTronTriggerSmartContractTxJson(
            owner: owner.raw,
            contract: usdt.raw,
            callValue: 0,
            includeJsonCallValue: false,
            calldata: dirtyUpperTrc20,
            topLevelMemo: memo
        )
        #expect(throws: USwapMultiSwapProvider.SwapError.invalidTransactionData) {
            _ = try ThorChainTronDeposit.validateVaultDeposit(
                jsonObject: dirtyUpperJson,
                execution: trxExec,
                tokenIn: Self.tronUsdtToken,
                amountIn: 200,
                ownerAddress: owner
            )
        }
    }

    @Test func tronTransferIntentIsNilForThorChainDepositAndPopulatedForTransfer() throws {
        let depositExec = USwapMultiSwapApi.Execution.thorchainDeposit(
            chain: "TRON",
            inboundAddress: Self.tronVault,
            memo: "=:BTC.BTC:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq",
            delivery: .init(kind: "cosmos_memo", router: nil, approval: nil, shieldedMemoAddress: nil, unsignedTx: nil)
        )
        let depositInput = Self.makeInput(tokenIn: Self.tronUsdtToken, amountIn: 200, execution: depositExec)
        #expect(USwapTronFinalQuoteBuilder.transferIntent(input: depositInput) == nil)

        let transferExec = USwapMultiSwapApi.Execution.transfer(
            chain: "TRON",
            depositAddress: Self.tronVault,
            amount: 200,
            attachment: nil,
            unsignedTx: nil
        )
        let transferInput = Self.makeInput(tokenIn: Self.tronUsdtToken, amountIn: 200, execution: transferExec)
        let intent = try #require(USwapTronFinalQuoteBuilder.transferIntent(input: transferInput))
        #expect(intent.token == (try TronKit.Address(address: Self.tronUsdtContract)))
        #expect(intent.receiver == (try TronKit.Address(address: Self.tronVault)))
        #expect(intent.value == BigUInt(200_000_000))
    }
}

// MARK: - Fixtures & Wire Builders

extension ThorChainSellChainsTests {
    private static let xrpVault = "rUJURXHxYA5L1QmPSMyQYvy8DoCZHC8oqp"
    private static let xrpVaultXAddressWithTag42 = "XVaMo8CkK6Q2fTwV8Cj4eyLdpjN97KcqRQZTtQpXkSdBKnx"
    private static let solWallet = "9xQeWvG816bUx9EPjHmaT23yvVM2ZWbrrpZb9PusVFin"
    private static let solVault = "4yGL3J4qDFVZLtEWq9ah2VJqNE8UpuxzzowhpW8Hkg6i"
    private static let solAttacker = "BPFLoaderUpgradeab1e11111111111111111111111"
    private static let solSplTokenProgram = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
    private static let tronOwner = "TN3W4H6rK2ce4vX9YnFQHwKENnHjoxb3m9"
    private static let tronVault = "TKkJTcjxUhSnd5tW8kUKnSyUx9oYi8RwcE"
    private static let tronRouter = "TVFRpPKbui5zDyfAmMJ41ubZcHKs2CdMiB"
    private static let tronAttacker = "T9yD14Nj9j7xAB4dbGeiX9h8upfCg3PBbY"
    private static let tronUsdtContract = "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t"

    private static let xrpToken = Token(
        coin: Coin(uid: "ripple", name: "XRP", code: "XRP"),
        blockchain: Blockchain(type: .xrp, name: "XRP Ledger", explorerUrl: nil),
        type: .native,
        decimals: 6
    )

    private static let xrpIssuedToken = Token(
        coin: Coin(uid: "rlusd", name: "RLUSD", code: "RLUSD"),
        blockchain: Blockchain(type: .xrp, name: "XRP Ledger", explorerUrl: nil),
        type: .xrpAsset(currency: "RLUSD", issuer: "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh"),
        decimals: 15
    )

    private static let solToken = Token(
        coin: Coin(uid: "solana", name: "Solana", code: "SOL"),
        blockchain: Blockchain(type: .solana, name: "Solana", explorerUrl: nil),
        type: .native,
        decimals: 9
    )

    private static let splUsdcToken = Token(
        coin: Coin(uid: "usd-coin", name: "USDC", code: "USDC"),
        blockchain: Blockchain(type: .solana, name: "Solana", explorerUrl: nil),
        type: .spl(address: "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"),
        decimals: 6
    )

    private static let trxToken = Token(
        coin: Coin(uid: "tron", name: "TRON", code: "TRX"),
        blockchain: Blockchain(type: .tron, name: "TRON", explorerUrl: nil),
        type: .native,
        decimals: 6
    )

    private static let tronUsdtToken = Token(
        coin: Coin(uid: "tether", name: "Tether", code: "USDT"),
        blockchain: Blockchain(type: .tron, name: "TRON", explorerUrl: nil),
        type: .eip20(address: tronUsdtContract),
        decimals: 6
    )

    private static func makeInput(
        tokenIn: Token,
        amountIn: Decimal,
        execution: USwapMultiSwapApi.Execution,
        deposit: USwapFinalQuoteFactory.Input.Deposit? = nil
    ) -> USwapFinalQuoteFactory.Input {
        let response = USwapMultiSwapApi.SwapResponse(
            expectedBuyAmount: 1,
            minBuyAmount: Decimal(string: "0.95"),
            buyAsset: "BTC.BTC",
            estimatedTime: 60,
            execution: execution,
            uuid: nil,
            approvalSpender: nil,
            previewToken: "preview-token"
        )
        return USwapFinalQuoteFactory.Input(
            tokenIn: tokenIn,
            amountIn: amountIn,
            response: response,
            providerSwapId: nil,
            destinationAddress: "bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq",
            slippage: 1,
            recipient: nil,
            transactionSettings: nil,
            mevProtectionAllowed: false,
            deposit: deposit
        )
    }

    private final class StubSendXrpAdapter: ISendXrpAdapter {
        let address = "rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh"
        let fee: Decimal = Decimal(string: "0.000012")!
        let baseReserve: Decimal = 1
        let ownerReserve: Decimal = Decimal(string: "0.2")!
        let availableXrpBalance: Decimal

        init(availableXrpBalance: Decimal) {
            self.availableXrpBalance = availableXrpBalance
        }

        func doesAccountExist(address _: String) async throws -> Bool { true }
        func requiresDestinationTag(address _: String) async throws -> Bool { false }
        func canReceive(address _: String) async throws -> Bool { true }
        func send(amount _: Decimal, address _: String, destinationTag _: UInt32?, memo _: String?, signer _: XrpKit.Signer) async throws -> String {
            "MOCK_HASH"
        }

        func setTrustLine(currency _: String, issuer _: String, limit _: Decimal, signer _: XrpKit.Signer) async throws -> String {
            "MOCK_HASH"
        }
    }

    // MARK: - Solana Wire Test Helpers

    private static func solTransferData(lamports: UInt64) -> [UInt8] {
        var bytes: [UInt8] = [2, 0, 0, 0]
        var le = lamports.littleEndian
        withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
        return bytes
    }

    private static func solInstruction(programIdIndex: UInt8, accounts: [UInt8], data: [UInt8]) -> (UInt8, [UInt8], [UInt8]) {
        (programIdIndex, accounts, data)
    }

    private static func makeSolanaTx(
        versionedV0: Bool,
        sigCount: Int = 1,
        numRequiredSignatures: UInt8 = 1,
        accountKeys: [String],
        readonlyUnsignedCount: UInt8,
        instructions: [(UInt8, [UInt8], [UInt8])],
        altCount: Int = 0
    ) throws -> Data {
        var tx = Data()
        tx.append(contentsOf: try ThorChainSolanaDeposit.encodeCompactU16(sigCount))
        tx.append(Data(repeating: 0, count: 64 * sigCount))
        if versionedV0 {
            tx.append(0x80)
        }
        tx.append(contentsOf: [numRequiredSignatures, 0, readonlyUnsignedCount])
        tx.append(contentsOf: try ThorChainSolanaDeposit.encodeCompactU16(accountKeys.count))
        for key in accountKeys {
            tx.append(try ThorChainSolanaDeposit.decodePublicKey(key))
        }
        tx.append(Data(repeating: 0x11, count: 32))
        tx.append(contentsOf: try ThorChainSolanaDeposit.encodeCompactU16(instructions.count))
        for (programIdIndex, accounts, data) in instructions {
            tx.append(programIdIndex)
            tx.append(contentsOf: try ThorChainSolanaDeposit.encodeCompactU16(accounts.count))
            tx.append(contentsOf: accounts)
            tx.append(contentsOf: try ThorChainSolanaDeposit.encodeCompactU16(data.count))
            tx.append(contentsOf: data)
        }
        if versionedV0 {
            tx.append(contentsOf: try ThorChainSolanaDeposit.encodeCompactU16(altCount))
            for _ in 0 ..< altCount {
                tx.append(Data(repeating: 0x22, count: 32)) // ALT pubkey
                tx.append(0x01) // 1 writable index
                tx.append(0x00)
                tx.append(0x00) // 0 readonly indices
            }
        }
        return tx
    }

    // MARK: - TRON Protobuf & ABI Test Helpers

    private static func protoVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while true {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v == 0 {
                out.append(byte)
                break
            }
            byte |= 0x80
            out.append(byte)
        }
        return out
    }

    private static func protoVarintField(_ fieldNumber: UInt64, _ value: UInt64) -> Data {
        var out = protoVarint((fieldNumber << 3) | 0)
        out.append(protoVarint(value))
        return out
    }

    private static func protoBytesField(_ fieldNumber: UInt64, _ payload: Data) -> Data {
        var out = protoVarint((fieldNumber << 3) | 2)
        out.append(protoVarint(UInt64(payload.count)))
        out.append(payload)
        return out
    }

    private static func encodeTronRawTransfer(owner: Data, to: Data, amount: Int64, memo: String?) -> Data {
        var transfer = Data()
        transfer.append(protoBytesField(1, owner))
        transfer.append(protoBytesField(2, to))
        transfer.append(protoVarintField(3, UInt64(bitPattern: amount)))

        var any = Data()
        any.append(protoBytesField(1, Data("type.googleapis.com/protocol.TransferContract".utf8)))
        any.append(protoBytesField(2, transfer))

        var contract = Data()
        contract.append(protoVarintField(1, 1))
        contract.append(protoBytesField(2, any))

        var raw = Data()
        raw.append(protoBytesField(1, Data([0x00, 0x01])))
        raw.append(protoBytesField(4, Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])))
        raw.append(protoVarintField(8, 1_796_941_636_000))
        if let memo {
            raw.append(protoBytesField(10, Data(memo.utf8)))
        }
        raw.append(protoBytesField(11, contract))
        raw.append(protoVarintField(14, 1_796_941_000_000))
        return raw
    }

    private static func encodeTronRawTriggerSmartContract(
        owner: Data,
        contractAddress: Data,
        callValue: Int64,
        calldata: Data,
        memo: String?
    ) -> Data {
        var trigger = Data()
        trigger.append(protoBytesField(1, owner))
        trigger.append(protoBytesField(2, contractAddress))
        if callValue != 0 {
            trigger.append(protoVarintField(3, UInt64(bitPattern: callValue)))
        }
        trigger.append(protoBytesField(4, calldata))

        var any = Data()
        any.append(protoBytesField(1, Data("type.googleapis.com/protocol.TriggerSmartContract".utf8)))
        any.append(protoBytesField(2, trigger))

        var contract = Data()
        contract.append(protoVarintField(1, 31))
        contract.append(protoBytesField(2, any))

        var raw = Data()
        raw.append(protoBytesField(1, Data([0x00, 0x01])))
        raw.append(protoBytesField(4, Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])))
        raw.append(protoVarintField(8, 1_796_941_636_000))
        if let memo {
            raw.append(protoBytesField(10, Data(memo.utf8)))
        }
        raw.append(protoBytesField(11, contract))
        raw.append(protoVarintField(14, 1_796_941_000_000))
        raw.append(protoVarintField(18, 100_000_000))
        return raw
    }

    private static func makeTronTransferTxJson(owner: Data, to: Data, amountSun: Int64, memo: String?) -> [String: Any] {
        let rawProto = encodeTronRawTransfer(owner: owner, to: to, amount: amountSun, memo: memo)
        let txID = Data(SHA256.hash(data: rawProto))

        var rawData: [String: Any] = [
            "ref_block_bytes": "0001",
            "ref_block_hash": "1122334455667788",
            "expiration": 1_796_941_636_000,
            "timestamp": 1_796_941_000_000,
            "contract": [
                [
                    "type": "TransferContract",
                    "parameter": [
                        "type_url": "type.googleapis.com/protocol.TransferContract",
                        "value": [
                            "owner_address": hex(owner),
                            "to_address": hex(to),
                            "amount": amountSun,
                        ] as [String: Any],
                    ] as [String: Any],
                ] as [String: Any],
            ],
        ]
        if let memo {
            rawData["data"] = hex(Data(memo.utf8))
        }

        return [
            "visible": false,
            "txID": hex(txID),
            "raw_data": rawData,
            "raw_data_hex": hex(rawProto),
        ]
    }

    private static func makeTronTriggerSmartContractTxJson(
        owner: Data,
        contract: Data,
        callValue: Int64,
        includeJsonCallValue: Bool,
        calldata: Data,
        topLevelMemo: String?
    ) -> [String: Any] {
        let rawProto = encodeTronRawTriggerSmartContract(
            owner: owner,
            contractAddress: contract,
            callValue: callValue,
            calldata: calldata,
            memo: topLevelMemo
        )
        let txID = Data(SHA256.hash(data: rawProto))

        var value: [String: Any] = [
            "owner_address": hex(owner),
            "contract_address": hex(contract),
            "data": hex(calldata),
        ]
        if includeJsonCallValue {
            value["call_value"] = callValue
        }

        var rawData: [String: Any] = [
            "ref_block_bytes": "0001",
            "ref_block_hash": "1122334455667788",
            "expiration": 1_796_941_636_000,
            "timestamp": 1_796_941_000_000,
            "fee_limit": 100_000_000,
            "contract": [
                [
                    "type": "TriggerSmartContract",
                    "parameter": [
                        "type_url": "type.googleapis.com/protocol.TriggerSmartContract",
                        "value": value,
                    ] as [String: Any],
                ] as [String: Any],
            ],
        ]
        if let topLevelMemo {
            rawData["data"] = hex(Data(topLevelMemo.utf8))
        }

        return [
            "visible": false,
            "txID": hex(txID),
            "raw_data": rawData,
            "raw_data_hex": hex(rawProto),
        ]
    }

    private static func encodeTrc20Transfer(recipient20: Data, amount: BigUInt) -> Data {
        var out = Data([0xa9, 0x05, 0x9c, 0xbb])
        out.append(Data(repeating: 0, count: 12))
        out.append(recipient20)
        out.append(pad32(amount.serialize()))
        return out
    }

    private static func wrapTronRaw(contractType: UInt64, typeUrl: String, innerPayload: Data, memo: String?) -> Data {
        var any = Data()
        any.append(protoBytesField(1, Data(typeUrl.utf8)))
        any.append(protoBytesField(2, innerPayload))

        var contract = Data()
        contract.append(protoVarintField(1, contractType))
        contract.append(protoBytesField(2, any))

        var raw = Data()
        raw.append(protoBytesField(1, Data([0x00, 0x01])))
        raw.append(protoBytesField(4, Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])))
        raw.append(protoVarintField(8, 1_796_941_636_000))
        if let memo {
            raw.append(protoBytesField(10, Data(memo.utf8)))
        }
        raw.append(protoBytesField(11, contract))
        raw.append(protoVarintField(14, 1_796_941_000_000))
        return raw
    }

    private static func encodeDepositWithExpiry(
        vault20: Data,
        asset20: Data,
        amount: BigUInt,
        memo: String,
        memoOffset: Int = 5 * 32
    ) -> Data {
        let memoBytes = Data(memo.utf8)
        let paddedLen = ((memoBytes.count + 31) / 32) * 32
        var out = Data([0x44, 0xbc, 0x93, 0x7b])
        out.append(Data(repeating: 0, count: 12))
        out.append(vault20)
        out.append(Data(repeating: 0, count: 12))
        out.append(asset20)
        out.append(pad32(amount.serialize()))
        out.append(pad32(BigUInt(memoOffset).serialize()))
        out.append(pad32(BigUInt(1_796_941_636).serialize()))
        out.append(pad32(BigUInt(memoBytes.count).serialize()))
        out.append(memoBytes)
        out.append(Data(repeating: 0, count: max(0, paddedLen - memoBytes.count)))
        return out
    }

    private static func pad32(_ bytes: Data) -> Data {
        if bytes.count >= 32 {
            return Data(bytes.suffix(32))
        }
        return Data(repeating: 0, count: 32 - bytes.count) + bytes
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
