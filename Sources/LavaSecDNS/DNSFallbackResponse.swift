import Foundation
import LavaSecKit

/// Validates a tier's reply without deciding whether the next configured tier may use its interface.
public enum DNSFallbackResponse {
    /// A wire result kept separate from resolver health and the T0/T1/T2 egress permission.
    public enum Kind: String, Equatable, Sendable {
        /// NOERROR with a requested-family terminal address, or answer records for another query type.
        case positive
        /// Valid NXDOMAIN or NOERROR without a terminal address; ordinary negatives remain final.
        case negative
        /// An error carrying a recognized transient operational EDE indication.
        case transientFailure
        /// An error without sufficient evidence to seek a different resolver's view.
        case ambiguousFailure
        /// Explicit resolver policy or DNSSEC validation evidence forbids bypass through another tier.
        case prohibited
        /// A matched reply whose records, alias graph, or EDNS options cannot be validated.
        case malformed
        /// The reply does not match the query's transaction, opcode, or exact question.
        case mismatched
        /// A matching UDP truncation indication; the transport owns its bounded same-resolver retry.
        case truncated
    }

    /// Bounded reply facts; none of these facts alone authorize a physical DNS socket.
    public struct Classification: Equatable, Sendable {
        /// The validated result class used by the tier transition owner.
        public let kind: Kind
        /// The complete EDNS response code, when parsing established it.
        public let fullRCode: UInt16?
        /// Reachable alias targets, in traversal order, for existing filtering and scope checks.
        public let aliases: [String]
        /// Requested-family address records at the terminal answer owner, excluding other sections.
        public let terminalAddressCount: Int
        /// Up to 32 distinct EDE information codes; all options affect classification, and server text is never retained.
        public let extendedErrors: [UInt16]
    }

    /// Classifies only a matching reply. Source-address matching remains the transport owner's duty.
    /// A malformed or mismatched packet never becomes a portal answer or a valid negative.
    public static func classify(_ response: Data, matching query: Data) -> Classification {
        let response = response.startIndex == 0 ? response : Data(response)
        let query = query.startIndex == 0 ? query : Data(query)
        func result(_ kind: Kind, code: UInt16? = nil, aliases: [String] = [],
                    addresses: Int = 0, errors: [UInt16] = []) -> Classification {
            Classification(kind: kind, fullRCode: code, aliases: aliases,
                           terminalAddressCount: addresses, extendedErrors: errors)
        }
        guard response.count <= 65_535, query.count <= 65_535,
              response.count >= 12, let question = try? DNSMessage.parseQuestion(from: query)
        else { return result(.malformed) }
        guard DNSWireMessage.isValidResponse(response, matching: query) else { return result(.mismatched) }
        // TC may legitimately stop inside an RR; validate identity before handing it to
        // the transport's retry owner, rather than reporting the partial RR as served data.
        if read16(response, 2) & 0x0200 != 0 { return result(.truncated) }
        guard DNSWireMessage.hasWellFormedResourceRecords(response),
              let code = DNSEDNS0.fullRCode(of: response),
              let parsedErrors = extendedErrors(in: response)
        else { return result(.malformed) }
        let errors = parsedErrors.codes
        // RFC 8914 hints are not authentication. Explicit block/validation evidence
        // overrides an operational hint, including when both appear in the same OPT.
        // pinned: DNSFallbackResponseTests.testPolicyAndValidationEvidenceOverridesOperationalHints
        if parsedErrors.prohibitsFallback {
            return result(.prohibited, code: code, errors: errors)
        }
        let aliases: [String]
        do { aliases = try DNSResponseAliases.targets(in: response, for: question) }
        catch { return result(.malformed, code: code, errors: errors) }
        guard let addresses = terminalAddresses(in: response, for: question, aliases: aliases) else {
            return result(.malformed, code: code, aliases: aliases, errors: errors)
        }
        switch code {
        case 0:
            let isAddress = question.rawRecordType == 1 || question.rawRecordType == 28
            let hasAnswer = isAddress ? addresses > 0 : read16(response, 6) > 0
            return result(hasAnswer ? .positive : .negative, code: code,
                          aliases: aliases, addresses: addresses, errors: errors)
        case 3:
            // Contradictory NXDOMAIN + requested address must not receive rescue credit.
            return result(addresses == 0 ? .negative : .malformed, code: code,
                          aliases: aliases, addresses: addresses, errors: errors)
        default:
            // Not Ready, No Reachable Authority and Network Error are the deliberately
            // small operational set. Bare REFUSED/SERVFAIL and unknown EDE remain ambiguous.
            return result(parsedErrors.permitsOperationalRetry ? .transientFailure : .ambiguousFailure,
                          code: code, aliases: aliases, addresses: addresses, errors: errors)
        }
    }

