import BigInt
import Foundation
import HsCryptoKit
import MarketKit
import TronKit

// Strict validation for TRON `thorchain_deposit` server-built transactions before fee estimation
// or signing. Because `TronKit@1.5.2` signs `createdTransaction.txID` directly without verifying
// `SHA256(raw_data_hex) == txID` or cross-checking `raw_data` JSON against `raw_data_hex` protobuf,
// we verify ALL THREE layers here:
// 1. `SHA256(raw_data_hex) == txID`, explicit `visible == false` (41-prefixed hex addresses),
//    and no top-level `"Error"`.
// 2. Pure-Swift protobuf decode of `raw_data_hex` (`Protocol_Transaction.raw` -> single Contract ->
//    `TransferContract` or `TriggerSmartContract`), enforcing 32-bit protobuf tags, rejecting unknown
//    and duplicate fields, and cross-checking ALL header/contract fields against JSON `raw_data`.
// 3. Owner, vault/contract target, exact amount, call_value/token fields, ABI calldata, and exact
//    UTF-8 swap memo bytes (`raw_data.data` or `depositWithExpiry` calldata) match the verified route.
enum ThorChainTronDeposit {
    struct ValidatedTransaction: Equatable {
        let txID: Data
        let rawDataHex: Data
        let requiresFeeCallValueNormalization: Bool
    }

    enum DecodedContract: Equatable {
        case transfer(ownerAddress: Data, toAddress: Data, amount: Int64)
        case triggerSmartContract(
            ownerAddress: Data,
            contractAddress: Data,
            callValue: Int64,
            data: Data,
            callTokenValue: Int64,
            tokenId: Int64
        )
    }

    struct DecodedRawTransaction: Equatable {
        let refBlockBytes: Data
        let refBlockNum: Int64
        let refBlockHash: Data
        let expiration: Int64
        let data: Data
        let timestamp: Int64
        let feeLimit: Int64
        let typeUrl: String
        let contract: DecodedContract
    }

    private static let transferContractType: UInt64 = 1
    private static let triggerSmartContractType: UInt64 = 31
    private static let transferTypeUrl = "type.googleapis.com/protocol.TransferContract"
    private static let triggerSmartContractTypeUrl = "type.googleapis.com/protocol.TriggerSmartContract"
    private static let trc20TransferSelector: [UInt8] = [0xa9, 0x05, 0x9c, 0xbb]
    private static let depositWithExpirySelector: [UInt8] = [0x44, 0xbc, 0x93, 0x7b]
    private static let zeroAddress20 = Data(repeating: 0, count: 20)

