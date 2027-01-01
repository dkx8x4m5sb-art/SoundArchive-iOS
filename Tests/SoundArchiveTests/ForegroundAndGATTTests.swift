import XCTest
import SwiftUI
import UIKit
@testable import SoundArchive

final class ForegroundAndGATTTests: XCTestCase {
    @MainActor func testBackgroundSnapshotDoesNotChangeAppearance() {
        XCTAssertEqual(SceneAppearance.resolve(.light, active: false, previous: .dark), .dark)
        XCTAssertEqual(SceneAppearance.resolve(.dark, active: false, previous: .light), .light)
        XCTAssertEqual(SceneAppearance.resolve(.unspecified, active: true, previous: .dark), .dark)
        XCTAssertNil(SceneAppearance.resolve(.unspecified, active: true, previous: nil))
    }

    @MainActor func testForegroundFollowsBothDirections() {
        XCTAssertEqual(SceneAppearance.resolve(.dark, active: true, previous: .light), .dark)
        XCTAssertEqual(SceneAppearance.resolve(.light, active: true, previous: .dark), .light)
    }

    func testGATTRequiresAvailabilityAndReadback() {
        var control = SonyGATTControl()
        XCTAssertNil(control.request(true))
        control.receive([0xB7, 0x10, 1])
        control.receive([0xB3, 0x10, 1])
        XCTAssertNil(control.request(true))
        control.receive([0xB3, 0x10, 0])
        XCTAssertNil(control.request(false))
        XCTAssertEqual(control.request(true), [0xB8, 0x10, 0])
        XCTAssertNil(control.request(true))
        XCTAssertFalse(control.beginWrite([0xB8, 0x10, 1]))
        XCTAssertTrue(control.beginWrite([0xB8, 0x10, 0]))
        XCTAssertFalse(control.beginWrite([0xB8, 0x10, 0]))
        control.receive([0xB9, 0x10, 0])
        XCTAssertEqual(control.pending, true)
        control.beginReadback()
        control.receive([0xB7, 0x10, 0])
        XCTAssertEqual(control.pending, true)
        control.beginReadback()
        control.receive([0xB7, 0x10, 0])
        XCTAssertNil(control.pending)
        XCTAssertEqual(control.enabled, true)
        XCTAssertEqual(control.request(false), [0xB8, 0x10, 1])
        control.expire()
        XCTAssertNil(control.enabled)
        XCTAssertFalse(control.canChange)
        XCTAssertFalse(control.beginWrite([0xB8, 0x10, 1]))
    }

    func testGATTNoWriteAfterAvailabilityChanges() {
        var control = SonyGATTControl()
        control.receive([0xB7, 0x10, 1])
        control.receive([0xB3, 0x10, 0])
        _ = control.request(true)
        control.receive([0xB5, 0x10, 1])
        XCTAssertFalse(control.beginWrite([0xB8, 0x10, 0]))
    }

    func testServiceDifferencesOnlyForSameRouteAndSuccessfulDiscovery() {
        var history = ServiceComparison()
        XCTAssertEqual(history.compare(route: "one", services: ["180A","FE2C"]), "")
        XCTAssertEqual(history.compare(route: "one", services: []), "")
        let result = history.compare(route: "one", services: ["180A","1812"])
        XCTAssertTrue(result.contains("新增服务 · 1812"))
        XCTAssertTrue(result.contains("消失服务 · FE2C"))
        XCTAssertEqual(history.compare(route: "two", services: ["FE03"]), "")
    }
}

extension ForegroundAndGATTTests {
    func testRecallRequiresSuccessfulServiceReadAndSameOutput() {
        var recall = TrackerRecall()
        let id = UUID()
        recall.remember(route: "A", id: id, services: [])
        XCTAssertNil(recall.identifier(for: "A"))
        recall.remember(route: "A", id: id, services: ["180A", "FE2C"])
        XCTAssertNil(recall.identifier(for: "B"))
        XCTAssertFalse(recall.accepts(route: "A", id: UUID(), name: "WF-1000XM5"))
        XCTAssertTrue(recall.accepts(route: "A", id: id, name: nil))
        XCTAssertTrue(recall.accepts(route: "A", id: id, name: "LE_YY2963"))
        XCTAssertFalse(recall.accepts(route: "A", id: id, name: "WH-1000XM5"))
        XCTAssertFalse(recall.accepts(route: "B", id: id, name: nil))
    }

    func testRecallDoesNotReplaceKnownDeviceOnFailedLookup() {
        var recall = TrackerRecall()
        let id = UUID()
        recall.remember(route: "A", id: id, services: ["180A"])
        recall.remember(route: "A", id: UUID(), services: [])
        recall.remember(route: "", id: UUID(), services: ["180A"])
        XCTAssertEqual(recall.identifier(for: "A"), id)
        recall.remember(route: "B", id: UUID(), services: ["180A"])
        XCTAssertNil(recall.identifier(for: "A"))
    }

    func testSecondAdvertisementCanSupplyMissingName() {
        var search = TrackerDiscovery()
        let id = UUID()
        search.observe(id: id, local: nil, cached: nil, canConnect: true)
        XCTAssertNil(search.unique)
        search.observe(id: id, local: "WF-1000XM5", cached: nil, canConnect: true)
        XCTAssertEqual(search.unique, id)
    }
}

extension ForegroundAndGATTTests {
    private func closing() -> SonyGATTControl {
        var state = SonyGATTControl()
        state.receive([0xB3, 0x10, 0])
        state.receive([0xB7, 0x10, 0])
        XCTAssertEqual(state.request(false), [0xB8, 0x10, 1])
        XCTAssertTrue(state.beginWrite([0xB8, 0x10, 1]))
        return state
    }

    func testDelayedCloseIgnoresStaleInitialParameterAndDuplicates() {
        var state = closing()
        state.receive([0xB7, 0x10, 0])
        XCTAssertTrue(state.replies.isEmpty)
        state.beginReadback()
        state.receive([0xB7, 0x10, 0])
        XCTAssertTrue(state.busy)
        state.beginReadback()
        state.receive([0xB9, 0x10, 1])
        state.receive([0xB7, 0x10, 1])
        state.receive([0xB7, 0x10, 1])
        XCTAssertTrue(state.busy)
        state.beginReadback()
        state.receive([0xB7, 0x10, 1])
        XCTAssertEqual(state.replies, [true, false, false])
        XCTAssertFalse(state.busy)
        XCTAssertEqual(state.enabled, false)
        state.receive([0xB9, 0x10, 0])
        XCTAssertTrue(state.needsHelp)
        XCTAssertEqual(state.enabled, true)
    }

    func testRefusedClosePreservesActualStatus() {
        var state = closing()
        for value: UInt8 in [0, 1, 0, 0] {
            state.beginReadback()
            state.receive([0xB7, 0x10, value])
        }
        state.expire()
        XCTAssertEqual(state.enabled, true)
        XCTAssertTrue(state.needsHelp)
        XCTAssertFalse(state.busy)
    }

    func testReadOnlyCheckRequiresBothSettingAndAvailability() {
        var state = SonyGATTControl()
        state.startReading()
        XCTAssertNil(state.request(false))
        state.receive([0xB7, 0x10, 1])
        XCTAssertTrue(state.busy)
        state.receive([0xB3, 0x10, 0])
        XCTAssertEqual(state.enabled, false)
        XCTAssertFalse(state.busy)
        XCTAssertTrue(state.replies.isEmpty)
    }
}
