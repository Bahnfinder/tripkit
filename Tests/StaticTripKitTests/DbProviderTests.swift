import XCTest
import SwiftyJSON
@testable import TripKit

final class DbProviderTests: XCTestCase {
    let provider = DbProvider()
    let oldID = "A=1@O=Kaiserstraße, Neubiberg@X=11666920@Y=48075399@U=80@L=622352@"
    let station: JSON = ["id": "de_station", "name": "Neubiberg, Kaiserstraße",
                         "location": ["lat": 48.07537, "lng": 11.66697]]
    let row: JSON = [
        "line": ["name": "212", "mode": "bus"], "direction": "Putzbrunn",
        "plannedTime": "2026-12-14T07:02:00.000Z", "predictedTime": "2026-12-14T08:04:00+01:00",
        "scheduledPlatform": "2", "platform": "1", "realTime": true, "runId": "imtakt_run_v1:test",
        "alerts": [["header": "Gleiswechsel"]], "tripCancelled": true
    ]

    func testBoardAndSavedContext() throws {
        let data: JSON = ["station": station, "departures": [row]]
        guard case .success(let boards) = try provider.board(data, id: oldID, limit: 25) else { return XCTFail() }
        let item = try XCTUnwrap(boards.first?.departures.first)
        XCTAssertEqual(item.line.product, .bus)
        XCTAssertEqual(item.destination?.name, "Putzbrunn")
        XCTAssertEqual(item.time.timeIntervalSince(item.plannedTime), 120)
        XCTAssertEqual(item.plannedPlatform, "2")
        XCTAssertEqual(item.platform, "1")
        XCTAssertEqual(item.message, "Gleiswechsel")
        XCTAssertTrue(item.cancelled)
        let context = try XCTUnwrap(item.journeyContext as? DbJourneyContext)
        let archive = try NSKeyedArchiver.archivedData(withRootObject: context, requiringSecureCoding: true)
        let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: DbJourneyContext.self, from: archive)
        XCTAssertEqual(decoded?.journeyId, "imtakt_run_v1:test")
    }

    func testLegacyStationMustMatch() throws {
        var other = station
        other["location","lat"].double = 52.5
        let data: JSON = ["station": other, "departures": [row]]
        guard case .invalidStation = try provider.board(data, id: oldID, limit: 25) else { return XCTFail() }
        provider.queryDepartures(stationId: "8000261", departures: true, time: nil, maxDepartures: 0, equivs: false) { req, result in
            XCTAssertNil(req.postPayload)
            guard case .invalidStation = result else { return XCTFail() }
        }
    }

    func testMissingContextAndTimetableOnly() throws {
        var invalid = row
        invalid["runId"] = .null
        var valid = row
        valid["realTime"].bool = false
        let data: JSON = ["station": station, "departures": [invalid, valid]]
        guard case .success(let boards) = try provider.board(data, id: "de_station", limit: 5) else { return XCTFail() }
        let items = boards.flatMap(\.departures)
        XCTAssertEqual(items.count, 1)
        XCTAssertNil(items.first?.predictedTime)
        XCTAssertNotNil(items.first?.journeyContext)
        XCTAssertThrowsError(try provider.board(["station": station], id: "de_station", limit: 5))
    }

    func testRepeatedStopIsNotDropped() throws {
        var second = row
        second["plannedTime"].string = "2026-12-14T07:12:00Z"
        let data: JSON = ["station": station, "departures": [row, second]]
        guard case .success(let boards) = try provider.board(data, id: "de_station", limit: 5) else { return XCTFail() }
        XCTAssertEqual(boards.first?.departures.count, 2)
    }

    func testLegacyContextsAreNotSentToImTakt() {
        let detail = provider.queryJourneyDetail(context: DbJourneyContext(journeyId: "legacy-id")) { _, result in
            guard case .invalidId = result else { return XCTFail() }
        }
        let refresh = provider.refreshTrip(context: DbRefreshTripContext(contextRecon: "legacy")) { _, result in
            guard case .sessionExpired = result else { return XCTFail() }
        }
        XCTAssertNil(detail.task)
        XCTAssertNil(refresh.task)
    }

    func testEstimatedFormationIsNotPresentedAsVehicleData() {
        let typical: JSON = ["formation": ["source": "typical"], "risEnabled": true,
                             "coaches": [["lengthM": 16.0]], "source": "profile_default"]
        guard case .invalidId = provider.formation(typical) else { return XCTFail() }
    }
}
