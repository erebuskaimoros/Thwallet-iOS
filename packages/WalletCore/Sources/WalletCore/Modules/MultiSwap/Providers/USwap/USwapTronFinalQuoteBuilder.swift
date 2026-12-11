import BigInt
import MarketKit
import ObjectMapper
import TronKit

final class USwapTronFinalQuoteBuilder: USwapFinalQuoteBuilder {
    private let tronKitManager: TronKitManager
    private let adapterManager: AdapterManager

    init(tronKitManager: TronKitManager, adapterManager: AdapterManager) {
        self.tronKitManager = tronKitManager
        self.adapterManager = adapterManager
    }

    func supports(input: USwapFinalQuoteFactory.Input) -> Bool {
        input.tokenIn.blockchainType == .tron
    }

    func build(input: USwapFinalQuoteFactory.Input) async throws -> SwapFinalQuote {
        if case .thorchainDeposit = input.response.execution {
            guard let signable = input.response.execution?.primarySignable,
                  signable.kind == "tron",
                  let jsonObject = signable.innerTx as? [String: Any]
            else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            return try await buildCreated(input: input, jsonObject: jsonObject)
        }

        if let signable = input.response.execution?.primarySignable, signable.kind == "tron",
           let jsonObject = signable.innerTx as? [String: Any]
        {
            return try await buildCreated(input: input, jsonObject: jsonObject)
        }

        guard let deposit = input.deposit else {
            throw USwapMultiSwapProvider.SwapError.noTransactionData
        }

        return try await buildTransfer(input: input, deposit: deposit)
    }

