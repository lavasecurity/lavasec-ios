import XCTest

@testable import LavaSecKit

final class PathScopedEvidenceTests: XCTestCase {
    private func change(_ previousKind: TunnelNetworkKind?, _ nextKind: TunnelNetworkKind,
                        satisfied: (Bool, Bool) = (true, true), index: (UInt32?, UInt32?) = (4, 4))
        -> PathCallbackChange {
        PathCallbackChange(previousKind: previousKind, nextKind: nextKind,
            previousSatisfied: satisfied.0, nextSatisfied: satisfied.1,
            previousIndex: index.0, nextIndex: index.1)
    }

    func testOnlyASatisfiedCellularRepeatOnAKnownIndexProvesTheSameNetwork() {
        XCTAssertEqual(change(.cellular, .cellular), .repeatedCellularRoute)

        // A different Wi-Fi network can reuse the interface index, so a Wi-Fi repeat proves nothing.
        XCTAssertEqual(change(.wifi, .wifi), .repeatedUnprovenRoute)
        XCTAssertEqual(change(.wired, .wired), .repeatedUnprovenRoute)
        // Without a satisfied, routed path of a known kind there is no network to presume.
        XCTAssertEqual(change(.wifi, .wifi, satisfied: (false, false)), .repeatedAmbiguousRoute)
        XCTAssertEqual(change(.wifi, .wifi, index: (nil, nil)), .repeatedAmbiguousRoute)
        XCTAssertEqual(change(.unknown, .unknown), .repeatedAmbiguousRoute)
        // An unsatisfied or unrouted cellular repeat identifies no bearer.
        XCTAssertEqual(change(.cellular, .cellular, satisfied: (false, false)), .repeatedAmbiguousRoute)
        XCTAssertEqual(change(.cellular, .cellular, index: (nil, nil)), .repeatedAmbiguousRoute)

        XCTAssertEqual(change(nil, .cellular), .routeChanged, "the first callback has no predecessor")
        XCTAssertEqual(change(.wifi, .cellular), .routeChanged)
        XCTAssertEqual(change(.cellular, .cellular, satisfied: (false, true)), .routeChanged)
        XCTAssertEqual(change(.cellular, .cellular, satisfied: (true, false)), .routeChanged)
        XCTAssertEqual(change(.cellular, .cellular, index: (4, 5)), .routeChanged)
        XCTAssertEqual(change(.cellular, .cellular, index: (nil, 4)), .routeChanged)
        XCTAssertEqual(change(.wifi, .wifi, index: (4, 5)), .routeChanged)
    }

    func testProofOfServiceNeverSurvivesAnAmbiguousRepeat() {
        for evidence in PathScopedEvidence.allCases {
            XCTAssertFalse(evidence.survives(.routeChanged), "\(evidence) outlived a route change")
            switch evidence.lifetime {
            case .oneCallback, .rewritten:
                XCTAssertFalse(evidence.survives(.repeatedCellularRoute), "\(evidence)")
                XCTAssertFalse(evidence.survives(.repeatedAmbiguousRoute), "\(evidence)")
                XCTAssertFalse(evidence.survives(.repeatedUnprovenRoute), "\(evidence)")
            case .sameCellularRoute:
                XCTAssertTrue(evidence.survives(.repeatedCellularRoute), "\(evidence)")
                XCTAssertFalse(evidence.survives(.repeatedAmbiguousRoute), "\(evidence)")
                XCTAssertFalse(evidence.survives(.repeatedUnprovenRoute), "\(evidence)")
            case .sameRoute:
                XCTAssertTrue(evidence.survives(.repeatedCellularRoute), "\(evidence)")
                XCTAssertTrue(evidence.survives(.repeatedAmbiguousRoute), "\(evidence)")
                XCTAssertTrue(evidence.survives(.repeatedUnprovenRoute), "\(evidence)")
            }
        }
    }

