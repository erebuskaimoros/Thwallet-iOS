import Foundation
import MarketKit

// Privacy-routed 2-hop / same-asset transfer provider (`HOUDINI_PRIVATE`) on TC Aggregator v3.
// Offered in normal Swap; NOT eligible for exact-output PrivateSend (`exactOutput: false`).
// Uses transparent ZEC addresses (`acceptsUnifiedZcashRefund: false`) and always supplies `refundAddress`.
public final class HoudiniPrivateUSwapSubProvider: DefaultUSwapSubProvider {
    override public func preview(input: USwapPreviewInput) async throws -> USwapPreviewResult {
        try await super.preview(input: input)
    }
}
