import AppKit
@testable import PlatformServices
import XCTest

final class DockApplicationTests: XCTestCase {
    private let edge = URL(fileURLWithPath: "/Applications/Microsoft Edge.app", isDirectory: true)
    private let other = URL(fileURLWithPath: "/Applications/Other.app")

    func testThreeEdgeIconsSelectTheirOwnWindowsRegardlessOfWorkspaceOrder() {
        let applications = DockApplications([
            .init(bundleURL: edge, processIdentifier: 30, launchDate: Date(timeIntervalSince1970: 300)),
            .init(bundleURL: other, processIdentifier: 40, launchDate: Date(timeIntervalSince1970: 150)),
            .init(bundleURL: edge, processIdentifier: 20, launchDate: Date(timeIntervalSince1970: 100)),
            .init(bundleURL: edge, processIdentifier: 10, launchDate: Date(timeIntervalSince1970: 200)),
        ])
        let targets = applications.targets(for: [edge, other, edge, edge])
        let windows = [20: [67, 275], 10: [1088], 30: [1198]]
        let previews = [0, 2, 3].map { index -> [Int] in
            guard let pid = targets[index]?.processIdentifier else { return [] }
            return windows[Int(pid)] ?? []
        }
        XCTAssertEqual(previews, [[67, 275], [1088], [1198]])
    }

    func testHoverChangesBetweenAdjacentInstancesButNotDuringMagnification() throws {
        let applications = DockApplications([
            .init(bundleURL: edge, processIdentifier: 80, launchDate: Date(timeIntervalSince1970: 100)),
            .init(bundleURL: edge, processIdentifier: 90, launchDate: Date(timeIntervalSince1970: 200)),
        ])
        let targets = applications.targets(for: [edge, edge])
        let left = try XCTUnwrap(targets[0])
        let right = try XCTUnwrap(targets[1])
        var magnified = right
        magnified.iconFrame = CGRect(x: 620, y: 15, width: 76, height: 76)
        XCTAssertNotEqual(DockInteractionEvent.hover(left), .hover(right))
        XCTAssertEqual(DockInteractionEvent.hover(right), .hover(magnified))
    }

    func testUnmatchedDuplicateTilesFallBackToDockWithoutDisablingOtherApps() throws {
        let applications = DockApplications([
            .init(bundleURL: edge, processIdentifier: 20, launchDate: nil),
            .init(bundleURL: other, processIdentifier: 40, launchDate: nil),
        ])
        let alternateURL = try XCTUnwrap(URL(string: "file:///Applications/Microsoft%20Edge.app"))
        let targets = applications.targets(for: [edge, nil, other, alternateURL])
        XCTAssertEqual(targets.map { $0?.processIdentifier }, [nil, nil, 40, nil])
    }
}
