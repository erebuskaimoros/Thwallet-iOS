import Foundation
import ObjectMapper
import Testing
@testable import WalletCore

// GET /v3/providers is a top-level array keyed by `provider`; `privacy` is "none" | "basic" | "split"
struct USwapProvidersResponseTests {
    private typealias Response = USwapMultiSwapApi.ProviderDescriptorResponse

    @Test func confidentialProviderParses() throws {
        let response = try Mapper<Response>().map(JSON: [
            "provider": "HOUDINI_PRIVATE",
            "executionType": "transfer",
            "privacy": "basic",
            "quotes": true,
            "exactOutput": false,
            "splitSwaps": false,
            "amlPolicy": "fair",
            "suspended": false,
            "supportedChainIds": ["bitcoin", "1"],
            "accuracy": ["matched": 18, "total": 20, "avgDeviation": "0.012"],
        ])

        #expect(response.id == "HOUDINI_PRIVATE")
        #expect(response.confidential)
        #expect(response.privacy == "basic")
        #expect(response.quotes)
        #expect(!response.exactOutput)
        #expect(!response.splitSwaps)
        #expect(response.executionType == "transfer")
        #expect(response.amlPolicy == "fair")
        #expect(!response.suspended)
        #expect(response.supportedChainIds == ["bitcoin", "1"])
        #expect(response.accuracy == .init(matched: 18, total: 20, avgDeviation: Decimal(string: "0.012")))
    }

    @Test func exactOutputAndSplitFieldsParse() throws {
        let response = try Mapper<Response>().map(JSON: [
            "provider": "NEAR",
            "executionType": "transfer",
            "privacy": "none",
            "exactOutput": true,
            "splitSwaps": true,
        ])

        #expect(response.id == "NEAR")
        #expect(!response.confidential)
        #expect(response.quotes)
        #expect(response.exactOutput)
        #expect(response.splitSwaps)
    }

    @Test func publicProviderIsNotConfidential() throws {
        let response = try Mapper<Response>().map(JSON: [
            "provider": "THORCHAIN",
            "privacy": "none",
            "executionType": "thorchain_deposit",
        ])

        #expect(!response.confidential)
        #expect(response.quotes)
        #expect(!response.exactOutput)
    }

    @Test func unknownPrivacyValueIsNotConfidential() throws {
        let response = try Mapper<Response>().map(JSON: [
            "provider": "NEAR",
            "executionType": "transfer",
            "privacy": "ultra",
        ])

        #expect(!response.confidential)
        #expect(response.privacy == "ultra")
    }

    @Test func missingPrivacyDefaultsToPublic() throws {
        let response = try Mapper<Response>().map(JSON: [
            "provider": "THORCHAIN",
            "executionType": "thorchain_deposit",
        ])

        #expect(!response.confidential)
        #expect(response.privacy == "none")
    }

    @Test func quotesFalseEntryParsesFlagAndEmptyExecutionType() throws {
        let response = try Mapper<Response>().map(JSON: [
            "provider": "ALLBRIDGE",
            "quotes": false,
            "privacy": "none",
        ])

        #expect(!response.quotes)
        #expect(response.executionType == "")
    }

    @Test func missingProviderIdThrows() {
        #expect(throws: (any Error).self) {
            try Mapper<Response>().map(JSON: ["id": "HOUDINI_PRIVATE"])
        }
    }

    @Test func liveArrayMapsEveryEntry() throws {
        let responses = try Mapper<Response>().mapArray(JSONArray: [
            ["provider": "THORCHAIN", "executionType": "thorchain_deposit", "privacy": "none", "amlPolicy": "excellent"],
            ["provider": "PANCAKESWAP_API", "executionType": "signed_transaction", "privacy": "none"],
            ["provider": "HOUDINI_PRIVATE", "executionType": "transfer", "privacy": "basic", "exactOutput": false],
        ])

        #expect(responses.map(\.descriptor.id) == ["THORCHAIN", "PANCAKESWAP_API", "HOUDINI_PRIVATE"])
        #expect(responses.map(\.descriptor.confidential) == [false, false, true])
        #expect(responses.map(\.descriptor.exactOutput) == [false, false, false])
    }

    // Android SwapProviderInfoManager parity: a malformed row missing `provider` must not fail the whole /v3/providers sync.
    @Test func parseProviderDescriptorsSkipsRowsMissingOrBlankProviderId() throws {
        let json: [Any] = [
            ["provider": "THORCHAIN", "executionType": "thorchain_deposit", "privacy": "none"],
            ["executionType": "transfer", "privacy": "basic"],
            ["provider": "   ", "executionType": "transfer", "privacy": "none"],
            "not-an-object",
            ["provider": "NEAR", "executionType": "transfer", "privacy": "none", "exactOutput": true],
        ]

        let descriptors = try USwapMultiSwapApi.parseProviderDescriptors(json: json)

        #expect(descriptors.map(\.id) == ["THORCHAIN", "NEAR"])
    }

    @Test func parseProviderDescriptorsThrowsOnNonArrayJson() {
        #expect(throws: (any Error).self) {
            try USwapMultiSwapApi.parseProviderDescriptors(json: ["provider": "THORCHAIN"])
        }
    }

    @Test func swapProviderInfoManagerIndexDropsBlankIdsAndDeduplicatesCaseInsensitively() {
        let first = USwapMultiSwapApi.ProviderDescriptor(
            id: "THORCHAIN",
            executionType: "thorchain_deposit",
            privacy: "none",
            confidential: false,
            suspended: false,
            amlPolicy: nil,
            supportedChainIds: []
        )
        let blank = USwapMultiSwapApi.ProviderDescriptor(
            id: "   ",
            executionType: "transfer",
            privacy: "none",
            confidential: false,
            suspended: false,
            amlPolicy: nil,
            supportedChainIds: []
        )
        let duplicate = USwapMultiSwapApi.ProviderDescriptor(
            id: "thorchain",
            executionType: "thorchain_deposit",
            privacy: "none",
            confidential: false,
            suspended: false,
            amlPolicy: nil,
            supportedChainIds: []
        )

        let indexed = SwapProviderInfoManager.index(descriptors: [blank, first, duplicate])

        #expect(indexed.count == 1)
        #expect(indexed["THORCHAIN"]?.provider == "THORCHAIN")
    }
}
