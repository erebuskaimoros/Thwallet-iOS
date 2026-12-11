import Foundation
import HsCryptoKit
import MarketKit

// Builds and strictly validates Solana native SOL `thorchain_deposit` transactions.
// Live TC Aggregator v3 (`api.thorchain.org/v3/preview`) omits `delivery.unsignedTx` for `SOL.SOL`,
// so the wallet builds a Legacy Solana wire transaction locally (SystemProgram Transfer + SPL Memo v2)
// with a 32-byte placeholder blockhash that `SolanaKit@1.1.0` refreshes before signing.
// Both locally-built and server-supplied Solana `thorchain_deposit` transactions MUST pass
// `validateVaultDeposit` before fee estimation or signing.
enum ThorChainSolanaDeposit {
    static let systemProgramId = "11111111111111111111111111111111"
    static let memoProgramV1Id = "Memo1UhkJRfHyvLMcVucJwxXeuD728EqVDDwQDxFMNo"
    static let memoProgramV2Id = "MemoSq4gqABAXKb96qnH8TysNcWxMyWCqXgDLGmfcHr"
    static let computeBudgetProgramId = "ComputeBudget111111111111111111111111111111"

    static let maxMemoUtf8Bytes = 566
    static let maxTransactionBytes = 1232
    static let maxComputeUnitLimit: UInt32 = 1_400_000
    static let maxPriorityFeeLamports: UInt64 = 100_000_000 // 0.1 SOL
    private static let maxPriorityFeeMicroLamports: UInt64 = maxPriorityFeeLamports * 1_000_000

    private static let reservedProgramIds: Set<String> = [
        systemProgramId,
        memoProgramV1Id,
        memoProgramV2Id,
        computeBudgetProgramId,
    ]

    static func exactLamports(from amountIn: Decimal, decimals: Int = 9) throws -> UInt64 {
        guard !amountIn.isNaN, amountIn > 0, decimals >= 0, decimals <= 18 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        var input = amountIn
        var scaled = Decimal()
        let calcError = NSDecimalMultiplyByPowerOf10(&scaled, &input, Int16(decimals), .plain)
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
        guard let lamports = UInt64(formatted), lamports > 0 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        return lamports
    }

    static func buildVaultDepositTransaction(
        sourceAddress: String,
        inboundAddress: String,
        amountIn: Decimal,
        decimals: Int = 9,
        memo: String
    ) throws -> Data {
        let lamports = try exactLamports(from: amountIn, decimals: decimals)
        return try buildVaultDepositTransaction(
            sourceAddress: sourceAddress,
            inboundAddress: inboundAddress,
            lamports: lamports,
            memo: memo
        )
    }

