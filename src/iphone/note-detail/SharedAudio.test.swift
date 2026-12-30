import Foundation
import XCTest
@testable import WhimIPhone

final class SharedAudioTests: XCTestCase {
    // Break: a title makes a name that cannot be saved, hides the file, or says nothing.
    func testFileNameComesFromTheTitleAndIsValidEverywhere() throws {
        let date = Date(timeIntervalSince1970: 1_767_225_600), utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        func name(_ title: String) -> String { SharedAudio.fileName(title: title, createdAt: date, timeZone: utc) }
        XCTAssertEqual(name("Crème brûlée"), "Crème brûlée.m4a")
        XCTAssertEqual(name("01/02/2026, 09:05"), "01-02-2026, 09-05.m4a")
        XCTAssertEqual(name("Idea 🎧 again"), "Idea 🎧 again.m4a")
        XCTAssertEqual(name("../..hidden\nline"), "hidden-line.m4a")
        for empty in ["", "  \n ", "...", "//"] { XCTAssertEqual(name(empty), "Recording 2026-01-01 00-00.m4a", empty) }
        XCTAssertEqual(name(String(repeating: "a", count: 500)), String(repeating: "a", count: 80) + ".m4a")
        let family = name(String(repeating: "👨‍👩‍👧‍👦", count: 80))
        XCTAssertLessThanOrEqual(family.utf8.count, 255)
        XCTAssertTrue(family.dropLast(4).allSatisfy { $0 == "👨‍👩‍👧‍👦" }, "No emoji is cut in half")
    }
}
