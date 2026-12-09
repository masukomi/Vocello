import Foundation
import QwenVoiceCore
import XCTest

final class PronunciationCorrectionsTests: XCTestCase {
    private func rules(_ text: String) -> [PronunciationCorrections.Rule] {
        PronunciationCorrections(parsing: text).rules
    }

    private func apply(_ rules: String, to text: String) -> String {
        PronunciationCorrections(parsing: rules).apply(to: text)
    }

    func testParsesOneRulePerLineWithEitherSeparator() {
        XCTAssertEqual(
            rules("Dachary -> dakahri\n  GIF→jif  \r\nNew   York ->  noo yawk"),
            [
                .init(word: "Dachary", say: "dakahri"),
                .init(word: "GIF", say: "jif"),
                .init(word: "New York", say: "noo yawk"),
            ]
        )
    }

    func testIgnoresLinesWithoutASeparatorOrAWord() {
        XCTAssertEqual(rules("just a note\n -> nothing\n\nword -> say"), [.init(word: "word", say: "say")])
        XCTAssertTrue(PronunciationCorrections(parsing: "").isEmpty)
    }

    func testSplitsAtTheFirstSeparator() {
        XCTAssertEqual(rules("a -> b -> c"), [.init(word: "a", say: "b -> c")])
        XCTAssertEqual(rules("a → b -> c"), [.init(word: "a", say: "b -> c")])
    }

    func testTheLastLineWinsForARepeatedWord() {
        XCTAssertEqual(
            rules("cat -> kat\nDog -> dawg\nCAT -> kaht"),
            [.init(word: "Dog", say: "dawg"), .init(word: "CAT", say: "kaht")]
        )
    }

    func testMatchesWholeWordsIgnoringCase() {
        XCTAssertEqual(apply("cat -> kat", to: "Cat, category, CAT. bobcat cat_1 cat"), "kat, category, kat. bobcat cat_1 kat")
    }

    func testPhraseMatchesAcrossAnyWhitespace() {
        XCTAssertEqual(apply("New York -> noo yawk", to: "In new\n  york today."), "In noo yawk today.")
    }

    func testPunctuationEdgesNeedNoBoundary() {
        XCTAssertEqual(apply("C++ -> see plus plus", to: "I like C++, and C++11."), "I like see plus plus, and see plus plus11.")
    }

    func testLongerWordsWinAndReplacementsAreNotRewritten() {
        let corrections = "York -> yawk\nNew York -> noo york\nnoo -> new"
        XCTAssertEqual(apply(corrections, to: "New York, York, noo"), "noo york, yawk, new")
    }

    func testAnEmptyReplacementDropsTheWord() {
        XCTAssertEqual(apply("um ->", to: "So um yes"), "So  yes")
    }

    func testNonASCIIWordsAndUnmatchedTextPassThrough() {
        XCTAssertEqual(apply("café -> kaffay", to: "Un café, des cafés. 🙂"), "Un kaffay, des cafés. 🙂")
        XCTAssertEqual(apply("zzz -> sleep", to: "Nothing here."), "Nothing here.")
        XCTAssertEqual(apply("", to: "Nothing here."), "Nothing here.")
    }
}
