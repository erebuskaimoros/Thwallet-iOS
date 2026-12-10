import Foundation
import MarketKit
import Testing
@testable import WalletCore

/// Cross-platform parity tests for deep-link amount bounds, coin UID path traversal, and opaque URI handling.
struct DeepLinkSecurityTests {
    private let parser = AddressUriParser(blockchainType: nil, tokenType: nil)

    // MARK: AddressUri amount bounds

    @Test(arguments: [
        "0",
        "0.001",
        "1e6",
        "1e-18",
        "1e77",
        "1e-78",
        "115792089237316195423570985008687907853269984665640564039457584007913129639935", // 2^256 - 1 (78 digits)
    ])
    func validTransferAmountsArePreserved(rawAmount: String) throws {
        let result = try parser.parse(url: "bitcoin:\(AddressUriFixtures.btc)?amount=\(rawAmount)")

        #expect(result.address == AddressUriFixtures.btc)
        #expect(result.amount != nil)
    }

    @Test(arguments: [
        "-1",
        "-0.0001",
        "1e999999999",
        "1e-999999999",
        "1e78",
        "1e-79",
        "1e127",
        "9999999999999999999999999999999999999999999999999999999999999999999999999999999", // 79 digits
        "abc",
        "100abc",
        "1.2.3",
        "NaN",
        "Infinity",
        "",
    ])
    func invalidOrOutOfRangeAmountsAreIgnoredWhilePreservingAddress(rawAmount: String) throws {
        let btc = try parser.parse(url: "bitcoin:\(AddressUriFixtures.btc)?amount=\(rawAmount)")
        #expect(btc.address == AddressUriFixtures.btc)
        #expect(btc.amount == nil)

        let eth = try parser.parse(url: "ethereum:\(AddressUriFixtures.evmRecipient)@1?value=\(rawAmount)")
        #expect(eth.address == AddressUriFixtures.evmRecipient)
        #expect(eth.amount == nil)
    }

    @Test func moneroTxAmountHonorsSameBounds() throws {
        let valid = try parser.parse(url: "monero:\(AddressUriFixtures.xmrPrimary)?tx_amount=1.25")
        #expect(valid.amount == .decimals(AddressUriFixtures.decimal("1.25")))

        let overflow = try parser.parse(url: "monero:\(AddressUriFixtures.xmrPrimary)?tx_amount=1e999999999")
        #expect(overflow.address == AddressUriFixtures.xmrPrimary)
        #expect(overflow.amount == nil)
    }

    // MARK: BaseFiatService overflow protection

    @Test func fiatValueGuardsAgainstOverflowAndNonPositivePrices() {
        #expect(BaseFiatService.fiatValue(amount: Decimal(2), price: Decimal(3500)) == Decimal(7000))
        #expect(BaseFiatService.fiatValue(amount: Decimal(0), price: Decimal(3500)) == Decimal(0))
        #expect(BaseFiatService.fiatValue(amount: Decimal(2), price: Decimal(0)) == nil)
        #expect(BaseFiatService.fiatValue(amount: Decimal(2), price: Decimal(-1)) == nil)
        #expect(BaseFiatService.fiatValue(amount: .nan, price: Decimal(100)) == nil)
        #expect(BaseFiatService.fiatValue(amount: Decimal(100), price: .nan) == nil)
        #expect(BaseFiatService.fiatValue(amount: AddressUriFixtures.decimal("1e127"), price: AddressUriFixtures.decimal("1e20")) == nil)
    }

    // MARK: CoinDeepLinkMatcher path traversal guard

    @Test(arguments: ["bitcoin", "usd-coin", "0x", "pol.token_1", "_custom-id"])
    func validCoinUidsMatchDeepLink(uid: String) throws {
        let matcher = CoinDeepLinkMatcher()
        let url = try #require(URL(string: "\(DeepLinkManager.deepLinkScheme)://coin/\(uid)"))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: true))

        #expect(CoinDeepLinkMatcher.isValidUid(uid))
        guard case let .deepLink(.coin(parsedUid)) = matcher.match(urlComponents: components, url: url) else {
            Issue.record("Expected coin deep link for valid uid \(uid)")
            return
        }
        #expect(parsedUid == uid)
    }

    @Test(arguments: ["", ".", "..", "../coins", "bitcoin/extra", "a/b", "%2e%2e", "bitcoin?x=1", ".leading-dot"])
    func invalidCoinUidsAreRejected(uid: String) {
        #expect(!CoinDeepLinkMatcher.isValidUid(uid))
    }

    @Test(arguments: [
        "\(DeepLinkManager.deepLinkScheme)://coin/",
        "\(DeepLinkManager.deepLinkScheme)://coin/..",
        "\(DeepLinkManager.deepLinkScheme)://coin/../coins",
        "\(DeepLinkManager.deepLinkScheme)://coin/%2e%2e",
        "\(DeepLinkManager.deepLinkScheme)://coin/bitcoin/extra",
        "\(DeepLinkManager.deepLinkScheme)://coin//bitcoin",
    ])
    func malformedCoinDeepLinksAreConsumedAsHandledWithoutFallingThrough(rawUrl: String) throws {
        let matcher = CoinDeepLinkMatcher()
        let url = try #require(URL(string: rawUrl))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: true))

        guard case .handled = matcher.match(urlComponents: components, url: url) else {
            Issue.record("Expected .handled for malformed coin deep link \(rawUrl)")
            return
        }
    }

    // MARK: Opaque URIs

    @Test func opaqueUrisDoNotCrashMatchersOrTonConnectParser() throws {
        let tcUrl = try #require(URL(string: "tc:x"))
        let tcComponents = try #require(URLComponents(url: tcUrl, resolvingAgainstBaseURL: true))
        #expect(TonConnectDeepLinkMatcher().match(urlComponents: tcComponents, url: tcUrl) == nil)
        #expect(throws: (any Error).self) {
            try TonConnectManager.parseParameters(queryItems: tcComponents.queryItems)
        }

        let coinOpaqueUrl = try #require(URL(string: "\(DeepLinkManager.deepLinkScheme):coin/bitcoin"))
        let coinOpaqueComponents = try #require(URLComponents(url: coinOpaqueUrl, resolvingAgainstBaseURL: true))
        #expect(CoinDeepLinkMatcher().match(urlComponents: coinOpaqueComponents, url: coinOpaqueUrl) == nil)
    }
}
