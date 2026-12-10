import BigInt
import EvmKit
import Foundation
import HsToolKit
import MarketKit

final class USwapEvmFinalQuoteBuilder: USwapFinalQuoteBuilder {
    private let evmBlockchainManager: EvmBlockchainManager
    private let evmFeeEstimator: EvmFeeEstimator
    private let adapterManager: AdapterManager

    init(evmBlockchainManager: EvmBlockchainManager, evmFeeEstimator: EvmFeeEstimator, adapterManager: AdapterManager) {
        self.evmBlockchainManager = evmBlockchainManager
        self.evmFeeEstimator = evmFeeEstimator
        self.adapterManager = adapterManager
    }

    func supports(input: USwapFinalQuoteFactory.Input) -> Bool {
        input.tokenIn.blockchainType.isEvm
    }

    func build(input: USwapFinalQuoteFactory.Input) async throws -> SwapFinalQuote {
        let settingsGasPriceData = input.transactionSettings?.gasPriceData
        let transactionData: TransactionData
        let gasPrice: GasPrice?
        let predefinedGasLimit: Int?

        if let signable = input.response.execution?.primarySignable, signable.kind == "evm" {
            // Server-built transaction (signed routes, thorchain_deposit): signed
            // as the server priced it. The price comes from the tx — `gasPrice` for legacy, the
            // EIP-1559 pair otherwise — and the user's setting is only a fallback when it carries none.
            let jsonObject = signable.json

            // Thwallet: `to`, `value`, `data` and `gas` are decoded fail-closed; a present but
            // malformed field rejects the transaction instead of being defaulted.
            let parsedTransaction = try USwapEvmSignableParser.parse(jsonObject)
            guard let to = jsonObject["to"] as? String else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            // For `thorchain_deposit`, verify both the target (`router` / `inboundAddress`) and
            // that `depositWithExpiry` calldata pays `inboundAddress` the exact `amountIn` of
            // `tokenIn` carrying the already-verified `execution.memo`.
            try Self.validateThorChainDeposit(
                to: to,
                transactionData: parsedTransaction.transactionData,
                execution: input.response.execution,
                tokenIn: input.tokenIn,
                amountIn: input.amountIn
            )

            transactionData = parsedTransaction.transactionData
            gasPrice = Self.gasPrice(json: jsonObject) ?? settingsGasPriceData?.userDefined
            predefinedGasLimit = parsedTransaction.gasLimit
        } else if let deposit = input.deposit {
            // Transfer route without a server tx: a plain native / ERC-20 transfer to the deposit (the
            // stub at preview, the real address after commit), priced with the user's setting.
            // Thrown, not folded into `transactionError`: an EVM transfer carries no memo, so a text
            // attachment would never reach the provider and the deposit would be unmatchable.
            _ = try USwapMultiSwapApi.Attachment.memo(deposit.attachment, memoType: input.tokenIn.blockchainType.memoType)

            guard let adapter = adapterManager.adapter(for: input.tokenIn) as? ISendEthereumAdapter else {
                throw USwapMultiSwapProvider.SwapError.noEvmAdapter
            }
            guard let rawAmount = input.tokenIn.rawAmount(input.amountIn) else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            transactionData = try adapter.transactionData(amount: rawAmount, address: EvmKit.Address(hex: deposit.address))
            gasPrice = settingsGasPriceData?.userDefined
            predefinedGasLimit = nil
        } else {
            throw USwapMultiSwapProvider.SwapError.noTransactionData
        }

        var evmFeeData: EvmFeeData?
        var transactionError: Error?

        if let evmKitWrapper = try evmBlockchainManager.evmKitManager(blockchainType: input.tokenIn.blockchainType).evmKitWrapper, let gasPrice {
            let gasPriceData = GasPriceData(recommended: settingsGasPriceData?.recommended ?? gasPrice, userDefined: gasPrice)

            do {
                let estimatedFeeData = try await evmFeeEstimator.estimateFee(
                    evmKitWrapper: evmKitWrapper,
                    transactionData: transactionData,
                    gasPriceData: gasPriceData,
                    predefinedGasLimit: predefinedGasLimit
                )
                evmFeeData = estimatedFeeData

                try Self.validateBalance(
                    evmKitWrapper: evmKitWrapper,
                    transactionData: transactionData,
                    evmFeeData: estimatedFeeData,
                    gasPriceData: gasPriceData
                )
            } catch {
                transactionError = error
            }
        }

        let approval = input.response.approvalSpender
            .flatMap { try? EvmKit.Address(hex: $0) }
            .flatMap { SwapApproval.build(spender: $0, tokenIn: input.tokenIn, amountIn: input.amountIn) }

        return EvmSwapFinalQuote(
            expectedBuyAmount: input.response.expectedBuyAmount,
            transactionData: transactionData,
            transactionError: transactionError,
            slippage: input.slippage,
            recipient: input.recipient,
            estimatedTime: input.response.estimatedTime,
            gasPrice: gasPrice,
            evmFeeData: evmFeeData,
            nonce: input.transactionSettings?.nonce,
            mevProtectionAllowed: input.mevProtectionAllowed,
            approval: approval,
            toAddress: input.destinationAddress,
            depositAddress: input.response.execution?.depositAddress,
            providerSwapId: input.providerSwapId
        )
    }

    private static let depositWithExpirySelector: [UInt8] = [0x44, 0xbc, 0x93, 0x7b]
    private static let zeroAddressHex = "0x0000000000000000000000000000000000000000"