    static func buildVaultDepositTransaction(
        sourceAddress: String,
        inboundAddress: String,
        lamports: UInt64,
        memo: String
    ) throws -> Data {
        let sourceKey = try decodePublicKey(sourceAddress)
        let inboundKey = try decodePublicKey(inboundAddress)

        guard sourceKey != inboundKey,
              !reservedProgramIds.contains(sourceAddress),
              !reservedProgramIds.contains(inboundAddress),
              lamports > 0
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let trimmedMemo = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        let memoData = Data(memo.utf8)
        guard !trimmedMemo.isEmpty,
              memo == trimmedMemo,
              memoData.count <= maxMemoUtf8Bytes
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let systemProgramKey = Data(repeating: 0, count: 32)
        let memoV2Key = try decodePublicKey(memoProgramV2Id)

        var tx = Data()
        // Signatures: 1 placeholder (64 zero bytes) for the fee payer.
        tx.append(0x01)
        tx.append(Data(repeating: 0, count: 64))

        // Legacy message header: 1 required signer (writable), 0 readonly signed, 2 readonly unsigned.
        tx.append(contentsOf: [0x01, 0x00, 0x02])

        // Account keys (4 x 32 bytes): [source, inbound, SystemProgram, MemoV2].
        tx.append(0x04)
        tx.append(sourceKey)
        tx.append(inboundKey)
        tx.append(systemProgramKey)
        tx.append(memoV2Key)

        // Placeholder blockhash (32 zero bytes -> Base58 "11111111111111111111111111111111").
        // SolanaKit@1.1.0 refreshes recentBlockhash before signing when signatures.count <= 1.
        tx.append(Data(repeating: 0, count: 32))

        // Instructions (2): SystemProgram Transfer + SPL Memo v2.
        tx.append(0x02)

        // Instruction 0: SystemProgram Transfer (programIdIndex = 2, accounts = [0, 1], data = u32 LE 2 + u64 LE lamports).
        tx.append(0x02) // programIdIndex
        tx.append(0x02) // accountIndices.count
        tx.append(contentsOf: [0x00, 0x01])
        tx.append(0x0c) // data.count = 12
        tx.append(contentsOf: [0x02, 0x00, 0x00, 0x00])
        var lamportsLE = lamports.littleEndian
        withUnsafeBytes(of: &lamportsLE) { tx.append(contentsOf: $0) }

        // Instruction 1: SPL Memo v2 (programIdIndex = 3, accounts = [0], data = UTF-8 memo bytes).
        tx.append(0x03) // programIdIndex
        tx.append(0x01) // accountIndices.count
        tx.append(0x00)
        tx.append(contentsOf: try encodeCompactU16(memoData.count))
        tx.append(memoData)

        guard tx.count <= maxTransactionBytes else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        return tx
    }

    static func validateVaultDeposit(
        rawTransaction: Data,
        sourceAddress: String,
        inboundAddress: String,
        expectedLamports: UInt64,
        expectedMemo: String
    ) throws {
        let sourceKey = try decodePublicKey(sourceAddress)
        let inboundKey = try decodePublicKey(inboundAddress)
        let trimmedMemo = expectedMemo.trimmingCharacters(in: .whitespacesAndNewlines)

        guard sourceKey != inboundKey,
              !reservedProgramIds.contains(sourceAddress),
              !reservedProgramIds.contains(inboundAddress),
              expectedLamports > 0,
              !trimmedMemo.isEmpty,
              expectedMemo == trimmedMemo,
              expectedMemo.utf8.count <= maxMemoUtf8Bytes,
              !rawTransaction.isEmpty,
              rawTransaction.count <= maxTransactionBytes
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let bytes = [UInt8](rawTransaction)
        var cursor = 0

        func readBytes(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count >= 0, cursor <= bytes.count - count else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            let slice = bytes[cursor ..< (cursor + count)]
            cursor += count
            return slice
        }

        func readByte() throws -> UInt8 {
            guard cursor < bytes.count else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            let value = bytes[cursor]
            cursor += 1
            return value
        }

        func readCompactU16() throws -> Int {
            let (value, bytesRead) = try decodeCompactU16(bytes, from: cursor)
            cursor += bytesRead
            return value
        }

        // 1. Signatures: exactly 1 signer slot (our wallet as fee payer).
        let sigCount = try readCompactU16()
        guard sigCount == 1 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        _ = try readBytes(sigCount * 64)

        // 2. Message version prefix: Legacy (< 0x80) or Versioned V0 (== 0x80).
        guard cursor < bytes.count else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let isVersionedV0: Bool
        if bytes[cursor] >= 0x80 {
            guard bytes[cursor] == 0x80 else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            isVersionedV0 = true
            cursor += 1
        } else {
            isVersionedV0 = false
        }

        // 3. Message header: single writable signer (fee payer).
        let numRequiredSignatures = try readByte()
        let numReadonlySignedAccounts = try readByte()
        let numReadonlyUnsignedAccounts = try readByte()

        guard numRequiredSignatures == 1, numReadonlySignedAccounts == 0 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        // 4. Static account keys.
        let keyCount = try readCompactU16()
        guard keyCount >= 2,
              keyCount <= 255,
              Int(numRequiredSignatures) + Int(numReadonlyUnsignedAccounts) <= keyCount
        else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let allowedAccountKeys: Set<String> = [
            sourceAddress,
            inboundAddress,
            systemProgramId,
            memoProgramV1Id,
            memoProgramV2Id,
            computeBudgetProgramId,
        ]

        var accountKeys = [String]()
        accountKeys.reserveCapacity(keyCount)
        var seenKeys = Set<String>()
        seenKeys.reserveCapacity(keyCount)

        for _ in 0 ..< keyCount {
            let keySlice = try readBytes(32)
            let encoded = Base58.encode(Data(keySlice))
            guard allowedAccountKeys.contains(encoded), seenKeys.insert(encoded).inserted else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            accountKeys.append(encoded)
        }

        guard accountKeys[0] == sourceAddress, accountKeys[1] == inboundAddress else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        // 5. Recent blockhash (32 bytes).
        _ = try readBytes(32)

        // 6. Instructions.
        let ixCount = try readCompactU16()
        guard ixCount >= 2 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        struct DecodedInstruction {
            let programIdIndex: Int
            let accountIndices: [Int]
            let data: [UInt8]
        }

        var instructions = [DecodedInstruction]()
        instructions.reserveCapacity(ixCount)

        for _ in 0 ..< ixCount {
            let programIdIndex = Int(try readByte())
            guard programIdIndex < accountKeys.count else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }

            let acctCount = try readCompactU16()
            let acctSlice = try readBytes(acctCount)
            var accountIndices = [Int]()
            accountIndices.reserveCapacity(acctCount)
            for rawIndex in acctSlice {
                let index = Int(rawIndex)
                guard index < accountKeys.count else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                accountIndices.append(index)
            }

            let dataLen = try readCompactU16()
            let dataSlice = try readBytes(dataLen)
            instructions.append(DecodedInstruction(
                programIdIndex: programIdIndex,
                accountIndices: accountIndices,
                data: Array(dataSlice)
            ))
        }

