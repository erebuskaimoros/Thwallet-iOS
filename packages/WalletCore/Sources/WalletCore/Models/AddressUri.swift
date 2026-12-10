import Foundation
import MarketKit

public struct AddressUri: Equatable {
    let scheme: String
    var address: String = ""

    var parameters: [Field: String] = [:]
    var unhandledParameters: [String: String] = [:]

    init(scheme: String) {
        self.scheme = scheme
    }

    func value<T>(field: Field) -> T? {
        var value: Any?
        switch T.self {
        case is String.Type: value = parameters[field]
        case is Decimal.Type: value = parameters[field].flatMap { Self.parseDecimal($0) }
        case is Int.Type: value = parameters[field].flatMap { Int($0) }
        default: return nil
        }

        return value.map { $0 as! T }
    }

    // A link can carry any number Decimal parses, such as 1e127 or a negative value, and arithmetic on
    // out-of-range values overflows to NaN. An amount out of range is left out, as an unreadable one is.
    var amount: Amount? {
        supportedAmount(field: .value).map { .points($0) } ??
            (supportedAmount(field: .amount) ?? supportedAmount(field: .txAmount)).map { .decimals($0) }
    }

    private func supportedAmount(field: Field) -> Decimal? {
        guard let amount: Decimal = value(field: field), Self.isSupportedAmount(amount) else {
            return nil
        }
        return amount
    }

    // uint256, the widest amount any supported chain has, is 78 digits long.
    static let maxAmountDigits = 78

    static func isSupportedAmount(_ amount: Decimal) -> Bool {
        guard !amount.isNaN, amount.isFinite, !amount.isSignMinus else {
            return false
        }

        if amount.isZero {
            return true
        }

        let scale = max(0, -amount.exponent)
        let significandDigits = amount.significand.description.count
        let integerDigits = significandDigits + amount.exponent

        return scale <= maxAmountDigits && integerDigits <= maxAmountDigits
    }

    private static func parseDecimal(_ raw: String) -> Decimal? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidDecimalLiteral(trimmed) else {
            return nil
        }

        return Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func isValidDecimalLiteral(_ s: String) -> Bool {
        var chars = s[...]
        guard !chars.isEmpty else { return false }

        if chars.first == "+" || chars.first == "-" {
            chars = chars.dropFirst()
        }

        var hasIntDigits = false
        while let ch = chars.first, ch.isASCII, ch.isNumber {
            hasIntDigits = true
            chars = chars.dropFirst()
        }

        var hasFracDigits = false
        if chars.first == "." {
            chars = chars.dropFirst()
            while let ch = chars.first, ch.isASCII, ch.isNumber {
                hasFracDigits = true
                chars = chars.dropFirst()
            }
        }

        guard hasIntDigits || hasFracDigits else { return false }

        if let first = chars.first, first == "e" || first == "E" {
            chars = chars.dropFirst()
            if chars.first == "+" || chars.first == "-" {
                chars = chars.dropFirst()
            }
            var hasExpDigits = false
            while let ch = chars.first, ch.isASCII, ch.isNumber {
                hasExpDigits = true
                chars = chars.dropFirst()
            }
            guard hasExpDigits else { return false }
        }

        return chars.isEmpty
    }

    var memo: String? {
        value(field: .memo) ?? value(field: .txDescription)
    }

    // XRP destination tag as XLS-2 / XLS-32 and Xaman links carry it
    var destinationTag: String? {
        value(field: .destinationTag)
    }

    public static func == (lhs: AddressUri, rhs: AddressUri) -> Bool {
        lhs.address == rhs.address &&
            lhs.parameters == rhs.parameters &&
            lhs.unhandledParameters == rhs.unhandledParameters
    }
}

extension AddressUri {
    static func toUri(field: AddressUri.Field, amount: Decimal, token: Token) -> Decimal {
        switch field {
        case .value: return amount.fromReadable(decimals: token.decimals)
        case .txAmount, .amount: return amount
        default: return 0
        }
    }

    enum Field: String, CaseIterable {
        case amount
        case value
        case txAmount = "tx_amount"
        case txDescription = "tx_description"
        case memo
        case destinationTag = "dt"
        case label
        case message
        case blockchainUid = "blockchain_uid"
        case tokenUid = "token_uid"

        static func amountField(blockchainType: BlockchainType) -> Self {
            if blockchainType.isEvm {
                return .value
            }
            if blockchainType == .monero {
                return .txAmount
            }
            return .amount
        }
    }

    public enum Amount: Hashable {
        case points(Decimal) // lamports, satoshi, wei
        case decimals(Decimal) // human readable

        var description: String {
            switch self {
            case let .points(decimal):
                return "P:\(decimal)"
            case let .decimals(decimal):
                return "D:\(decimal)"
            }
        }

        func humanReadable(decimals: Int) -> Decimal {
            switch self {
            case let .points(decimal):
                return decimal.toReadable(decimals: decimals)
            case let .decimals(decimal):
                return decimal
            }
        }
    }
}

extension AddressUri {
    var allowedBlockchainTypes: [BlockchainType]? {
        if let concreteUid: String = value(field: .blockchainUid) {
            return [BlockchainType(uid: concreteUid)]
        }

        if let type = BlockchainType.supported.first(where: { $0.uriScheme == scheme }) {
            // For any evm types uses ethereum:_ scheme
            if EvmBlockchainManager.blockchainTypes.contains(type) {
                return EvmBlockchainManager.blockchainTypes
            }

            return [type]
        }

        return nil
    }
}