    private static func terminalAddresses(in response: Data, for question: DNSQuestion, aliases: [String]) -> Int? {
        guard question.rawRecordType == 1 || question.rawRecordType == 28 else { return 0 }
        let terminal = aliases.last ?? question.normalizedDomain
        let visited = Set(aliases + [question.normalizedDomain])
        var cursor = question.questionRange.upperBound
        var count = 0
        for _ in 0..<read16(response, 6) {
            guard let owner = DNSWireMessage.readName(in: response, at: cursor),
                  let spelling = owner.name, let normalized = try? DomainName.normalize(spelling),
                  owner.end + 10 <= response.count else { return nil }
            cursor = owner.end
            let type = read16(response, cursor)
            let recordClass = read16(response, cursor + 2)
            let length = Int(read16(response, cursor + 8))
            cursor += 10
            guard cursor + length <= response.count else { return nil }
            if recordClass == 1, type == 1 || type == 28 {
                guard length == (type == 1 ? 4 : 16) else { return nil }
                if visited.contains(normalized), normalized != terminal { return nil }
                if normalized == terminal, type == question.rawRecordType { count += 1 }
            }
            cursor += length
        }
        return count
    }

    private struct ExtendedErrors {
        var codes: [UInt16] = []
        var prohibitsFallback = false
        var permitsOperationalRetry = false
    }

    private static func extendedErrors(in response: Data) -> ExtendedErrors? {
        var cursor = 12
        for _ in 0..<read16(response, 4) {
            guard DNSWireMessage.skipName(in: response, cursor: &cursor), cursor + 4 <= response.count else { return nil }
            cursor += 4
        }
        let preceding = Int(read16(response, 6)) + Int(read16(response, 8))
        var errors = ExtendedErrors()
        for index in 0..<(preceding + Int(read16(response, 10))) {
            guard DNSWireMessage.skipName(in: response, cursor: &cursor), cursor + 10 <= response.count else { return nil }
            let type = read16(response, cursor)
            let end = cursor + 10 + Int(read16(response, cursor + 8))
            cursor += 10
            guard end <= response.count else { return nil }
            if index >= preceding, type == 41 {
                while cursor < end {
                    guard cursor + 4 <= end else { return nil }
                    let option = read16(response, cursor)
                    let length = Int(read16(response, cursor + 2))
                    cursor += 4
                    guard cursor + length <= end else { return nil }
                    if option == 15 {
                        guard length >= 2 else { return nil }
                        let code = read16(response, cursor)
                        switch code {
                        // IANA's Extended DNS Error registry also assigns newer validation
                        // and explicit-policy verdicts beyond RFC 8914's initial 0...24 set.
                        // pinned: DNSFallbackResponseTests.testCurrentIANAValidationAndPolicyErrorsRemainTerminalWithOperationalHints
                        case 1, 2, 4...12, 15...18, 24, 25, 27, 28, 35: errors.prohibitsFallback = true
                        case 14, 22, 23: errors.permitsOperationalRetry = true
                        default: break
                        }
                        if errors.codes.count < 32, !errors.codes.contains(code) {
                            errors.codes.append(code)
                        }
                    }
                    cursor += length
                }
            }
            cursor = end
        }
        return errors
    }

    private static func read16(_ data: Data, _ offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }
}
