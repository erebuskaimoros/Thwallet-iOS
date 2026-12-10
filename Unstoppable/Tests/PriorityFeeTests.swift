import EvmKit
import Testing
@testable import WalletCore

struct PriorityFeeTests {
    // MARK: EvmTransactionService

    @Test func prioritizedLegacy() {
        #expect(EvmTransactionService.prioritizedLegacy(gasPrice: .legacy(gasPrice: 100), feePriority: .standard) == .legacy(gasPrice: 100))
        #expect(EvmTransactionService.prioritizedLegacy(gasPrice: .legacy(gasPrice: 100), feePriority: .priority) == .legacy(gasPrice: 120))
        #expect(EvmTransactionService.prioritizedLegacy(gasPrice: .legacy(gasPrice: 1), feePriority: .priority) == .legacy(gasPrice: 2))
        // Scaling would overflow: the price is returned unscaled instead of trapping
        #expect(EvmTransactionService.prioritizedLegacy(gasPrice: .legacy(gasPrice: Int.max / 100), feePriority: .priority) == .legacy(gasPrice: Int.max / 100))

        let eip1559 = GasPrice.eip1559(maxFeePerGas: 200, maxPriorityFeePerGas: 10)
        #expect(EvmTransactionService.prioritizedLegacy(gasPrice: eip1559, feePriority: .priority) == eip1559)
    }

    // MARK: Bitcoin

    @Test func bitcoinRecommendedRate() {
        #expect(BitcoinFeeRateProvider.recommendedRate(fastest: 20, halfHour: 10) == 20)
        #expect(BitcoinFeeRateProvider.recommendedRate(fastest: 0, halfHour: 10) == 10)
        #expect(BitcoinFeeRateProvider.recommendedRate(fastest: 8, halfHour: 10) == 10)
    }
}
