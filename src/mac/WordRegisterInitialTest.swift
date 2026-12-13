// SPDX-License-Identifier: BSD-3-Clause
import WordRegisterInitial
import XCTest

final class WordRegisterInitialTest: XCTestCase {
    private let legacy = ["default_entry_of_word_register": "　か\rな\n例 ",
                          "default_reading_entry_of_word_register": " か\nなれい　"]

    func testExplicitWordAndReadingFromStandaloneLaunch() {
        let initial = WordRegisterInitialValues.values { legacy[$0] }
        XCTAssertTrue(initial.word == "かな例" && initial.reading == "かなれい")
    }

    func testSelectionDoesNotReuseAnEarlierWordOrReading() {
        let cases: [(String?, String)] = [(nil, ""), ("", ""), (" \r\n　", ""), ("今回\u{0}続き", "今回")]
        for (selection, expected) in cases {
            let launch = WordRegisterInitialValues.environment(forSelection: selection)
            let initial = WordRegisterInitialValues.values { launch[$0] ?? legacy[$0] }
            XCTAssertTrue(initial.word == expected)
            XCTAssertTrue(initial.reading.isEmpty)
        }
    }

    func testLimitAfterRemovingLineBreaksWithoutTrimmingTwice() {
        let prefix = String(repeating: "か\u{3099}", count: 99)
        for last in [" ", "👩‍💻"] {
            let input = "　" + prefix + "\r\n" + last + "末尾"
            let launch = WordRegisterInitialValues.environment(forSelection: input)
            XCTAssertTrue(launch.count == 1 && launch.values.first == prefix + last)
            let initial = WordRegisterInitialValues.values { launch[$0] }
            XCTAssertTrue(initial.word == prefix + last && initial.word.count == 100)
        }
    }
}