    // server-built transaction: validate (for thorchain_deposit), estimate and sign as is
    private func buildCreated(input: USwapFinalQuoteFactory.Input, jsonObject: [String: Any]) async throws -> SwapFinalQuote {
        var requiresFeeCallValueNormalization = false
        let validated: ThorChainTronDeposit.ValidatedTransaction?

        if case .thorchainDeposit = input.response.execution {
            guard let tronKitWrapper = tronKitManager.tronKitWrapper else {
                throw USwapMultiSwapProvider.SwapError.noTronAdapter
            }

            let checked = try ThorChainTronDeposit.validateVaultDeposit(
                jsonObject: jsonObject,
                execution: input.response.execution,
                tokenIn: input.tokenIn,
                amountIn: input.amountIn,
                ownerAddress: tronKitWrapper.tronKit.receiveAddress
            )
            requiresFeeCallValueNormalization = checked.requiresFeeCallValueNormalization
            validated = checked
        } else {
            validated = nil
        }

        let transaction = try Mapper<CreatedTransactionResponse>().map(JSON: jsonObject)
        if let validated {
            guard transaction.txID == validated.txID, transaction.rawDataHex == validated.rawDataHex else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        var fees: [TronKit.Fee] = []
        var transactionError: Error?

        if let tronKitWrapper = tronKitManager.tronKitWrapper {
            do {
                if !input.tokenIn.type.isNative {
                    if let adapter = adapterManager.adapter(for: input.tokenIn) as? ISendTronAdapter {
                        if adapter.balanceData.available < input.amountIn {
                            throw TronSendHelper.TransactionError.insufficientTokenBalance(balance: adapter.balanceData.available, token: input.tokenIn)
                        }
                    } else if case let .eip20(contractAddress) = input.tokenIn.type,
                              let address = try? TronKit.Address(address: contractAddress),
                              let rawRequired = input.tokenIn.rawAmount(input.amountIn)
                    {
                        let rawBalance = tronKitWrapper.tronKit.trc20Balance(contractAddress: address)
                        if rawBalance < rawRequired {
                            throw TronSendHelper.TransactionError.insufficientTokenBalance(
                                balance: input.tokenIn.decimalValue(value: rawBalance),
                                token: input.tokenIn
                            )
                        }
                    }
                }

                // `TronKit@1.5.2` `TriggerSmartContract.init(map:)` throws when `"call_value"` is omitted.
                // Estimate fees against a normalized copy while keeping the original `transaction` verbatim for broadcast.
                let feeTransaction: CreatedTransactionResponse
                if requiresFeeCallValueNormalization {
                    let normalizedJson = ThorChainTronDeposit.normalizingMissingCallValueForFeeEstimation(jsonObject)
                    feeTransaction = try Mapper<CreatedTransactionResponse>().map(JSON: normalizedJson)
                } else {
                    feeTransaction = transaction
                }

                let result = try await TronSendHelper.estimateFees(
                    createdTransaction: feeTransaction,
                    tronKit: tronKitWrapper.tronKit,
                    tokenIn: input.tokenIn,
                    amountIn: input.amountIn
                )

                fees = result.fees
                transactionError = result.transactionError
            } catch {
                transactionError = error
            }
        }

        return TronSwapFinalQuote(
            amountIn: input.amountIn,
            expectedAmountOut: input.response.expectedBuyAmount,
            recipient: input.recipient,
            slippage: input.slippage,
            estimatedTime: input.response.estimatedTime,
            createdTransaction: transaction,
            transferIntent: Self.transferIntent(input: input),
            fees: fees,
            transactionError: transactionError,
            toAddress: input.destinationAddress,
            depositAddress: input.response.execution?.depositAddress,
            providerSwapId: input.providerSwapId
        )
    }

    // Plain TRX / TRC-20 transfer to the deposit (the stub at preview, the real address after commit),
    // built through the send adapter exactly as the Tron send form does.
    private func buildTransfer(input: USwapFinalQuoteFactory.Input, deposit: USwapFinalQuoteFactory.Input.Deposit) async throws -> SwapFinalQuote {
        // Thrown, not folded into `transactionError`: a Tron transfer carries no memo, so a text
        // attachment would never reach the provider and the deposit would be unmatchable.
        let memo = try USwapMultiSwapApi.Attachment.memo(deposit.attachment, memoType: input.tokenIn.blockchainType.memoType)

        guard let tronKitWrapper = tronKitManager.tronKitWrapper,
              let adapter = adapterManager.adapter(for: input.tokenIn) as? ISendTronAdapter
        else {
            throw USwapMultiSwapProvider.SwapError.noTronAdapter
        }
        guard let rawAmount = input.tokenIn.rawAmount(input.amountIn) else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let tronKit = tronKitWrapper.tronKit
        let contract = try adapter.contract(amount: rawAmount, address: TronKit.Address(address: deposit.address), memo: memo)

        var fees: [TronKit.Fee] = []
        var transfer: TronTransferExecution?
        var transactionError: Error?

        do {
            if !input.tokenIn.type.isNative, adapter.balanceData.available < input.amountIn {
                throw TronSendHelper.TransactionError.insufficientTokenBalance(balance: adapter.balanceData.available, token: input.tokenIn)
            }

            let estimatedFees = try await tronKit.estimateFee(contract: contract)
            let totalFees = estimatedFees.calculateTotalFees()

            // the amount is the provider's: no max-amount reduction, a shortfall is an error
            var totalAmount = BigUInt(totalFees)
            if input.tokenIn.type.isNative {
                totalAmount += rawAmount
            }

            if tronKit.trxBalance < totalAmount {
                throw TronSendHelper.TransactionError.insufficientBalance(balance: tronKit.trxBalance)
            }

            fees = estimatedFees
            transfer = TronTransferExecution(contract: contract, feeLimit: totalFees)
        } catch {
            transactionError = error
        }

        return TronSwapFinalQuote(
            amountIn: input.amountIn,
            expectedAmountOut: input.response.expectedBuyAmount,
            recipient: input.recipient,
            slippage: input.slippage,
            estimatedTime: input.response.estimatedTime,
            createdTransaction: nil,
            transfer: transfer,
            transferIntent: Self.transferIntent(input: input),
            fees: fees,
            transactionError: transactionError,
            toAddress: input.destinationAddress,
            depositAddress: input.response.execution?.depositAddress,
            providerSwapId: input.providerSwapId
        )
    }

    static func transferIntent(input: USwapFinalQuoteFactory.Input) -> TronTransferIntent? {
        // Never misclassify a `thorchain_deposit` route as a plain p2p TRC-20 transfer: the
        // swap memo must ride the validated `createdTransaction` (in `raw_data.data` or router calldata).
        if case .thorchainDeposit = input.response.execution {
            return nil
        }

        guard let depositAddress = input.response.execution?.depositAddress,
              case let .eip20(tokenAddress) = input.tokenIn.type,
              let token = try? TronKit.Address(address: tokenAddress),
              let receiver = try? TronKit.Address(address: depositAddress),
              let value = input.tokenIn.rawAmount(input.amountIn)
        else {
            return nil
        }

        return TronTransferIntent(token: token, receiver: receiver, value: value)
    }
}