        // 7. V0 Address Lookup Tables: strictly forbidden (must be 0).
        if isVersionedV0 {
            let altCount = try readCompactU16()
            guard altCount == 0 else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        // 8. No trailing unparsed bytes.
        guard cursor == bytes.count else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        // 9. Strict instruction allowlist: ComputeBudget (capped priority fee) +
        // exactly 1 SystemProgram Transfer + exactly 1 Memo (exact UTF-8 bytes).
        // Only the fee payer (sourceAddress) and vault (inboundAddress) may be writable accounts.
        let writableUnsignedEnd = accountKeys.count - Int(numReadonlyUnsignedAccounts)
        guard writableUnsignedEnd == 2 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let expectedMemoBytes = Array(expectedMemo.utf8)
        var computeUnitLimit: UInt32?
        var computeUnitPrice: UInt64?
        var transferCount = 0
        var memoCount = 0

        for ix in instructions {
            let programId = accountKeys[ix.programIdIndex]

            switch programId {
            case computeBudgetProgramId:
                guard ix.accountIndices.isEmpty, let discriminator = ix.data.first else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }
                switch discriminator {
                case 2:
                    // SetComputeUnitLimit (u32 LE), at most once, 1...1_400_000.
                    guard ix.data.count == 5, computeUnitLimit == nil else {
                        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                    }
                    let units = readUInt32LE(ix.data, offset: 1)
                    guard units >= 1, units <= maxComputeUnitLimit else {
                        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                    }
                    computeUnitLimit = units

                case 3:
                    // SetComputeUnitPrice (u64 LE), at most once, <= Int64.max (no MSB-set u64).
                    guard ix.data.count == 9, computeUnitPrice == nil else {
                        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                    }
                    let price = readUInt64LE(ix.data, offset: 1)
                    guard price <= UInt64(Int64.max) else {
                        throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                    }
                    computeUnitPrice = price

                default:
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }

            case systemProgramId:
                guard ix.accountIndices.count == 2,
                      ix.data.count == 12,
                      ix.data[0] == 2, ix.data[1] == 0, ix.data[2] == 0, ix.data[3] == 0
                else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }

                let fromIndex = ix.accountIndices[0]
                let toIndex = ix.accountIndices[1]
                guard fromIndex == 0,
                      accountKeys[fromIndex] == sourceAddress,
                      toIndex == 1,
                      accountKeys[toIndex] == inboundAddress
                else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }

