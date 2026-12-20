import LavaSecKit

/// The reply selected for a waiter, using the existing tier validator's result.
/// A cache hit or synthesized reply never supplies new resolver health evidence.
public enum DNSClientReply: Sendable {
    /// A live validated resolver reply.
    case upstream(DNSFallbackResponse.Classification)
    /// A validated reply reused from the cache.
    case cache(DNSFallbackResponse.Classification)
    /// Intentional local NODATA on a path that drops IPv6.
    case suppressedAAAA
    /// Local SERVFAIL after an unusable response or expired work.
    case localFailure
    /// A locally generated filtering response.
    case block

    /// Project only numeric facts about the final reply. A replacement block hides the
    /// upstream data even if other clients in the same batch received the original.
    public func evidence(queryType: UInt16, write: DNSReplyEvidence.Write) -> DNSReplyEvidence {
        let source: DNSReplyEvidence.Source
        let code: UInt16?
        var count: UInt16?
        switch self {
        case .upstream(let classification), .cache(let classification):
            if case .cache = self { source = .cache } else { source = .upstream }
            code = classification.fullRCode
            if (queryType == 1 || queryType == 28),
               classification.kind == .positive || classification.kind == .negative {
                count = UInt16(exactly: classification.terminalAddressCount)
            }
        case .suppressedAAAA:
            source = .suppressedAAAA
            code = 0
            count = 0
        case .localFailure:
            source = .localFailure
            code = 2
        case .block:
            source = .block
            code = nil
        }
        return DNSReplyEvidence(queryType: queryType, source: source, rcode: code,
                                terminalAddresses: count, write: write)
    }
}
