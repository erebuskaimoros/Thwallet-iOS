import BigInt
import Foundation
import MarketKit
import ThorChainKit

enum ThorChainSwapBroadcasterError: Error, Equatable, LocalizedError {
    case feeIncreased

    var errorDescription: String? {
        switch self {
        case .feeIncreased:
            return "Network fee increased above the confirmed quote; please refresh and retry"
        }
    }
}

struct ThorChainSwapQuotedTransaction {
    let nativeFee: BigUInt
    let send: () async throws -> BroadcastResult
}

protocol IThorChainSwapClient {
    var isStandardCosmos: Bool { get }
    func quote(
        kind: ThorChainExecutable.Kind,
        denom: ThorChainKit.Denom,
        amount: ThorChainKit.SendAmount,
        memo: String
    ) async throws -> ThorChainSwapQuotedTransaction
}

extension ThorChainKitWrapper: IThorChainSwapClient {
    var isStandardCosmos: Bool {
        thorChainKit.network.isStandardCosmos
    }

    func quote(
        kind: ThorChainExecutable.Kind,
        denom: ThorChainKit.Denom,
        amount: ThorChainKit.SendAmount,
        memo: String
    ) async throws -> ThorChainSwapQuotedTransaction {
        let quote: ThorChainKit.SendQuote
        switch kind {
        case let .deposit(asset):
            guard !thorChainKit.network.isStandardCosmos else {
                throw SwapBroadcasterError.dataMismatch
            }
            quote = try await thorChainKit.depositQuote(asset: asset, denom: denom, amount: amount, memo: memo)
        case let .send(recipient):
            quote = try await thorChainKit.quote(
                to: recipient,
                amount: amount,
                memo: memo.isEmpty ? nil : memo,
                denom: denom
            )
        }
        return ThorChainSwapQuotedTransaction(nativeFee: quote.nativeFee) {
            let submission = try await self.send(quote: quote)
            switch submission.state {
            case .checkTxAccepted:
                return BroadcastResult(txHash: submission.transactionId.hash, trackingHandle: nil)
            case .unknown:
                throw ThorChainSendHelper.Error.submissionUnknown
            }
        }
    }
}

class ThorChainSwapBroadcaster: ISwapBroadcaster {
    private let account: Account
    private let activeAccountProvider: () -> Account?
    private let clientProvider: (Wallet) -> (any IThorChainSwapClient)?

    convenience init(account: Account) {
        self.init(
            account: account,
            activeAccountProvider: { Core.shared.accountManager.activeAccount },
            clientProvider: { wallet in
                (Core.shared.adapterManager.adapter(for: wallet) as? ThorChainAdapter)?.thorChainKitWrapper
            }
        )
    }

    init(
        account: Account,
        activeAccountProvider: @escaping () -> Account?,
        clientProvider: @escaping (Wallet) -> (any IThorChainSwapClient)?
    ) {
        self.account = account
        self.activeAccountProvider = activeAccountProvider
        self.clientProvider = clientProvider
    }

    func prepare(_ executable: ISwapExecutable) async throws -> IPrepared {
        guard let executable = executable as? ThorChainExecutable else {
            throw SwapBroadcasterError.dataMismatch
        }

        try Self.validateExecutable(executable)

        // Verify the active account has not switched away since confirmation, and look up the
        // adapter explicitly for the confirming account's Wallet rather than the active wallets list.
        guard activeAccountProvider() == account else {
            throw SwapBroadcasterError.dataMismatch
        }

        let wallet = Wallet(token: executable.token, account: account)
        guard let client = clientProvider(wallet) else {
            throw SwapBroadcasterError.dataMismatch
        }

        // The bank denom comes from the token, never from the asset: the two do not
        // round-trip for x/-prefixed tokens.
        let denom = try Self.denom(for: executable.token)

        return ThorChainPrepared(
            account: account,
            client: client,
            token: executable.token,
            kind: executable.kind,
            denom: denom,
            amount: .exact(executable.token.fractionalMonetaryValue(value: executable.amount)),
            memo: executable.memo,
            maxApprovedFee: executable.maxApprovedFee
        )
    }

    static func validateExecutable(_ executable: ThorChainExecutable) throws {
        if executable.token.blockchainType == .cosmos {
            guard executable.token.type == .native else {
                throw SwapBroadcasterError.dataMismatch
            }
            if let maxApprovedFee = executable.maxApprovedFee,
               Self.cosmosApprovedFeeBaseUnits(maxApprovedFee) == nil
            {
                throw SwapBroadcasterError.dataMismatch
            }
            switch executable.kind {
            case .deposit:
                // Cosmos Hub has no MsgDeposit; only bank MsgSend with memo is supported.
                throw SwapBroadcasterError.dataMismatch
            case let .send(recipient):
                guard recipient.network == .cosmosMainnet else {
                    throw SwapBroadcasterError.dataMismatch
                }
            }
        }
    }

