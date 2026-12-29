import Foundation
import ICloudCore
import Testing

@testable import ICloudCalendar

@Suite struct FreeSlotsTests {
    private func at(_ iso: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: iso))
    }

    private func ms(_ iso: String) throws -> Int {
        EventReader.milliseconds(try at(iso))
    }

    private func iso(_ milliseconds: Int) -> String {
        ZoneClock.formatUTC(milliseconds)
    }

    private let weekdays = WorkingHours(dayStart: 9 * 60, dayEnd: 17 * 60, days: [1, 2, 3, 4, 5])

    @Test(arguments: [("00:00", 0), ("09:30", 570), ("23:59", 1439), ("24:00", 1440)])
    func parsesClockTimes(value: String, minutes: Int) {
        #expect(FreeSlotFinder.parseClockTime(value) == minutes)
    }

    @Test(arguments: ["9:00", "24:01", "12:60", "noon", "", "09:30 ", "٠٩:٣٠"])
    func rejectsOtherClockTimes(value: String) {
        #expect(FreeSlotFinder.parseClockTime(value) == nil)
    }

    @Test func mergesOverlappingAndTouchingIntervalsAndDropsEmptyOnes() {
        #expect(FreeSlotFinder.merge([5..<7, 1..<3, 3..<4, 6..<9, 8..<8]) == [1..<4, 5..<9])
    }

    @Test func usesLocalWorkingHoursOnChosenDaysAndClipsToTheRange() throws {
        // Friday to Tuesday.
        let windows = try FreeSlotFinder.workingWindows(
            from: try ms("2026-12-04T12:00:00Z"), to: try ms("2026-12-08T10:00:00Z"),
            timeZone: "Europe/London",
            hours: weekdays)
        #expect(
            windows.map { [iso($0.lowerBound), iso($0.upperBound)] } == [
                ["2026-12-04T12:00:00Z", "2026-12-04T17:00:00Z"],
                ["2026-12-07T09:00:00Z", "2026-12-07T17:00:00Z"],
                ["2026-12-08T09:00:00Z", "2026-12-08T10:00:00Z"],
            ])
    }

    @Test func followsTheZoneAcrossADSTChange() throws {
        let allDay = WorkingHours(dayStart: 0, dayEnd: 1440, days: [0, 1, 2, 3, 4, 5, 6])
        // London springs forward on Sunday 29 March 2026, so that day is 23 hours long.
        let windows = try FreeSlotFinder.workingWindows(
            from: try ms("2026-03-29T00:00:00Z"), to: try ms("2026-03-30T23:00:00Z"),
            timeZone: "Europe/London",
            hours: allDay)
        #expect(iso(windows[0].lowerBound) == "2026-03-29T00:00:00Z")
        #expect(iso(windows[0].upperBound) == "2026-03-29T23:00:00Z")
        #expect(iso(windows[1].lowerBound) == "2026-03-29T23:00:00Z")
    }

    @Test func readsWorkingHoursInTheGivenZone() throws {
        let windows = try FreeSlotFinder.workingWindows(
            from: try ms("2026-12-03T00:00:00Z"), to: try ms("2026-12-04T00:00:00Z"),
            timeZone: "America/New_York",
            hours: weekdays)
        #expect(iso(windows[0].lowerBound) == "2026-12-03T14:00:00Z")
    }

    private func query(
        end: String = "2026-12-08T00:00:00Z", minutes: Int, busy: [(String, String)], limit: Int = 50,
        timeZone: String = "UTC"
    ) throws -> FreeSlotQuery {
        FreeSlotQuery(
            range: try at("2026-12-07T00:00:00Z")..<(try at(end)),
            duration: .seconds(minutes * 60),
            timeZone: timeZone,
            workingHours: weekdays,
            busy: try busy.map { try at($0.0)..<(try at($0.1)) },
            limit: limit
        )
    }

    @Test func returnsWholeGapsAtLeastAsLongAsTheDuration() throws {
        let result = try FreeSlotFinder.find(
            try query(
                minutes: 30,
                busy: [
                    ("2026-12-07T09:20:00Z", "2026-12-07T10:00:00Z"),
                    ("2026-12-07T08:00:00Z", "2026-12-07T09:00:00Z"),
                    ("2026-12-07T12:00:00Z", "2026-12-07T13:00:00Z"),
                    ("2026-12-07T12:30:00Z", "2026-12-07T13:15:00Z"),
                    ("2026-12-07T16:45:00Z", "2026-12-07T18:00:00Z"),
                ]))
        #expect(!result.truncated)
        #expect(
            result.slots == [
                try at("2026-12-07T10:00:00Z")..<(try at("2026-12-07T12:00:00Z")),
                try at("2026-12-07T13:15:00Z")..<(try at("2026-12-07T16:45:00Z")),
            ])
    }

    @Test func returnsNothingWhenTheDayIsFullyBooked() throws {
        let result = try FreeSlotFinder.find(
            try query(minutes: 15, busy: [("2026-12-07T00:00:00Z", "2026-12-08T00:00:00Z")]))
        #expect(result.slots.isEmpty)
    }

    @Test func stopsAtTheLimit() throws {
        let result = try FreeSlotFinder.find(
            try query(end: "2026-12-12T00:00:00Z", minutes: 60, busy: [], limit: 3))
        #expect(result.slots.count == 3)
        #expect(result.truncated)
    }

    @Test func refusesAZoneItDoesNotKnow() throws {
        let unknown = try query(minutes: 60, busy: [], timeZone: "Mars/Olympus")
        #expect(throws: ICloudError.refused("Unknown time zone: Mars/Olympus")) {
            try FreeSlotFinder.find(unknown)
        }
    }
}
