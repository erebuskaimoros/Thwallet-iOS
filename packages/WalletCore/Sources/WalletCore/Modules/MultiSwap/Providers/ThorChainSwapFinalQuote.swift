import Foundation
import MarketKit
import ThorChainKit

class ThorChainSwapFinalQuote: SwapFinalQuote {
    private let amountIn: Decimal
    private let kind: ThorChainExecutable.Kind
    private let memo: String
    let fee: Decimal?
    private(set) var maxApprovedFee: Decimal?

    var approvedFee: Decimal? {
        maxApprovedFee ?? fee
    }

    init(
        amountIn: Decimal,
        expectedAmountOut: Decimal,
        recipient: String?,
        slippage: Decimal?,
        estimatedTime: TimeInterval? = nil,
        kind: ThorChainExecutable.Kind,
        memo: String,
        fee: Decimal?,
        maxApprovedFee: Decimal? = nil,
        transactionError: Error?,
        toAddress: String,
        depositAddress: String? = nil,
        providerSwapId: String? = nil
    ) {
        self.amountIn = amountIn
        self.kind = kind
        self.memo = memo
        self.fee = fee
        self.maxApprovedFee = maxApprovedFee

        super.init(
            expectedBuyAmount: expectedAmountOut,
            slippage: slippage,
            recipient: recipient,
            estimatedTime: estimatedTime,
            transactionError: transactionError,
            toAddress: toAddress,
            depositAddress: depositAddress,
            providerSwapId: providerSwapId
        )
    }

    func enforceApprovedCosmosFeeCeiling(_ approvedCeiling: Decimal) throws {
        if let fee {
            try Self.validateCosmosFeeCeiling(fee: fee, maxApprovedFee: approvedCeiling)
        }
        maxApprovedFee = approvedCeiling
    }

    static func validateCosmosFeeCeiling(fee: Decimal, maxApprovedFee: Decimal) throws {
        guard fee.isFinite, !fee.isNaN, fee > 0,
              maxApprovedFee.isFinite, !maxApprovedFee.isNaN, maxApprovedFee > 0,
              fee <= maxApprovedFee,
              let refreshedBaseUnits = ThorChainSwapBroadcaster.cosmosApprovedFeeBaseUnits(fee),
              let approvedBaseUnits = ThorChainSwapBroadcaster.cosmosApprovedFeeBaseUnits(maxApprovedFee),
              refreshedBaseUnits <= approvedBaseUnits
        else {
            throw ThorChainSwapBroadcasterError.feeIncreased
        }
    }

    override var canSwap: Bool {
        super.canSwap && fee != nil
    }

    override func feeFields(baseToken: Token, currency: Currency, baseTokenRate: Decimal?) -> [SendField] {
        UtxoSendHelper.feeFields(fee: fee, feeToken: baseToken, currency: currency, feeTokenRate: baseTokenRate)
    }

    override func buildExecutable(tokenIn: Token) -> ISwapExecutable {
        ThorChainExecutable(
            token: tokenIn,
            kind: kind,
            amount: amountIn,
            memo: memo,
            maxApprovedFee: tokenIn.blockchainType == .cosmos ? approvedFee : nil
        )
    }

    override func caution(transactionError: Error, baseToken: Token) -> CautionNew? {
        ThorChainSendHelper.caution(transactionError, feeToken: baseToken)
    }
}
