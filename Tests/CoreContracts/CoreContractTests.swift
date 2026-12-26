import Foundation
import XCTest
@testable import March7thCoreContracts

final class CoreContractTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    private func settings() throws -> SettingsContract {
        let url = root.appendingPathComponent("AutomationCore/contracts/settings-v1.json")
        return try JSONDecoder().decode(SettingsContract.self, from: Data(contentsOf: url))
    }

    private func tasks() throws -> TasksContract {
        let url = root.appendingPathComponent("AutomationCore/contracts/tasks-v1.json")
        return try JSONDecoder().decode(TasksContract.self, from: Data(contentsOf: url))
    }

    func testGeneratedCoversOfficialInventory() throws {
        let settings = try settings()
        XCTAssertEqual(settings.requiredKeys.count, 108)
        XCTAssertEqual(Set(settings.requiredKeys), Set(settings.defaults.keys))
        XCTAssertEqual(try tasks().tasks.map(\.id), OfficialTask.allCases.map(\.rawValue))
        XCTAssertEqual(OfficialTask.allCases.count, 14)
        XCTAssertEqual(try tasks().loopMaximumConsecutiveFailures, 3)
    }

    func testOfficialDefaultsPassSwiftValidationAndRoundTrip() throws {
        let contract = try settings()
        let configuration = TaskConfiguration(contract: contract)
        try configuration.validate(against: contract)
        let data = try configuration.payloadData(against: contract)
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: data)
        XCTAssertEqual(Set(decoded.keys), Set(contract.requiredKeys))
        XCTAssertEqual(decoded, configuration.values)
    }

    func testMissingAndAdditionalSettingsAreRejected() throws {
        let contract = try settings()
        var missing = TaskConfiguration(contract: contract)
        missing[contract.requiredKeys[0]] = nil
        XCTAssertThrowsError(try missing.validate(against: contract))
        var extra = TaskConfiguration(contract: contract)
        extra["ios_unofficial_key"] = .bool(true)
        XCTAssertThrowsError(try extra.validate(against: contract))
    }

    func testExplicitRangeFailures() throws {
        let contract = try settings()
        var queue = TaskConfiguration(contract: contract)
        queue["cloud_game_max_queue_time"] = .int(121)
        XCTAssertThrowsError(try queue.validate(against: contract))
        var divergent = TaskConfiguration(contract: contract)
        divergent["weekly_divergent_level"] = .int(7)
        XCTAssertThrowsError(try divergent.validate(against: contract))
        var team = TaskConfiguration(contract: contract)
        team["unknowable_team_number"] = .int(20)
        XCTAssertThrowsError(try team.validate(against: contract))
    }

    func testStationAndChallengeShapesAreValidated() throws {
        let contract = try settings()
        var duplicateStation = TaskConfiguration(contract: contract)
        duplicateStation["divergent_station_disabled"] = .array([.string("战斗"), .string("战斗")])
        XCTAssertThrowsError(try duplicateStation.validate(against: contract))
        var badLevels = TaskConfiguration(contract: contract)
        badLevels["forgottenhall_level"] = .array([.int(8), .int(2)])
        XCTAssertThrowsError(try badLevels.validate(against: contract))
        var emptyTeam = TaskConfiguration(contract: contract)
        emptyTeam["forgottenhall_team1"] = .array([])
        XCTAssertThrowsError(try emptyTeam.validate(against: contract))
        let defaults = TaskConfiguration(contract: contract)
        let firstMember = try XCTUnwrap(defaults["forgottenhall_team1"]?.arrayValue?.first)
        var duplicateTeam = TaskConfiguration(contract: contract)
        duplicateTeam["forgottenhall_team1"] = .array([firstMember, firstMember])
        XCTAssertThrowsError(try duplicateTeam.validate(against: contract))
        var duplicateSupport = TaskConfiguration(contract: contract)
        duplicateSupport["borrow_friends"] = .array([
            .array([.string("March7th"), .string("A")]),
            .array([.string("March7th"), .string("B")]),
        ])
        XCTAssertThrowsError(try duplicateSupport.validate(against: contract))
    }

    func testOfficialSupportEntriesRemainValid() throws {
        let contract = try settings()
        let configuration = TaskConfiguration(contract: contract)
        let entries = configuration["borrow_friends"]?.arrayValue ?? []
        XCTAssertTrue(entries.contains(.array([.string("None"), .string("")])))
        try configuration.validate(against: contract)
    }
}