    /// Converts a displayed Cosmos Hub ATOM fee (`Decimal`, 6 decimals) to exact `uatom`
    /// base units (`BigUInt`) without floating-point (`Double`) precision loss, rounding
    /// down so the broadcaster never authorizes more than the displayed fee.
    static func cosmosApprovedFeeBaseUnits(_ maxApprovedFee: Decimal) -> BigUInt? {
        guard maxApprovedFee.isFinite, !maxApprovedFee.isNaN, maxApprovedFee > 0 else {
            return nil
        }
        var fee = maxApprovedFee
        var scale = Decimal(1_000_000)
        var scaled = Decimal()
        guard NSDecimalMultiply(&scaled, &fee, &scale, .down) == .noError else {
            return nil
        }
        var floored = Decimal()
        NSDecimalRound(&floored, &scaled, 0, .down)
        guard floored > 0 else {
            return nil
        }
        let formatted = NSDecimalString(&floored, Locale(identifier: "en_US_POSIX"))
        return BigUInt(formatted)
    }

    /// Enforces displayed-vs-signed fee parity on floating-fee Cosmos Hub swaps: refuses
    /// to sign or broadcast if the fresh preflight `quote.nativeFee` exceeds the fee the
    /// user confirmed on screen.
    static func validateCosmosApprovedFee(
        quoteNativeFee: BigUInt,
        blockchainType: BlockchainType,
        maxApprovedFee: Decimal?
    ) throws {
        guard blockchainType == .cosmos, let maxApprovedFee else {
            return
        }
        guard let approvedBaseUnits = Self.cosmosApprovedFeeBaseUnits(maxApprovedFee) else {
            throw SwapBroadcasterError.dataMismatch
        }
        guard quoteNativeFee <= approvedBaseUnits else {
            throw ThorChainSwapBroadcasterError.feeIncreased
        }
    }

    static func denom(for token: Token) throws -> ThorChainKit.Denom {
        switch token.type {
        case .native:
            switch token.blockchainType {
            case .mayaChain: return .cacao
            case .cosmos: return .uatom
            case .thorChain: return .rune
            default: throw SwapBroadcasterError.dataMismatch
            }
        case let .thorChainAsset(rawDenom):
            guard token.blockchainType == .thorChain,
                  let parsed = try? ThorChainKit.Denom(rawValue: rawDenom)
            else { throw SwapBroadcasterError.dataMismatch }
            return parsed
        default: throw SwapBroadcasterError.dataMismatch
        }
    }

    func submit(_ prepared: IPrepared) async throws -> BroadcastResult {
        guard let prepared = prepared as? ThorChainPrepared else {
            throw SwapBroadcasterError.dataMismatch
        }

        guard prepared.account == account, activeAccountProvider() == account else {
            throw SwapBroadcasterError.dataMismatch
        }

        if case .deposit = prepared.kind, prepared.client.isStandardCosmos {
            throw SwapBroadcasterError.dataMismatch
        }

        let quoted = try await prepared.client.quote(
            kind: prepared.kind,
            denom: prepared.denom,
            amount: prepared.amount,
            memo: prepared.memo
        )

        try Self.validateCosmosApprovedFee(
            quoteNativeFee: quoted.nativeFee,
            blockchainType: prepared.token.blockchainType,
            maxApprovedFee: prepared.maxApprovedFee
        )

        guard activeAccountProvider() == account else {
            throw SwapBroadcasterError.dataMismatch
        }

        return try await quoted.send()
    }
}

struct ThorChainPrepared: IPrepared {
    let account: Account
    let client: any IThorChainSwapClient
    let token: Token
    let kind: ThorChainExecutable.Kind
    let denom: ThorChainKit.Denom
    let amount: ThorChainKit.SendAmount
    let memo: String
    let maxApprovedFee: Decimal?
}

extension ThorChainSwapBroadcaster: ISwapBroadcasterType {
    static func make(blockchainType: BlockchainType, account: Account) -> ISwapBroadcaster? {
        switch blockchainType {
        case .thorChain, .mayaChain, .cosmos:
            return ThorChainSwapBroadcaster(account: account)
        default:
            return nil
        }
    }
}
