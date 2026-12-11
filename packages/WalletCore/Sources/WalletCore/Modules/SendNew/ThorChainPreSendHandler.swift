import BigInt
import Combine
import Foundation
import MarketKit
import RxSwift
import ThorChainKit

protocol IThorChainPreSendAdapter: AnyObject {
    var balanceState: AdapterState { get }
    var balanceStateUpdatedObservable: Observable<AdapterState> { get }
    var balanceData: BalanceData { get }
    var balanceDataUpdatedObservable: Observable<BalanceData> { get }
    var fee: Decimal { get }
    var isNativeCoin: Bool { get }
    var runeAvailableBalance: Decimal { get }
}

extension ThorChainAdapter: IThorChainPreSendAdapter {}

final class ThorChainPreSendHandler: PreSendHandler, IPreSendHandler {
    let token: Token
    private let adapter: any IThorChainPreSendAdapter
    private let stateSubject = PassthroughSubject<AdapterState, Never>()
    private let balanceSubject = PassthroughSubject<Decimal, Never>()
    private let disposeBag = DisposeBag()

    override class func instance(wallet: Wallet, address _: ResolvedAddress?) -> IPreSendHandler? {
        guard let adapter = Core.shared.adapterManager.adapter(for: wallet) as? ThorChainAdapter else { return nil }
        return ThorChainPreSendHandler(token: wallet.token, adapter: adapter)
    }

    init(token: Token, adapter: any IThorChainPreSendAdapter) {
        self.token = token
        self.adapter = adapter
        super.init()
        adapter.balanceStateUpdatedObservable
            .observeOn(ConcurrentDispatchQueueScheduler(qos: .userInitiated))
            .subscribe(onNext: { [weak self] state in
                self?.stateSubject.send(state)
            })
            .disposed(by: disposeBag)

        adapter.balanceDataUpdatedObservable
            .observeOn(ConcurrentDispatchQueueScheduler(qos: .userInitiated))
            .subscribe(onNext: { [weak self] balanceData in
                guard let self else { return }
                self.balanceSubject.send(
                    Self.spendableBalance(
                        available: balanceData.available,
                        fee: self.adapter.fee,
                        isNativeCoin: self.adapter.isNativeCoin
                    )
                )
            })
            .disposed(by: disposeBag)
    }

    var state: AdapterState { adapter.balanceState }
    var statePublisher: AnyPublisher<AdapterState, Never> { stateSubject.eraseToAnyPublisher() }
    // The fee is charged in the chain's native coin, so only a native send has to leave room
    // for it. Both `balance` and `balancePublisher` deduct the cached fee so max-send reserves it.
    var balance: Decimal {
        Self.spendableBalance(available: adapter.balanceData.available, fee: adapter.fee, isNativeCoin: adapter.isNativeCoin)
    }

    static func spendableBalance(available: Decimal, fee: Decimal, isNativeCoin: Bool) -> Decimal {
        isNativeCoin ? max(0, available - fee) : available
    }

    var balancePublisher: AnyPublisher<Decimal, Never> { balanceSubject.eraseToAnyPublisher() }
    // Chain-constant, so it reads the one table rather than restating it: a THORChain memo is public
    // on-chain (.onChainPublic).
    func memoType(address _: String?) -> MemoType { token.blockchainType.memoType }

    func sendData(amount: Decimal, address: String, memo: String?) -> SendDataResult {
        do {
            let amountBaseUnits = try ThorChainSendHelper.baseUnits(amount, decimals: token.decimals)
            let network: ThorChainKit.Network
            switch token.blockchainType {
            case .mayaChain: network = .mayaMainnet
            case .cosmos: network = .cosmosMainnet
            default: network = .mainnet
            }
            let recipient = try ThorChainKit.Address(address, network: network)
            // A token draws its amount from its own balance and its fee from RUNE, so a
            // RUNE balance too small for the fee has to be refused here: nothing reads a
            // balance again before signing.
            guard adapter.isNativeCoin || adapter.runeAvailableBalance >= adapter.fee else {
                throw ThorChainKit.SendError.insufficientBalance
            }
            return .valid(sendData: .thorChain(token: token, amount: .exact(amountBaseUnits), recipient: recipient, memo: memo))
        } catch {
            return .invalid(cautions: [ThorChainSendHelper.caution(error, feeToken: token)])
        }
    }
}
