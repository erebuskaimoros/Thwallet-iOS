import BigInt
import Combine
import EvmKit
import Foundation
import GRDB
import HdWalletKit
import HsCryptoKit
import MarketKit
import RxSwift
import Testing
import ThorChainKit
import TronKit
@testable import WalletCore

struct ThorChainKitManagerTests {
    @Test func unsupportedAccountFailsBeforeFactoryAccess() {
        let manager = ThorChainKitManager(endpointProvider: FailingThorChainEndpointProvider())
        let account = Account(
            id: "unsupported",
            level: 0,
            name: "Unsupported",
            type: .tonAddress(address: "unsupported"),
            origin: .created,
            backedUp: false,
            fileBackedUp: false
        )

        do {
            _ = try manager.thorChainKitWrapper(account: account)
            Issue.record("unsupported account was accepted")
        } catch {
            #expect((error as? ThorChainKitManagerError) == .unsupportedAccount)
        }
    }

    @Test func sameAccountUsesOneStartedWrapper() throws {
        let manager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider())
        let account = try Self.account(id: "same-account")

        let first = try manager.thorChainKitWrapper(account: account)
        let second = try manager.thorChainKitWrapper(account: account)

        #expect(first === second)
        #expect(try first.thorChainKit.address.raw == AccountAddress.thorChainAddress(account: account).raw)
    }

    @Test func mnemonicDerivationMatchesFrozenVector() throws {
        let manager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider())
        let entropy = Crypto.sha256(Data("THR-104-S1-06-test-seed-v1".utf8))
        let account = try Self.account(id: "vector-account", entropy: entropy)

        let wrapper = try manager.thorChainKitWrapper(account: account)

        #expect(wrapper.thorChainKit.address.raw == "thor1le9eykyndunax8k24w8fykd8ndx35w2h27c008")
    }

    @Test func accountAddressUsesRegisteredThorProvider() throws {
        let expected = try ThorChainKit.Address("thor1le9eykyndunax8k24w8fykd8ndx35w2h27c008", network: .mainnet)
        AccountAddress.register(RegisteredThorAddressProvider(address: expected))
        let account = Account(
            id: "provider-boundary",
            level: 0,
            name: "Provider boundary",
            type: .tonAddress(address: "unsupported"),
            origin: .created,
            backedUp: false,
            fileBackedUp: false
        )

        #expect(try AccountAddress.thorChainAddress(account: account) == expected)
    }

    @Test func changedAccountIdentityReplacesCachedWrapper() throws {
        let manager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider())
        let firstAccount = try Self.account(id: "first-account")
        let secondAccount = try Self.account(id: "second-account")
        let changedAccount = try Self.account(id: firstAccount.id)

        let first = try manager.thorChainKitWrapper(account: firstAccount)
        let second = try manager.thorChainKitWrapper(account: secondAccount)
        let changed = try manager.thorChainKitWrapper(account: changedAccount)

        #expect(first !== second)
        #expect(second !== changed)
    }

    @Test func concurrentSameAccountConstructionReturnsOneWrapper() throws {
        let manager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider())
        let account = try Self.account(id: "concurrent-account")
        let group = DispatchGroup()
        let lock = NSLock()
        var wrappers = [ThorChainKitWrapper]()

        for _ in 0 ..< 16 {
            group.enter()
            DispatchQueue.global().async {
                if let wrapper = try? manager.thorChainKitWrapper(account: account) {
                    lock.lock()
                    wrappers.append(wrapper)
                    lock.unlock()
                }
                group.leave()
            }
        }
        // Every call derives the PBKDF2 seed for the address before hitting the cache; 16 of them
        // serialized on the manager queue take seconds in a debug, parallel test run.
        #expect(group.wait(timeout: .now() + 10) == .success)

        let identities = Set(wrappers.map(ObjectIdentifier.init))
        #expect(identities.count == 1)
    }

    @Test func endpointAndMnemonicFailuresFailClosedBeforeFactory() throws {
        let endpointManager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider(host: "unapproved.example"))
        let account = try Self.account(id: "endpoint-account")

        do {
            _ = try endpointManager.thorChainKitWrapper(account: account)
            Issue.record("unapproved endpoint was accepted")
        } catch {
            #expect((error as? ThorChainKitManagerError) == .unapprovedEndpointHost("unapproved.example"))
        }

        let mnemonicManager = ThorChainKitManager(endpointProvider: FailingThorChainEndpointProvider())
        let noSeed = Account(
            id: "no-seed",
            level: 0,
            name: "No seed",
            type: .mnemonic(words: [], salt: "", bip39Compliant: true),
            origin: .created,
            backedUp: false,
            fileBackedUp: false
        )

        do {
            _ = try mnemonicManager.thorChainKitWrapper(account: noSeed)
            Issue.record("missing mnemonic seed was accepted")
        } catch {
            #expect((error as? ThorChainKitManagerError) == .mnemonicNoSeed)
        }
    }

    @Test func selectedEndpointFamilyReplacesCachedWrapper() throws {
        let endpointManager = try Self.endpointManager(endpointProvider: TwoFamilyThorChainEndpointProvider())
        let manager = ThorChainKitManager(endpointManager: endpointManager)
        let account = try Self.account(id: "endpoint-selection")

        let first = try manager.thorChainKitWrapper(account: account)
        let endpointFamilies = try endpointManager.endpointFamilies()
        try endpointManager.setCurrent(endpointFamily: endpointFamilies[1])
        let second = try manager.thorChainKitWrapper(account: account)

        #expect(first !== second)
    }

    @Test func endpointSwitchNotificationAllowsReenteringKitManagerWithoutDeadlock() throws {
        let endpointManager = try Self.endpointManager(endpointProvider: TwoFamilyThorChainEndpointProvider())
        let manager = ThorChainKitManager(endpointManager: endpointManager)
        let account = try Self.account(id: "reentrant-endpoint-switch")

        let first = try manager.thorChainKitWrapper(account: account)
        let endpointFamilies = try endpointManager.endpointFamilies()

        let disposeBag = DisposeBag()
        let group = DispatchGroup()
        let lock = NSLock()
        var reenteredWrapper: ThorChainKitWrapper?

        group.enter()
        manager.kitUpdatedObservable
            .subscribe(onNext: { _ in
                let wrapper = try? manager.thorChainKitWrapper(account: account)
                lock.lock()
                reenteredWrapper = wrapper
                lock.unlock()
                group.leave()
            })
            .disposed(by: disposeBag)

        var switchError: Error?
        DispatchQueue.global().async {
            do {
                try endpointManager.setCurrent(endpointFamily: endpointFamilies[1])
            } catch {
                lock.lock()
                switchError = error
                lock.unlock()
                group.leave()
            }
        }

        #expect(group.wait(timeout: .now() + 5) == .success)
        #expect(lock.withLock { switchError } == nil)

        let second = lock.withLock { reenteredWrapper }
        #expect(second != nil)
        #expect(first !== second)
    }

    @Test func thorChainSourceTypeHidesChoiceWhenOnlyOneEndpointFamilyExists() throws {
        let thorBlockchain = Blockchain(type: .thorChain, name: "THORChain", explorerUrl: nil)
        let singleFamilyManager = try Self.endpointManager(endpointProvider: StaticThorChainEndpointProvider())
        let failingManager = try Self.endpointManager(endpointProvider: FailingThorChainEndpointProvider())
        let twoFamilyManager = try Self.endpointManager(endpointProvider: TwoFamilyThorChainEndpointProvider())

        #expect(!singleFamilyManager.hasEndpointChoice)
        #expect(BalanceErrorBottomViewModel.thorChainSourceType(blockchain: thorBlockchain, endpointManager: singleFamilyManager) == nil)

        #expect(!failingManager.hasEndpointChoice)
        #expect(BalanceErrorBottomViewModel.thorChainSourceType(blockchain: thorBlockchain, endpointManager: failingManager) == nil)

        #expect(twoFamilyManager.hasEndpointChoice)
        if case let .thorChain(resolved)? = BalanceErrorBottomViewModel.thorChainSourceType(blockchain: thorBlockchain, endpointManager: twoFamilyManager) {
            #expect(resolved == thorBlockchain)
        } else {
            Issue.record("Expected .thorChain source type when multiple endpoint families exist")
        }
    }

    @Test func thorWatchAccountStartsWithoutSigner() throws {
        let manager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider())
        let account = Self.watchAccount(id: "thor-watch", type: .thorChainAddress(address: Self.thorVector))

        let wrapper = try manager.thorChainKitWrapper(account: account)

        #expect(wrapper.thorChainKit.address.raw == Self.thorVector)
        #expect(!Self.hasSigner(wrapper))
    }

    @Test func mayaWatchAccountStartsOnMaya() throws {
        let manager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider(), network: .mayaMainnet)
        let account = Self.watchAccount(id: "maya-watch", type: .mayaChainAddress(address: Self.mayaVector))

        let wrapper = try manager.thorChainKitWrapper(account: account)

        #expect(wrapper.thorChainKit.address.raw == Self.mayaVector)
        #expect(!Self.hasSigner(wrapper))
    }

    @Test func cosmosWatchAccountStartsOnCosmosWithoutSigner() throws {
        let manager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider(), network: .cosmosMainnet)
        let account = Self.watchAccount(id: "cosmos-watch", type: .cosmosAddress(address: Self.cosmosVector))

        let wrapper = try manager.thorChainKitWrapper(account: account)

        #expect(wrapper.thorChainKit.address.raw == Self.cosmosVector)
        #expect(!Self.hasSigner(wrapper))
    }

    // Standard BIP-39 test mnemonic must derive SLIP-44 coin type 118 for BOTH the kit address and the
    // stored Signer on .cosmosMainnet (distinct from coin type 931 on THORChain/Maya).
    @Test func cosmosMnemonicDerivesCoinType118AddressAndSigner() throws {
        let manager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider(), network: .cosmosMainnet)
        let words = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
            .split(separator: " ")
            .map(String.init)
        let account = Account(
            id: "cosmos-bip39-vector",
            level: 0,
            name: "Cosmos Vector",
            type: .mnemonic(words: words, salt: "", bip39Compliant: true),
            origin: .restored,
            backedUp: true,
            fileBackedUp: false
        )

        let wrapper = try manager.thorChainKitWrapper(account: account)

        #expect(wrapper.thorChainKit.address.raw == Self.cosmosVector)
        let storedSigner = Mirror(reflecting: wrapper).children.first { $0.label == "signer" }?.value as? ThorChainKit.Signer
        let signer = try #require(storedSigner)
        let expectedPubKeyHex = "024f4e2ad99c34d60b9ba6283c9431a8418af8673212961f97a77b6377fcd05b62"
        let actualPubKeyHex = signer.compressedPublicKey.map { String(format: "%02x", $0) }.joined()
        #expect(actualPubKeyHex == expectedPubKeyHex)
    }

    // a watched address belongs to one network; the other managers cannot derive it and stop before touching endpoints
    @Test func watchAccountOfOtherNetworkFailsBeforeFactoryAccess() {
        let accounts = [
            (ThorChainKitManager(endpointProvider: FailingThorChainEndpointProvider(), network: .mayaMainnet), Self.watchAccount(id: "thor-in-maya", type: .thorChainAddress(address: Self.thorVector))),
            (ThorChainKitManager(endpointProvider: FailingThorChainEndpointProvider()), Self.watchAccount(id: "maya-in-thor", type: .mayaChainAddress(address: Self.mayaVector))),
            (ThorChainKitManager(endpointProvider: FailingThorChainEndpointProvider(), network: .cosmosMainnet), Self.watchAccount(id: "thor-in-cosmos", type: .thorChainAddress(address: Self.thorVector))),
            (ThorChainKitManager(endpointProvider: FailingThorChainEndpointProvider(), network: .cosmosMainnet), Self.watchAccount(id: "maya-in-cosmos", type: .mayaChainAddress(address: Self.mayaVector))),
            (ThorChainKitManager(endpointProvider: FailingThorChainEndpointProvider()), Self.watchAccount(id: "cosmos-in-thor", type: .cosmosAddress(address: Self.cosmosVector))),
            (ThorChainKitManager(endpointProvider: FailingThorChainEndpointProvider(), network: .mayaMainnet), Self.watchAccount(id: "cosmos-in-maya", type: .cosmosAddress(address: Self.cosmosVector))),
        ]

        for (manager, account) in accounts {
            do {
                _ = try manager.thorChainKitWrapper(account: account)
                Issue.record("\(account.id) was accepted")
            } catch {
                #expect((error as? AdapterError) == .unsupportedAccount)
            }
        }
    }

    @Test func mnemonicAndWatchOfSameAddressAreSeparateWrappers() throws {
        let manager = ThorChainKitManager(endpointProvider: StaticThorChainEndpointProvider())
        let entropy = Crypto.sha256(Data("THR-104-S1-06-test-seed-v1".utf8))
        let mnemonic = try Self.account(id: "vector-mnemonic", entropy: entropy)
        let watch = Self.watchAccount(id: "vector-watch", type: .thorChainAddress(address: Self.thorVector))

        let mnemonicWrapper = try manager.thorChainKitWrapper(account: mnemonic)
        let watchWrapper = try manager.thorChainKitWrapper(account: watch)

        #expect(mnemonicWrapper !== watchWrapper)
        #expect(mnemonicWrapper.thorChainKit.address == watchWrapper.thorChainKit.address)
        #expect(Self.hasSigner(mnemonicWrapper))
        #expect(!Self.hasSigner(watchWrapper))
    }

    private static let thorVector = "thor1le9eykyndunax8k24w8fykd8ndx35w2h27c008"
    // the same key under the Maya hrp
    private static let mayaVector = "maya1le9eykyndunax8k24w8fykd8ndx35w2h2fxreh"
    // Standard BIP-39 12-word "abandon ... about" test vector at m/44'/118'/0'/0/0
    private static let cosmosVector = "cosmos19rl4cm2hmr8afy4kldpxz3fka4jguq0auqdal4"

    // SendQuote has no public initializer, so a send cannot be driven offline; the stored signer is read instead
    private static func hasSigner(_ wrapper: ThorChainKitWrapper) -> Bool {
        Mirror(reflecting: wrapper).children.first { $0.label == "signer" }?.value is ThorChainKit.Signer
    }

    private static func watchAccount(id: String, type: AccountType) -> Account {
        Account(id: id, level: 0, name: id, type: type, origin: .restored, backedUp: true, fileBackedUp: false)
    }

    private static func account(id: String, entropy: Data? = nil) throws -> Account {
        let words = if let entropy {
            Mnemonic.generate(entropy: entropy, language: .english)
        } else {
            try Mnemonic.generate(wordCount: .twelve, language: .english)
        }

        return Account(
            id: id,
            level: 0,
            name: id,
            type: .mnemonic(words: words, salt: "", bip39Compliant: true),
            origin: .created,
            backedUp: false,
            fileBackedUp: false
        )
    }

    private static func endpointManager(endpointProvider: IThorChainEndpointConfigurationProvider) throws -> ThorChainEndpointManager {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("thorchain-kit-manager-tests-\(UUID().uuidString).sqlite")
        let dbPool = try DatabasePool(path: databaseURL.path)

        try dbPool.write { db in
            try db.create(table: BlockchainSettingRecord.databaseTableName) { table in
                table.column(BlockchainSettingRecord.Columns.blockchainUid.name, .text).notNull()
                table.column(BlockchainSettingRecord.Columns.key.name, .text).notNull()
                table.column(BlockchainSettingRecord.Columns.value.name, .text).notNull()
                table.primaryKey([BlockchainSettingRecord.Columns.blockchainUid.name, BlockchainSettingRecord.Columns.key.name], onConflict: .replace)
            }
        }

        let recordStorage = try BlockchainSettingRecordStorage(dbPool: dbPool)
        let settingsStorage = BlockchainSettingsStorage(storage: recordStorage)
        return ThorChainEndpointManager(blockchainSettingsStorage: settingsStorage, endpointProvider: endpointProvider)
    }
}