    // Validates an EVM `thorchain_deposit` transaction before signing (matching Android
    // `ThorChainDepositRoute.requireEvmTarget` + `requireEvmCalldata`):
    // 1. `to` targets the route's router or inbound vault.
    // 2. Calldata encodes `depositWithExpiry(address vault, address asset, uint256 amount, string memo, uint256 expiry)`
    //    paying `inboundAddress` the exact `amountIn` of `tokenIn` with `execution.memo`.
    // Routes of any other execution method pass untouched.
    static func validateThorChainDeposit(
        to: String,
        transactionData: TransactionData,
        execution: USwapMultiSwapApi.Execution?,
        tokenIn: Token,
        amountIn: Decimal
    ) throws {
        guard case let .thorchainDeposit(_, inboundAddress, memo, delivery, _, _, _, _) = execution else {
            return
        }

        let normalizedInbound = inboundAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowedTargets = [delivery.router, inboundAddress]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        guard !normalizedInbound.isEmpty, allowedTargets.contains(to.lowercased()) else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let bytes = [UInt8](transactionData.input)
        // 4-byte selector + 5 static ABI words (vault, asset, amount, memoOffset, expiry)
        guard bytes.count >= 4 + 32 * 5, Array(bytes[0 ..< 4]) == depositWithExpirySelector else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        func abiAddress(wordIndex: Int) -> String? {
            let start = 4 + wordIndex * 32
            guard bytes[start ..< (start + 12)].allSatisfy({ $0 == 0 }) else {
                return nil
            }
            let addressBytes = bytes[(start + 12) ..< (start + 32)]
            return "0x" + addressBytes.map { String(format: "%02x", $0) }.joined()
        }

        func abiWordUInt(wordIndex: Int) -> BigUInt {
            let start = 4 + wordIndex * 32
            return BigUInt(Data(bytes[start ..< (start + 32)]))
        }

        guard let vault = abiAddress(wordIndex: 0), vault == normalizedInbound else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        guard let asset = abiAddress(wordIndex: 1) else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let amount = abiWordUInt(wordIndex: 2)
        let expectedAmount = try exactRawAmount(amountIn: amountIn, tokenIn: tokenIn)
        guard amount == expectedAmount else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        switch tokenIn.type {
        case .native:
            guard asset == zeroAddressHex, transactionData.value == expectedAmount else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        case let .eip20(tokenAddress):
            guard asset == tokenAddress.lowercased(), transactionData.value == 0 else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        default:
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let bodyByteCount = bytes.count - 4
        let memoOffsetBig = abiWordUInt(wordIndex: 3)
        guard memoOffsetBig <= BigUInt(bodyByteCount) else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let memoLengthStart = 4 + Int(memoOffsetBig)
        guard memoLengthStart <= bytes.count - 32 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let memoLengthBig = BigUInt(Data(bytes[memoLengthStart ..< (memoLengthStart + 32)]))
        let memoDataStart = memoLengthStart + 32
        let availableMemoBytes = bytes.count - memoDataStart
        guard memoLengthBig <= BigUInt(availableMemoBytes) else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let memoLength = Int(memoLengthBig)
        let memoData = Data(bytes[memoDataStart ..< (memoDataStart + memoLength)])
        guard let decodedMemo = String(data: memoData, encoding: .utf8), decodedMemo == memo else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
    }

    private static func exactRawAmount(amountIn: Decimal, tokenIn: Token) throws -> BigUInt {
        var scaled = amountIn * pow(10, tokenIn.decimals)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        guard scaled == rounded, amountIn >= 0, let raw = tokenIn.rawAmount(amountIn) else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        return raw
    }

    // The price the server put on the tx: `gasPrice` (legacy) or the EIP-1559 pair; nil when it carries none.
    // EIP-1559 allows `maxPriorityFeePerGas == 0` (e.g. L2 zero tip) as long as `maxFeePerGas > 0`.
    static func gasPrice(json: [String: Any]) -> GasPrice? {
        if let maxFeePerGas = int(json["maxFeePerGas"], allowZero: false),
           let maxPriorityFeePerGas = int(json["maxPriorityFeePerGas"], allowZero: true)
        {
            return .eip1559(maxFeePerGas: maxFeePerGas, maxPriorityFeePerGas: maxPriorityFeePerGas)
        }
        if let gasPrice = int(json["gasPrice"], allowZero: false) {
            return .legacy(gasPrice: gasPrice)
        }
        return nil
    }

    // wei / gas values arrive as decimal or `0x`-hex strings (a bare number is tolerated too);
    // a zero or negative price / limit is treated as absent unless `allowZero` is true
    private static func int(_ value: Any?, allowZero: Bool = false) -> Int? {
        let parsed: Int?
        if let number = value as? NSNumber {
            parsed = number.intValue
        } else if let string = value as? String {
            if string.hasPrefix("0x") || string.hasPrefix("0X") {
                parsed = Int(string.dropFirst(2), radix: 16)
            } else {
                parsed = Int(string)
            }
        } else {
            parsed = nil
        }
        return parsed.flatMap { (allowZero ? $0 >= 0 : $0 > 0) ? $0 : nil }
    }

    private static func validateBalance(evmKitWrapper: EvmKitWrapper, transactionData: TransactionData, evmFeeData: EvmFeeData, gasPriceData: GasPriceData) throws {
        let evmBalance = evmKitWrapper.evmKit.accountState?.balance ?? 0
        let txAmount = transactionData.value
        let feeAmount = evmFeeData.totalFee(gasPrice: gasPriceData.userDefined)

        if txAmount + feeAmount > evmBalance {
            throw AppError.ethereum(reason: .insufficientBalanceWithFee)
        }
    }
}