    /// The lifetimes are the safety decision, so they are written out a second time here. Only
    /// pacing and backoff may ride an ambiguous repeat; anything that says "service works" may not.
    func testEachLifetimeIsTheOneTheFieldEvidenceSettled() {
        let expected: [PathScopedEvidence: PathScopedEvidence.Lifetime] = [
            .queryOwnership: .oneCallback, .physicalDNSGrants: .oneCallback, .replayWake: .oneCallback,
            .tierEvidence: .oneCallback, .smokeProbes: .oneCallback, .internetProbeInFlight: .oneCallback,
            .tunnelAnswer: .sameCellularRoute, .internetVerification: .sameCellularRoute,
            .socketReadinessRetry: .sameCellularRoute,
            .routeBackoff: .sameRoute, .idleTunnelPacing: .sameRoute, .internetFailureBackoff: .sameRoute,
            .captureProvenance: .rewritten, .pathObservation: .rewritten,
        ]
        XCTAssertEqual(expected.count, PathScopedEvidence.allCases.count)
        for evidence in PathScopedEvidence.allCases {
            XCTAssertEqual(evidence.lifetime, expected[evidence], "\(evidence)")
        }
    }

    /// Probation is the one way anything outlasts an unproven repeat, and it is not survival:
    /// the answer is still not proof. A passed internet check and a socket hold get none.
    func testOnlyATunnelAnswerStaysOnProbationAndOnlyOnAnUnprovenRepeat() {
        for evidence in PathScopedEvidence.allCases {
            for change in PathCallbackChange.allCases {
                XCTAssertEqual(evidence.staysOnProbation(change),
                    evidence == .tunnelAnswer && change == .repeatedUnprovenRoute, "\(evidence) \(change)")
                XCTAssertFalse(evidence.staysOnProbation(change) && evidence.survives(change))
            }
        }
        let wifi = change(.wifi, .wifi)
        let answer = DNSServiceEvidence.served(.tierZero, .upstream)
        XCTAssertTrue(answer.staysOnProbation(after: wifi, sameBinding: true))
        XCTAssertTrue(DNSServiceEvidence.verified(.tierZero, .upstream).staysOnProbation(after: wifi, sameBinding: true))
        XCTAssertFalse(answer.staysOnProbation(after: wifi, sameBinding: false))
        XCTAssertFalse(answer.staysOnProbation(after: change(.wifi, .wifi, index: (4, 5)), sameBinding: true))
        XCTAssertFalse(answer.staysOnProbation(after: change(.wifi, .wifi, satisfied: (false, false)), sameBinding: true))
        XCTAssertFalse(answer.staysOnProbation(after: change(.cellular, .wifi), sameBinding: true))
        // Physical tiers and anything short of an answer are retired as before.
        for other in [DNSServiceEvidence.checking, .uncovered(device: .tierOne), .served(.tierOne, .device),
                      .verified(.tierTwo, .fixed)] {
            XCTAssertFalse(other.staysOnProbation(after: wifi, sameBinding: true))
        }
    }

    /// The tunnel answer keeps its stricter rule on top of the shared lifetime.
    func testATunnelAnswerAlsoNeedsTheSameBinding() {
        let answer = DNSServiceEvidence.served(.tierZero, .upstream)
        XCTAssertTrue(answer.survivesPathCallback(previous: .cellular, next: .cellular, previousIndex: 4,
            nextIndex: 4, continuouslySatisfied: true, sameBinding: true))
        XCTAssertFalse(answer.survivesPathCallback(previous: .cellular, next: .cellular, previousIndex: 4,
            nextIndex: 4, continuouslySatisfied: true, sameBinding: false))
        XCTAssertFalse(answer.survivesPathCallback(previous: .wifi, next: .wifi, previousIndex: 4,
            nextIndex: 4, continuouslySatisfied: true, sameBinding: true))
        XCTAssertFalse(answer.survivesPathCallback(previous: .cellular, next: .cellular, previousIndex: 4,
            nextIndex: 4, continuouslySatisfied: false, sameBinding: true))
        XCTAssertFalse(answer.survivesPathCallback(previous: .cellular, next: .cellular, previousIndex: nil,
            nextIndex: nil, continuouslySatisfied: true, sameBinding: true))
    }
}