private struct RegisteredThorAddressProvider: IAccountAddressProvider {
    let address: ThorChainKit.Address

    func evmAddress(account _: Account, blockchainType _: BlockchainType) throws -> EvmKit.Address? { nil }
    func tronAddress(account _: Account) throws -> TronKit.Address? { nil }
    func thorChainAddress(account: Account) throws -> ThorChainKit.Address? {
        account.id == "provider-boundary" ? address : nil
    }
}

private struct LegacyAddressProvider: IAccountAddressProvider {
    func evmAddress(account _: Account, blockchainType _: BlockchainType) throws -> EvmKit.Address? { nil }
    func tronAddress(account _: Account) throws -> TronKit.Address? { nil }
    func thorChainAddress(account _: Account) throws -> ThorChainKit.Address? { nil }
}

private struct StaticThorChainEndpointProvider: IThorChainEndpointConfigurationProvider {
    let host: String

    init(host: String = "thornode.ninerealms.com") {
        self.host = host
    }

    func configuration() throws -> ThorChainEndpointConfiguration {
        let family = try ThorChainKit.EndpointFamilyDescriptor(
            id: "test-mainnet",
            cosmosRestURL: URL(string: "https://\(host)")!,
            cometBftURL: URL(string: "https://\(host)")!
        )
        return try ThorChainEndpointConfiguration(
            value: ThorChainKit.EndpointConfiguration(families: [family]),
            approvedMainnetHosts: ["thornode.ninerealms.com"]
        )
    }
}

private struct FailingThorChainEndpointProvider: IThorChainEndpointConfigurationProvider {
    func configuration() throws -> ThorChainEndpointConfiguration {
        fatalError("provider must not be consulted")
    }
}

private struct TwoFamilyThorChainEndpointProvider: IThorChainEndpointConfigurationProvider {
    func configuration() throws -> ThorChainEndpointConfiguration {
        let first = try ThorChainKit.EndpointFamilyDescriptor(
            id: "first",
            cosmosRestURL: URL(string: "https://first-rest.example")!,
            cometBftURL: URL(string: "https://first-rpc.example")!
        )
        let second = try ThorChainKit.EndpointFamilyDescriptor(
            id: "second",
            cosmosRestURL: URL(string: "https://second-rest.example")!,
            cometBftURL: URL(string: "https://second-rpc.example")!
        )
        return try ThorChainEndpointConfiguration(
            value: ThorChainKit.EndpointConfiguration(families: [first, second]),
            approvedMainnetHosts: ["first-rest.example", "first-rpc.example", "second-rest.example", "second-rpc.example"]
        )
    }
}
