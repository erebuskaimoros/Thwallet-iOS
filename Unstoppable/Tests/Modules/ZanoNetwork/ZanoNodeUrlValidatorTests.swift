import Foundation
import Testing
@testable import WalletCore

struct ZanoNodeUrlValidatorTests {
    @Test(arguments: ["https://node.zano.org:443", "http://37.27.100.59:10500", "HTTPS://node.zano.org"])
    func acceptsHttpAndHttps(urlString: String) throws {
        let url = try ZanoNodeUrlValidator.validate(urlString: urlString)
        #expect(url == URL(string: urlString))
    }

    @Test func trimsSurroundingWhitespace() throws {
        let url = try ZanoNodeUrlValidator.validate(urlString: "  https://node.zano.org:443  ")
        #expect(url == URL(string: "https://node.zano.org:443"))
    }

    @Test(arguments: ["wss://node.zano.org", "ftp://node.zano.org", "file:///etc/passwd", "javascript:alert(1)", "https://", ""])
    func rejectsOtherSchemesAndMissingHost(urlString: String) {
        #expect(throws: ZanoNodeUrlValidator.ValidationError.invalid) {
            try ZanoNodeUrlValidator.validate(urlString: urlString)
        }
    }
}