    static func validateVaultDeposit(
        jsonObject: [String: Any],
        execution: USwapMultiSwapApi.Execution?,
        tokenIn: Token,
        amountIn: Decimal,
        ownerAddress: TronKit.Address
    ) throws -> ValidatedTransaction {
        guard case let .thorchainDeposit(_, inboundAddress, memo, delivery, _, _, _, _) = execution else {
            throw USwapMultiSwapProvider.SwapError.noTransactionData
        }

        guard tokenIn.blockchainType == .tron else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let trimmedMemo = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMemo.isEmpty, memo == trimmedMemo else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let expectedMemoBytes = Data(memo.utf8)

        let expectedOwner = ownerAddress.raw
        guard expectedOwner.count == 21, expectedOwner[0] == 0x41 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let expectedInbound = try normalizeAddress(inboundAddress)
        let expectedRawAmount = try exactRawAmount(amountIn: amountIn, tokenIn: tokenIn)

        // Reject any TronGrid/aggregator top-level `"Error"` field.
        if let rawError = jsonObject["Error"] {
            if let errorString = rawError as? String {
                guard errorString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            } else if !(rawError is NSNull) {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        // Require explicit boolean `visible == false` (41-prefixed hex addresses).
        guard let rawVisible = jsonObject["visible"],
              let visible = strictBool(rawVisible),
              !visible
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        guard let txIDHex = jsonObject["txID"] as? String,
              let txID = decodeHex(txIDHex, allowEmpty: false),
              txID.count == 32,
              let rawDataHexString = jsonObject["raw_data_hex"] as? String,
              let rawDataHex = decodeHex(rawDataHexString, allowEmpty: false)
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        // Integrity check: `TronKit` signs `txID` directly, so `txID` MUST equal `SHA256(raw_data_hex)`.
        guard Crypto.sha256(rawDataHex) == txID else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        // Decode the signed protobuf bytes directly.
        let decodedProto = try decodeRawTransactionProtobuf(rawDataHex)

        // Cross-check JSON `raw_data` envelope against decoded protobuf.
        guard let rawDataJson = jsonObject["raw_data"] as? [String: Any],
              let contractsJson = rawDataJson["contract"] as? [[String: Any]],
              contractsJson.count == 1,
              let contractJson = contractsJson.first,
              let contractTypeName = contractJson["type"] as? String,
              let parameterJson = contractJson["parameter"] as? [String: Any],
              let jsonTypeUrl = parameterJson["type_url"] as? String,
              let valueJson = parameterJson["value"] as? [String: Any]
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        // Reject injected JSON `auths`, `scripts`, `Permission_id`, `provider`, or `ContractName`.
        if let rawAuths = rawDataJson["auths"] {
            guard let authsArray = rawAuths as? [Any], authsArray.isEmpty else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }
        if let rawScripts = rawDataJson["scripts"] {
            guard let scriptsHex = rawScripts as? String, scriptsHex.isEmpty else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }
        for permissionKey in ["Permission_id", "permission_id"] {
            if let rawPermissionId = contractJson[permissionKey] {
                guard let permissionId = strictInt64(rawPermissionId), permissionId == 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            }
        }
        for emptyContractKey in ["provider", "ContractName"] {
            if let rawValue = contractJson[emptyContractKey] {
                guard let strValue = rawValue as? String, strValue.isEmpty else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            }
        }

        // Cross-check `Transaction.raw` header and `fee_limit` fields between JSON and protobuf.
        try crossCheckOptionalHexField(rawDataJson["ref_block_bytes"], expected: decodedProto.refBlockBytes)
        try crossCheckOptionalInt64Field(rawDataJson["ref_block_num"], expected: decodedProto.refBlockNum)
        try crossCheckOptionalHexField(rawDataJson["ref_block_hash"], expected: decodedProto.refBlockHash)
        try crossCheckOptionalInt64Field(rawDataJson["expiration"], expected: decodedProto.expiration)
        try crossCheckOptionalInt64Field(rawDataJson["timestamp"], expected: decodedProto.timestamp)
        try crossCheckOptionalInt64Field(rawDataJson["fee_limit"], expected: decodedProto.feeLimit)

        // Cross-check top-level `raw_data.data` hex against protobuf field 10 `data`.
        try crossCheckOptionalHexField(rawDataJson["data"], expected: decodedProto.data)

        var requiresFeeCallValueNormalization = false

        switch decodedProto.contract {
        case let .transfer(protoOwner, protoTo, protoAmount):
            guard tokenIn.type.isNative,
                  contractTypeName == "TransferContract",
                  jsonTypeUrl == transferTypeUrl,
                  decodedProto.typeUrl == transferTypeUrl
            else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            let jsonOwner = try decodeHexAddress(valueJson["owner_address"])
            let jsonTo = try decodeHexAddress(valueJson["to_address"])
            guard let rawJsonAmount = valueJson["amount"],
                  let jsonAmount = strictInt64(rawJsonAmount),
                  protoOwner == expectedOwner,
                  jsonOwner == protoOwner,
                  protoTo == expectedInbound,
                  jsonTo == protoTo,
                  protoAmount > 0,
                  jsonAmount == protoAmount,
                  BigUInt(protoAmount) == expectedRawAmount
            else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            // Native TRX `TransferContract` carries exact UTF-8 swap memo bytes in `raw_data.data` (field 10).
            guard decodedProto.data == expectedMemoBytes else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

        case let .triggerSmartContract(protoOwner, protoContract, protoCallValue, protoCalldata, protoCallTokenValue, protoTokenId):
            guard contractTypeName == "TriggerSmartContract",
                  jsonTypeUrl == triggerSmartContractTypeUrl,
                  decodedProto.typeUrl == triggerSmartContractTypeUrl,
                  protoCallValue >= 0,
                  protoCallTokenValue == 0,
                  protoTokenId == 0
            else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            let jsonOwner = try decodeHexAddress(valueJson["owner_address"])
            let jsonContract = try decodeHexAddress(valueJson["contract_address"])
            guard protoOwner == expectedOwner,
                  jsonOwner == protoOwner,
                  jsonContract == protoContract
            else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            // Cross-check `call_value`, `call_token_value`, `token_id`, and `data` in JSON.
            if let rawCallValue = valueJson["call_value"] {
                guard let jsonCallValue = strictInt64(rawCallValue), jsonCallValue == protoCallValue else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            } else {
                // Live `api.thorchain.org/v3` omits `"call_value"` for 0-TRX TRC-20 calls.
                guard protoCallValue == 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                requiresFeeCallValueNormalization = true
            }

            if let rawCallTokenValue = valueJson["call_token_value"] {
                guard let jsonCallTokenValue = strictInt64(rawCallTokenValue), jsonCallTokenValue == 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            }

            if let rawTokenId = valueJson["token_id"] {
                guard let jsonTokenId = strictInt64(rawTokenId), jsonTokenId == 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            }

            guard let jsonCalldataHex = valueJson["data"] as? String,
                  let jsonCalldata = decodeHex(jsonCalldataHex, allowEmpty: false),
                  jsonCalldata == protoCalldata
            else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            let expectedInbound20 = Data(expectedInbound.dropFirst(1))
            let calldataBytes = [UInt8](protoCalldata)
            guard calldataBytes.count >= 4 else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            let selector = Array(calldataBytes[0 ..< 4])

            switch tokenIn.type {
            case let .eip20(tokenAddress):
                guard protoCallValue == 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                let expectedToken21 = try normalizeAddress(tokenAddress)
                let expectedToken20 = Data(expectedToken21.dropFirst(1))

                if selector == trc20TransferSelector {
                    // Direct TRC-20 `transfer(address,uint256)` + exact top-level `raw_data.data` memo
                    // (live `api.thorchain.org/v3` `TRON.USDT` shape).
                    guard protoContract == expectedToken21 else {
                        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                    }
                    try validateTrc20TransferCalldata(
                        calldataBytes,
                        expectedRecipient20: expectedInbound20,
                        expectedAmount: expectedRawAmount
                    )
                    guard decodedProto.data == expectedMemoBytes else {
                        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                    }
                } else if selector == depositWithExpirySelector {
                    // THORChain router `depositWithExpiry(vault,asset,amount,memo,expiry)`.
                    guard let routerRaw = delivery.router?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !routerRaw.isEmpty,
                          protoContract == (try normalizeAddress(routerRaw))
                    else {
                        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                    }
                    try validateDepositWithExpiryCalldata(
                        calldataBytes,
                        expectedVault20: expectedInbound20,
                        expectedAsset20: expectedToken20,
                        expectedAmount: expectedRawAmount,
                        expectedMemoBytes: expectedMemoBytes
                    )
                    if !decodedProto.data.isEmpty {
                        guard decodedProto.data == expectedMemoBytes else {
                            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                        }
                    }
                } else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }

            case .native:
                // Native TRX via THORChain router `depositWithExpiry` (if ever routed through router).
                guard selector == depositWithExpirySelector,
                      let routerRaw = delivery.router?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !routerRaw.isEmpty,
                      protoContract == (try normalizeAddress(routerRaw)),
                      protoCallValue > 0,
                      BigUInt(protoCallValue) == expectedRawAmount
                else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                try validateDepositWithExpiryCalldata(
                    calldataBytes,
                    expectedVault20: expectedInbound20,
                    expectedAsset20: zeroAddress20,
                    expectedAmount: expectedRawAmount,
                    expectedMemoBytes: expectedMemoBytes
                )
                if !decodedProto.data.isEmpty {
                    guard decodedProto.data == expectedMemoBytes else {
                        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                    }
                }

            default:
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        return ValidatedTransaction(
            txID: txID,
            rawDataHex: rawDataHex,
            requiresFeeCallValueNormalization: requiresFeeCallValueNormalization
        )
    }

    // Returns a copy of `jsonObject` with `"call_value": 0` injected into `TriggerSmartContract`
    // ONLY when omitted. Used exclusively for `TronKit@1.5.2` fee estimation so `TriggerSmartContract(map:)`
    // does not throw while the original validated transaction JSON is broadcast untouched.
    static func normalizingMissingCallValueForFeeEstimation(_ jsonObject: [String: Any]) -> [String: Any] {
        guard var rawData = jsonObject["raw_data"] as? [String: Any],
              var contracts = rawData["contract"] as? [[String: Any]],
              var firstContract = contracts.first,
              (firstContract["type"] as? String) == "TriggerSmartContract",
              var parameter = firstContract["parameter"] as? [String: Any],
              var value = parameter["value"] as? [String: Any],
              value["call_value"] == nil
        else {
            return jsonObject
        }

        value["call_value"] = 0
        parameter["value"] = value
        firstContract["parameter"] = parameter
        contracts[0] = firstContract
        rawData["contract"] = contracts

        var normalized = jsonObject
        normalized["raw_data"] = rawData
        return normalized
    }

    // MARK: - Protobuf Wire Reader

    static func decodeRawTransactionProtobuf(_ rawDataHex: Data) throws -> DecodedRawTransaction {
        let bytes = [UInt8](rawDataHex)
        guard !bytes.isEmpty else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        var cursor = 0
        var refBlockBytes = Data()
        var refBlockNum: Int64 = 0
        var refBlockHash = Data()
        var expiration: Int64 = 0
        var memoData = Data()
        var contracts = [Data]()
        var timestamp: Int64 = 0
        var feeLimit: Int64 = 0
        var seenFields = Set<UInt64>()

        while cursor < bytes.count {
            let (fieldNumber, wireType) = try readTag(bytes, cursor: &cursor)
            switch fieldNumber {
            case 1:
                guard wireType == 2, seenFields.insert(1).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                refBlockBytes = try readLengthDelimited(bytes, cursor: &cursor)
            case 3:
                guard wireType == 0, seenFields.insert(3).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                refBlockNum = Int64(bitPattern: try readVarint(bytes, cursor: &cursor))
                guard refBlockNum >= 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            case 4:
                guard wireType == 2, seenFields.insert(4).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                refBlockHash = try readLengthDelimited(bytes, cursor: &cursor)
            case 8:
                guard wireType == 0, seenFields.insert(8).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                expiration = Int64(bitPattern: try readVarint(bytes, cursor: &cursor))
                guard expiration >= 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            case 9:
                // Reject `auths` on standard single-signer vault deposits.
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            case 10:
                guard wireType == 2, seenFields.insert(10).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                memoData = try readLengthDelimited(bytes, cursor: &cursor)
            case 11:
                guard wireType == 2 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                contracts.append(try readLengthDelimited(bytes, cursor: &cursor))
            case 12:
                guard wireType == 2, seenFields.insert(12).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                let scripts = try readLengthDelimited(bytes, cursor: &cursor)
                guard scripts.isEmpty else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            case 14:
                guard wireType == 0, seenFields.insert(14).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                timestamp = Int64(bitPattern: try readVarint(bytes, cursor: &cursor))
                guard timestamp >= 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            case 18:
                guard wireType == 0, seenFields.insert(18).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                feeLimit = Int64(bitPattern: try readVarint(bytes, cursor: &cursor))
                guard feeLimit >= 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            default:
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        guard contracts.count == 1 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let (contractType, parameterBytes) = try decodeContractEnvelope(contracts[0])
        let (typeUrl, innerValue) = try decodeAny(parameterBytes)

        let decodedContract: DecodedContract
        switch contractType {
        case transferContractType:
            guard typeUrl == transferTypeUrl else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            decodedContract = try decodeTransferContract(innerValue)

        case triggerSmartContractType:
            guard typeUrl == triggerSmartContractTypeUrl else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            decodedContract = try decodeTriggerSmartContract(innerValue)

        default:
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        return DecodedRawTransaction(
            refBlockBytes: refBlockBytes,
            refBlockNum: refBlockNum,
            refBlockHash: refBlockHash,
            expiration: expiration,
            data: memoData,
            timestamp: timestamp,
            feeLimit: feeLimit,
            typeUrl: typeUrl,
            contract: decodedContract
        )
    }

    private static func decodeContractEnvelope(_ contractData: Data) throws -> (type: UInt64, parameter: Data) {
        let bytes = [UInt8](contractData)
        var cursor = 0
        var contractType: UInt64 = 0
        var parameterBytes: Data?
        var seenFields = Set<UInt64>()

        while cursor < bytes.count {
            let (fieldNumber, wireType) = try readTag(bytes, cursor: &cursor)
            switch fieldNumber {
            case 1:
                guard wireType == 0, seenFields.insert(1).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                let rawType = try readVarint(bytes, cursor: &cursor)
                guard rawType <= UInt64(Int32.max) else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                contractType = rawType
            case 2:
                guard wireType == 2, seenFields.insert(2).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                parameterBytes = try readLengthDelimited(bytes, cursor: &cursor)
            case 3:
                guard wireType == 2, seenFields.insert(3).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                let provider = try readLengthDelimited(bytes, cursor: &cursor)
                guard provider.isEmpty else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            case 4:
                guard wireType == 2, seenFields.insert(4).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                let contractName = try readLengthDelimited(bytes, cursor: &cursor)
                guard contractName.isEmpty else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            case 5:
                guard wireType == 0, seenFields.insert(5).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                let permissionId = try readVarint(bytes, cursor: &cursor)
                guard permissionId == 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            default:
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        guard let parameterBytes else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        return (contractType, parameterBytes)
    }

    private static func decodeAny(_ anyData: Data) throws -> (typeUrl: String, value: Data) {
        let bytes = [UInt8](anyData)
        var cursor = 0
        var typeUrl = ""
        var value = Data()
        var seenFields = Set<UInt64>()

        while cursor < bytes.count {
            let (fieldNumber, wireType) = try readTag(bytes, cursor: &cursor)
            switch fieldNumber {
            case 1:
                guard wireType == 2, seenFields.insert(1).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                let raw = try readLengthDelimited(bytes, cursor: &cursor)
                guard let decoded = String(data: raw, encoding: .utf8) else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                typeUrl = decoded
            case 2:
                guard wireType == 2, seenFields.insert(2).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                value = try readLengthDelimited(bytes, cursor: &cursor)
            default:
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        return (typeUrl, value)
    }

    private static func decodeTransferContract(_ payload: Data) throws -> DecodedContract {
        let bytes = [UInt8](payload)
        var cursor = 0
        var ownerAddress = Data()
        var toAddress = Data()
        var amount: Int64 = 0
        var seenFields = Set<UInt64>()

        while cursor < bytes.count {
            let (fieldNumber, wireType) = try readTag(bytes, cursor: &cursor)
            switch fieldNumber {
            case 1:
                guard wireType == 2, seenFields.insert(1).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                ownerAddress = try readLengthDelimited(bytes, cursor: &cursor)
            case 2:
                guard wireType == 2, seenFields.insert(2).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                toAddress = try readLengthDelimited(bytes, cursor: &cursor)
            case 3:
                guard wireType == 0, seenFields.insert(3).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                amount = Int64(bitPattern: try readVarint(bytes, cursor: &cursor))
            default:
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        guard ownerAddress.count == 21, ownerAddress[0] == 0x41,
              toAddress.count == 21, toAddress[0] == 0x41
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        return .transfer(ownerAddress: ownerAddress, toAddress: toAddress, amount: amount)
    }

    private static func decodeTriggerSmartContract(_ payload: Data) throws -> DecodedContract {
        let bytes = [UInt8](payload)
        var cursor = 0
        var ownerAddress = Data()
        var contractAddress = Data()
        var callValue: Int64 = 0
        var data = Data()
        var callTokenValue: Int64 = 0
        var tokenId: Int64 = 0
        var seenFields = Set<UInt64>()

        while cursor < bytes.count {
            let (fieldNumber, wireType) = try readTag(bytes, cursor: &cursor)
            switch fieldNumber {
            case 1:
                guard wireType == 2, seenFields.insert(1).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                ownerAddress = try readLengthDelimited(bytes, cursor: &cursor)
            case 2:
                guard wireType == 2, seenFields.insert(2).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                contractAddress = try readLengthDelimited(bytes, cursor: &cursor)
            case 3:
                guard wireType == 0, seenFields.insert(3).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                callValue = Int64(bitPattern: try readVarint(bytes, cursor: &cursor))
            case 4:
                guard wireType == 2, seenFields.insert(4).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                data = try readLengthDelimited(bytes, cursor: &cursor)
            case 5:
                guard wireType == 0, seenFields.insert(5).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                callTokenValue = Int64(bitPattern: try readVarint(bytes, cursor: &cursor))
            case 6:
                guard wireType == 0, seenFields.insert(6).inserted else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                tokenId = Int64(bitPattern: try readVarint(bytes, cursor: &cursor))
            default:
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        guard ownerAddress.count == 21, ownerAddress[0] == 0x41,
              contractAddress.count == 21, contractAddress[0] == 0x41
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        return .triggerSmartContract(
            ownerAddress: ownerAddress,
            contractAddress: contractAddress,
            callValue: callValue,
            data: data,
            callTokenValue: callTokenValue,
            tokenId: tokenId
        )
    }

    private static func readTag(_ bytes: [UInt8], cursor: inout Int) throws -> (fieldNumber: UInt64, wireType: UInt64) {
        let tag = try readVarint(bytes, cursor: &cursor)
        // Enforce 32-bit tag bound so Java-Tron `CodedInputStream.readRawVarint32()` cannot
        // truncate a 64-bit tag into a smuggled field number.
        guard tag <= UInt64(UInt32.max) else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let fieldNumber = tag >> 3
        let wireType = tag & 0x07
        guard fieldNumber > 0 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        return (fieldNumber, wireType)
    }

    private static func readVarint(_ bytes: [UInt8], cursor: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0

        for _ in 0 ..< 10 {
            guard cursor < bytes.count else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            let byte = bytes[cursor]
            cursor += 1

            if shift == 63 {
                // 10th byte may carry at most bit 63 (0x01) and must terminate (no continuation bit).
                guard (byte & 0xFE) == 0 else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
            }

            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
        }

        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
    }

    private static func readLengthDelimited(_ bytes: [UInt8], cursor: inout Int) throws -> Data {
        let rawLength = try readVarint(bytes, cursor: &cursor)
        guard rawLength <= UInt64(bytes.count - cursor) else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let length = Int(rawLength)
        let slice = bytes[cursor ..< (cursor + length)]
        cursor += length
        return Data(slice)
    }

    // MARK: - ABI Calldata Validation

    private static func validateTrc20TransferCalldata(
        _ bytes: [UInt8],
        expectedRecipient20: Data,
        expectedAmount: BigUInt
    ) throws {
        // 4-byte selector `a9059cbb` + 32-byte recipient address + 32-byte uint256 amount.
        guard bytes.count == 68,
              Array(bytes[0 ..< 4]) == trc20TransferSelector,
              bytes[4 ..< 16].allSatisfy({ $0 == 0 }),
              Data(bytes[16 ..< 36]) == expectedRecipient20
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let amount = BigUInt(Data(bytes[36 ..< 68]))
        guard amount == expectedAmount else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
    }

    private static func validateDepositWithExpiryCalldata(
        _ bytes: [UInt8],
        expectedVault20: Data,
        expectedAsset20: Data,
        expectedAmount: BigUInt,
        expectedMemoBytes: Data
    ) throws {
        // 4-byte selector `44bc937b` + 5 static ABI words (vault, asset, amount, memoOffset, expiry).
        guard bytes.count >= 4 + 32 * 5,
              Array(bytes[0 ..< 4]) == depositWithExpirySelector
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        func abiAddress20(wordIndex: Int) -> Data? {
            let start = 4 + wordIndex * 32
            guard bytes[start ..< (start + 12)].allSatisfy({ $0 == 0 }) else {
                return nil
            }
            return Data(bytes[(start + 12) ..< (start + 32)])
        }

        func abiWordUInt(wordIndex: Int) -> BigUInt {
            let start = 4 + wordIndex * 32
            return BigUInt(Data(bytes[start ..< (start + 32)]))
        }

        guard abiAddress20(wordIndex: 0) == expectedVault20,
              abiAddress20(wordIndex: 1) == expectedAsset20,
              abiWordUInt(wordIndex: 2) == expectedAmount
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let bodyByteCount = bytes.count - 4
        let memoOffsetBig = abiWordUInt(wordIndex: 3)
        // Dynamic memo MUST start at or after the 5 static words (160B) on a 32-byte boundary.
        guard memoOffsetBig >= BigUInt(5 * 32),
              memoOffsetBig % 32 == 0,
              memoOffsetBig <= BigUInt(bodyByteCount)
        else {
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
        // Compare exact UTF-8 bytes so Unicode canonical equivalence (NFC vs NFD) cannot slip past.
        guard memoData == expectedMemoBytes else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
    }

    // MARK: - Normalization & Parsing Helpers

    private static func crossCheckOptionalHexField(_ rawJsonValue: Any?, expected: Data) throws {
        if let rawJsonValue {
            guard let hex = rawJsonValue as? String,
                  let decoded = decodeHex(hex, allowEmpty: true),
                  decoded == expected
            else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        } else {
            guard expected.isEmpty else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }
    }

    private static func crossCheckOptionalInt64Field(_ rawJsonValue: Any?, expected: Int64) throws {
        if let rawJsonValue {
            guard let value = strictInt64(rawJsonValue), value == expected else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        } else {
            guard expected == 0 else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }
    }

    static func normalizeAddress(_ address: String) throws -> Data {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, address == trimmed else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        if let base58Address = try? TronKit.Address(address: trimmed) {
            return base58Address.raw
        }

        if let hexBytes = decodeHex(trimmed, allowEmpty: false),
           hexBytes.count == 21,
           hexBytes[0] == 0x41
        {
            return hexBytes
        }

        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
    }

    private static func decodeHexAddress(_ value: Any?) throws -> Data {
        guard let hex = value as? String,
              let bytes = decodeHex(hex, allowEmpty: false),
              bytes.count == 21,
              bytes[0] == 0x41
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        return bytes
    }

    static func decodeHex(_ hex: String, allowEmpty: Bool) -> Data? {
        if hex.isEmpty {
            return allowEmpty ? Data() : nil
        }
        let utf8 = Array(hex.utf8)
        guard utf8.count % 2 == 0 else {
            return nil
        }

        func nibble(_ ascii: UInt8) -> UInt8? {
            switch ascii {
            case 48 ... 57: ascii - 48       // '0'...'9'
            case 65 ... 70: ascii - 65 + 10  // 'A'...'F'
            case 97 ... 102: ascii - 97 + 10 // 'a'...'f'
            default: nil
            }
        }

        var data = Data()
        data.reserveCapacity(utf8.count / 2)

        var index = 0
        while index < utf8.count {
            guard let high = nibble(utf8[index]), let low = nibble(utf8[index + 1]) else {
                return nil
            }
            data.append((high << 4) | low)
            index += 2
        }

        return data
    }

    static func exactRawAmount(amountIn: Decimal, tokenIn: Token) throws -> BigUInt {
        guard !amountIn.isNaN, amountIn > 0, tokenIn.decimals >= 0, tokenIn.decimals <= 30 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        var input = amountIn
        var scaled = Decimal()
        let calcError = NSDecimalMultiplyByPowerOf10(&scaled, &input, Int16(tokenIn.decimals), .plain)
        guard calcError == .noError, !scaled.isNaN, scaled > 0 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        guard scaled == rounded else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        var integerDecimal = rounded
        let formatted = NSDecimalString(&integerDecimal, Locale(identifier: "en_US_POSIX"))
        guard let raw = BigUInt(formatted), raw > 0 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        return raw
    }

    private static func strictBool(_ value: Any) -> Bool? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return nil
            }
            return number.boolValue
        }
        return value as? Bool
    }

    private static func strictInt64(_ value: Any) -> Int64? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else {
                return nil
            }
            let intValue = number.int64Value
            guard Decimal(intValue) == number.decimalValue else {
                return nil
            }
            return intValue
        }
        if let intValue = value as? Int64 {
            return intValue
        }
        if let intValue = value as? Int {
            return Int64(intValue)
        }
        return nil
    }
}