                let lamports = readUInt64LE(ix.data, offset: 4)
                guard lamports == expectedLamports else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }

                transferCount += 1

            case memoProgramV1Id, memoProgramV2Id:
                // Compare exact UTF-8 bytes so Unicode canonical equivalence (NFC vs NFD) cannot slip past.
                guard ix.accountIndices.allSatisfy({ accountKeys[$0] == sourceAddress }),
                      ix.data.count <= maxMemoUtf8Bytes,
                      ix.data == expectedMemoBytes
                else {
                    throw USwapMultiSwapProvider.SwapError.invalidTransactionData
                }

                memoCount += 1

            default:
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        // Priority fee safety: require paired SetComputeUnitLimit whenever SetComputeUnitPrice is set,
        // and cap total priority fee ceil(cuLimit * cuPrice / 1_000_000) <= 0.1 SOL.
        if let cuPrice = computeUnitPrice {
            guard let cuLimit = computeUnitLimit else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            let (totalMicroLamports, overflow) = UInt64(cuLimit).multipliedReportingOverflow(by: cuPrice)
            guard !overflow, totalMicroLamports <= maxPriorityFeeMicroLamports else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
        }

        guard transferCount == 1, memoCount == 1 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
    }

    static func decodePublicKey(_ address: String) throws -> Data {
        guard !address.isEmpty else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let decoded = Base58.decode(address)
        guard decoded.count == 32, Base58.encode(decoded) == address else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        return decoded
    }

    static func encodeCompactU16(_ value: Int) throws -> [UInt8] {
        guard value >= 0, value <= 0xFFFF else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        var remaining = value
        var bytes = [UInt8]()
        while true {
            var elem = UInt8(remaining & 0x7F)
            remaining >>= 7
            if remaining == 0 {
                bytes.append(elem)
                break
            }
            elem |= 0x80
            bytes.append(elem)
        }
        return bytes
    }

    static func decodeCompactU16(_ bytes: [UInt8], from start: Int) throws -> (value: Int, bytesRead: Int) {
        guard start < bytes.count else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        let b0 = bytes[start]
        if (b0 & 0x80) == 0 {
            return (Int(b0), 1)
        }

        guard start + 1 < bytes.count else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let b1 = bytes[start + 1]
        if (b1 & 0x80) == 0 {
            // Non-canonical encoding (e.g. [0x80, 0x00]) is rejected.
            guard b1 != 0 else {
                throw USwapMultiSwapProvider.SwapError.invalidTransactionData
            }
            return (Int(b0 & 0x7F) | (Int(b1) << 7), 2)
        }

        guard start + 2 < bytes.count else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }
        let b2 = bytes[start + 2]
        // Third byte must terminate the shortvec, be non-zero (canonical), and fit in UInt16 (<= 0x03).
        guard (b2 & 0x80) == 0, b2 > 0, b2 <= 0x03 else {
            throw USwapMultiSwapProvider.SwapError.invalidTransactionData
        }

        return (Int(b0 & 0x7F) | (Int(b1 & 0x7F) << 7) | (Int(b2) << 14), 3)
    }

    private static func readUInt32LE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in (0 ..< 4).reversed() {
            value = (value << 8) | UInt32(bytes[offset + index])
        }
        return value
    }

    private static func readUInt64LE(_ bytes: [UInt8], offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in (0 ..< 8).reversed() {
            value = (value << 8) | UInt64(bytes[offset + index])
        }
        return value
    }
}
