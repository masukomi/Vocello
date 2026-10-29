import Foundation
@testable import QwenVoiceCore
import XCTest

final class SpokenTextPlanningTests: XCTestCase {
    func testNormalizationIsDeterministicAndConservative() throws {
        let original = "  Cafe\u{301}\u{00A0}\u{00A0}“hello”\r\n\r\n１２３．  "
        let first = try SpokenTextPlanner.plan(originalText: original)
        let second = try SpokenTextPlanner.plan(originalText: original)

        XCTAssertEqual(first.spokenText, "Café \"hello\"\n\n123.")
        XCTAssertEqual(first.spokenText, second.spokenText)
        XCTAssertEqual(first.originalTextDigest, second.originalTextDigest)
        XCTAssertEqual(first.spokenTextDigest, second.spokenTextDigest)
        XCTAssertGreaterThan(first.transformationCount, 0)
    }

    func testProtectedFormsRemainUnchangedAndReceiveTypedRanges() throws {
        let original = "See https://example.com/v1.2, email QA@example.com. Version v2.1 uses U.S.A. rules."
        let plan = try SpokenTextPlanner.plan(originalText: original)

        XCTAssertEqual(plan.spokenText, original)
        let kinds = Set(plan.risks.map(\.kind))
        XCTAssertTrue(kinds.contains(.protectedURL))
        XCTAssertTrue(kinds.contains(.protectedEmail))
        XCTAssertTrue(kinds.contains(.protectedVersion))
        XCTAssertTrue(kinds.contains(.protectedAcronym))

        for risk in plan.risks {
            let source = try plan.sourceSubstring(in: risk.sourceRange)
            let spoken = try risk.spokenRange.map { try plan.spokenSubstring(in: $0) }
            XCTAssertEqual(source, spoken)
        }
    }

    func testAmbiguousFormsAreReportedRatherThanRewritten() throws {
        let original = "Meet 03/04/2026 at 09:30 for $12.50 and 5kg."
        let plan = try SpokenTextPlanner.plan(originalText: original)

        XCTAssertEqual(plan.spokenText, original)
        XCTAssertEqual(
            Set(plan.risks.map(\.kind)),
            Set([
                SpokenTextRiskKind.ambiguousDate,
                .ambiguousTime,
                .ambiguousCurrency,
                .ambiguousUnit,
            ])
        )
    }

    func testCodeSwitchRangeIsDigestBoundAndMappedAcrossUnicode() throws {
        let original = "Hello 日本語 world"
        let digest = SpokenTextPlanner.originalTextDigest(for: original)
        let sourceRange = try utf8Range(of: "日本語", in: original)
        let input = SpokenTextCodeSwitchInput(
            languageIdentifier: "ja-JP",
            sourceRange: DigestBoundTextRange(textDigest: digest, range: sourceRange)
        )

        let plan = try SpokenTextPlanner.plan(originalText: original, codeSwitches: [input])
        let resolved = try XCTUnwrap(plan.codeSwitchRanges.first)
        XCTAssertEqual(try plan.sourceSubstring(in: resolved.sourceRange), "日本語")
        XCTAssertEqual(try plan.spokenSubstring(in: resolved.spokenRange), "日本語")
    }

    func testCodeSwitchRejectsWrongDigestAndNonBoundaryUTF8Offsets() throws {
        let original = "A😀B"
        let digest = SpokenTextPlanner.originalTextDigest(for: original)
        let wrongDigest = SpokenTextCodeSwitchInput(
            languageIdentifier: "en",
            sourceRange: DigestBoundTextRange(
                textDigest: String(repeating: "0", count: 64),
                range: TextUTF8Range(lowerBound: 0, upperBound: 1)
            )
        )
        XCTAssertThrowsError(
            try SpokenTextPlanner.plan(originalText: original, codeSwitches: [wrongDigest])
        ) { error in
            XCTAssertEqual(error as? SpokenTextPlanningError, .sourceDigestMismatch)
        }

        let splitEmoji = SpokenTextCodeSwitchInput(
            languageIdentifier: "und",
            sourceRange: DigestBoundTextRange(
                textDigest: digest,
                range: TextUTF8Range(lowerBound: 2, upperBound: 4)
            )
        )
        XCTAssertThrowsError(
            try SpokenTextPlanner.plan(originalText: original, codeSwitches: [splitEmoji])
        ) { error in
            XCTAssertEqual(error as? SpokenTextPlanningError, .invalidSourceRange)
        }
    }

    func testEvidenceSerializationContainsNoRawText() throws {
        let original = "Private phrase QA@example.com version v2.1"
        let plan = try SpokenTextPlanner.plan(originalText: original)
        let encoded = try plan.evidence.canonicalJSONData()
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))

        XCTAssertFalse(json.contains("Private phrase"))
        XCTAssertFalse(json.contains("QA@example.com"))
        XCTAssertFalse(json.contains("v2.1"))
        XCTAssertTrue(json.contains(plan.originalTextDigest))
        XCTAssertTrue(json.contains(plan.spokenTextDigest))
        XCTAssertEqual(try plan.evidence.canonicalDigest().count, 64)
    }

    private func utf8Range(of needle: String, in text: String) throws -> TextUTF8Range {
        let range = try XCTUnwrap(text.range(of: needle))
        return TextUTF8Range(
            lowerBound: text.utf8.distance(from: text.utf8.startIndex, to: range.lowerBound),
            upperBound: text.utf8.distance(from: text.utf8.startIndex, to: range.upperBound)
        )
    }

    /// CORE-10: a Windows CRLF is one line break, not a paragraph break, so it
    /// plans the 80 ms whitespace pause and not the 500 ms paragraph pause.
    func testWindowsLineBreaksCountAsOneLineBreak() throws {
        XCTAssertEqual(
            try SpokenTextPlanner.plan(originalText: "First line.\r\nSecond line.").spokenText,
            "First line. Second line."
        )
        XCTAssertEqual(
            try SpokenTextPlanner.plan(originalText: "First line.\nSecond line.").spokenText,
            "First line. Second line."
        )
        XCTAssertEqual(
            try SpokenTextPlanner.plan(originalText: "One.\r\n\r\nTwo.").spokenText,
            "One.\n\nTwo."
        )
        XCTAssertEqual(
            try SpokenTextPlanner.plan(originalText: "One.\r\rTwo.").spokenText,
            "One.\n\nTwo."
        )

        let plan = try LongFormPlanner.plan(
            spokenTextPlan: SpokenTextPlanner.plan(
                originalText: "The first sentence runs on.\r\nThe second sentence runs on too."
            ),
            configuration: LongFormPlanningConfiguration(runtimeTokenLimit: 12, baseSeed: 1)
        )
        XCTAssertGreaterThan(plan.segments.count, 1)
        XCTAssertFalse(plan.evidence.segments.contains { $0.boundary == .paragraph })
    }

    // MARK: - Pause markers (GitHub #117)

    /// `<2s>` / `<250ms>` markers leave the spoken text and become pauses at
    /// the position they held, before the whitespace around them; adjacent
    /// markers add up at one position; a leading or trailing marker is dropped.
    func testPauseMarkersBecomePausesAtTheirPosition() throws {
        let plan = try SpokenTextPlanner.plan(
            originalText: "<1s> Wait <2s> for <250ms> <750MS> it.\n\n<3S>Done <5s>"
        )
        XCTAssertEqual(plan.spokenText, "Wait for it.\n\nDone")
        XCTAssertEqual(plan.pauses, [
            SpokenTextPause(spokenOffset: 4, milliseconds: 2_000),
            SpokenTextPause(spokenOffset: 8, milliseconds: 1_000),
            SpokenTextPause(spokenOffset: 12, milliseconds: 3_000),
        ])
        XCTAssertEqual(plan.evidence.spokenTextUTF8ByteCount, plan.spokenText.utf8.count)
        XCTAssertGreaterThan(plan.transformationCount, 0)
        for pause in plan.pauses {
            XCTAssertTrue(plan.spokenText.utf8.index(plan.spokenText.utf8.startIndex, offsetBy: pause.spokenOffset)
                .samePosition(in: plan.spokenText) != nil)
        }

        let plain = try SpokenTextPlanner.plan(originalText: "No markers here.")
        XCTAssertEqual(plain.pauses, [])
        XCTAssertEqual(plain.transformationCount, 0)
    }

    /// Only the exact shape is a marker: a space, a decimal, or words inside
    /// the brackets stay text and are spoken as written. A marker between
    /// words with no spaces still splits there.
    func testOnlyExactPauseMarkersAreRemoved() throws {
        for text in ["Hi <1 s> there.", "Hi <1.5s> there.", "Hi <two seconds> there.", "a < b and b > c", "Hi <1m> there."] {
            let plan = try SpokenTextPlanner.plan(originalText: text)
            XCTAssertEqual(plan.spokenText, text)
            XCTAssertEqual(plan.pauses, [])
        }
        let tight = try SpokenTextPlanner.plan(originalText: "Hello<1s>world")
        XCTAssertEqual(tight.spokenText, "Helloworld")
        XCTAssertEqual(tight.pauses, [SpokenTextPause(spokenOffset: 5, milliseconds: 1_000)])
        XCTAssertEqual(SpokenTextPauseMarker.milliseconds(of: "<2s>"), 2_000)
        XCTAssertEqual(SpokenTextPauseMarker.milliseconds(of: "<250ms>"), 250)
        XCTAssertNil(SpokenTextPauseMarker.milliseconds(of: " <2s>"))
        XCTAssertNil(SpokenTextPauseMarker.milliseconds(of: "<2 s>"))
        XCTAssertEqual(SpokenTextPauseMarker.removingMarkers(from: "a<1s>b<2ms>c"), "abc")
    }

    /// Offsets are UTF-8 bytes of the spoken text, so multi-byte text before a
    /// marker counts its bytes; a marker beside a protected form leaves the
    /// form intact; a fullwidth digit is not a marker.
    func testPauseOffsetsAreUTF8BytesAndProtectedFormsStayIntact() throws {
        for (text, spoken, offset) in [
            ("Café <1s> bar", "Café bar", 5),
            ("日本語<1s>です", "日本語です", 9),
            ("Dr. <1s> Smith", "Dr. Smith", 3),
            ("v1.2 <1s> v1.3", "v1.2 v1.3", 4),
        ] {
            let plan = try SpokenTextPlanner.plan(originalText: text)
            XCTAssertEqual(plan.spokenText, spoken, text)
            XCTAssertEqual(plan.pauses, [SpokenTextPause(spokenOffset: offset, milliseconds: 1_000)], text)
            let longForm = try LongFormPlanner.plan(
                spokenTextPlan: plan,
                configuration: LongFormPlanningConfiguration(runtimeTokenLimit: 1_000, baseSeed: 1)
            )
            XCTAssertEqual(longForm.segments.count, 2, text)
            XCTAssertEqual(longForm.evidence.segments[0].spokenRange.range.upperBound, offset, text)
            XCTAssertEqual(longForm.evidence.segments[0].boundary, .pause, text)
        }
        let fullwidth = try SpokenTextPlanner.plan(originalText: "Hi <２s> there.")
        XCTAssertEqual(fullwidth.spokenText, "Hi <2s> there.")
        XCTAssertEqual(fullwidth.pauses, [])
        XCTAssertFalse(SpokenTextPauseMarker.contains("Hi <２s> there."))
    }

    /// A pause needs a word on each side: a stretch of only punctuation between
    /// two markers folds them into one pause, a marker before the first word is
    /// dropped and one followed by nothing speakable is dropped, so no planned
    /// segment is a take the model would end before any audio (U29).
    func testPausesNeverLeaveAnUnspeakableSegment() throws {
        let trailingPunctuation = try SpokenTextPlanner.plan(originalText: "Wait<2s>!")
        XCTAssertEqual(trailingPunctuation.spokenText, "Wait!")
        XCTAssertEqual(trailingPunctuation.pauses, [])
        let between = try SpokenTextPlanner.plan(originalText: "Hello <1s> ... <1s> world")
        XCTAssertEqual(between.spokenText, "Hello ... world")
        XCTAssertEqual(between.pauses, [SpokenTextPause(spokenOffset: 5, milliseconds: 2_000)])
        let leading = try SpokenTextPlanner.plan(originalText: "... <1s> Hello <1s> there")
        XCTAssertEqual(leading.pauses, [SpokenTextPause(spokenOffset: 9, milliseconds: 1_000)])
        let plan = try LongFormPlanner.plan(
            spokenTextPlan: between,
            configuration: LongFormPlanningConfiguration(runtimeTokenLimit: 1_000, baseSeed: 1)
        )
        XCTAssertEqual(plan.segments.map(\.spokenTextForGeneration), ["Hello", "... world"])
        for segment in plan.segments {
            XCTAssertTrue(SingleTakeScriptBudget.hasSpeakableContent(segment.spokenTextForGeneration))
        }
    }

    /// A marker outside 1 ms to 30 s is refused, as is a run of adjacent markers
    /// that adds up past 30 s; a run that stays inside is one pause.
    func testPauseMarkersOutsideTheRangeAreRefused() throws {
        for (text, milliseconds) in [("Hi <0ms> there.", 0), ("Hi <0s> there.", 0), ("Hi <31s> there.", 31_000),
                                     ("Hi <30001ms> there.", 30_001), ("Hi <20s> <10001ms> there.", 30_001)] {
            XCTAssertThrowsError(try SpokenTextPlanner.plan(originalText: text), text) { error in
                XCTAssertEqual(error as? SpokenTextPlanningError, .pauseOutOfRange(milliseconds: milliseconds), text)
                XCTAssertTrue(error.localizedDescription.contains("\(milliseconds) ms"), error.localizedDescription)
            }
        }
        XCTAssertThrowsError(try SpokenTextPlanner.plan(originalText: "Hi <99999999999999999999s> there.")) { error in
            XCTAssertEqual(error as? SpokenTextPlanningError, .pauseOutOfRange(milliseconds: Int.max))
        }
        // A leading out-of-range marker is still refused, not dropped.
        XCTAssertThrowsError(try SpokenTextPlanner.plan(originalText: "<40s> Hi there."))
        let edge = try SpokenTextPlanner.plan(originalText: "Hi <1ms> <29999ms> there. <30s> Yes.")
        XCTAssertEqual(edge.spokenText, "Hi there. Yes.")
        XCTAssertEqual(edge.pauses.map(\.milliseconds), [30_000, 30_000])
    }

    func testNormalizationIsIdempotent() throws {
        let original = "  Cafe\u{301}\u{00A0}\u{00A0}\u{201C}hello\u{201D}\r\n\r\n\u{FF11}\u{FF12}\u{FF13}\u{FF0E}  "
        let first = try SpokenTextPlanner.plan(originalText: original)
        XCTAssertGreaterThan(first.transformationCount, 0)
        let second = try SpokenTextPlanner.plan(originalText: first.spokenText)
        XCTAssertEqual(second.spokenText, first.spokenText)
        XCTAssertEqual(second.transformationCount, 0)
    }

    /// Phase 10 standing contract: the engine now normalizes every take's
    /// script, so the fixed benchmark corpus must be normalization-invariant
    /// or characterization controls across the change would stop being
    /// comparable. A failure here means either the corpus or the normalizer
    /// changed; both are promotion-grade decisions, never a silent edit.
    func testBenchmarkCorpusIsNormalizationInvariant() throws {
        var texts = BenchMatrixSpec.corpus.map(\.text)
        texts.append(BenchMatrixSpec.defaultDesignBrief)
        for text in texts {
            let plan = try SpokenTextPlanner.plan(originalText: text)
            XCTAssertEqual(plan.spokenText, text)
            XCTAssertEqual(plan.transformationCount, 0, text)
        }
    }

    func testPromptAssemblySpeaksTheSpokenTextOverride() throws {
        let request = GenerationRequest(
            mode: .custom,
            modelID: "pro_custom_speed",
            text: "\u{FF11}\u{FF12}\u{FF13}\u{FF0E} The train left.",
            outputPath: "/tmp/unused.wav",
            shouldStream: true,
            payload: .custom(speakerID: "aiden", deliveryStyle: nil),
            generationID: UUID()
        )
        let plan = try SpokenTextPlanner.plan(originalText: request.text)
        XCTAssertGreaterThan(plan.transformationCount, 0)
        let assembly = GenerationSemantics.qwen3PromptAssembly(
            for: request,
            capabilities: Self.customCapabilities,
            spokenText: plan.spokenText
        )
        XCTAssertEqual(assembly.text, plan.spokenText)
    }

    /// Seed identity v2: an Auto language take draws its own seed, so the
    /// request-resolved prompt digest, which the engine row and the iPhone
    /// sentinel both stamp, is what proves Auto resolved to the pinned language.
    func testAutoAndPinnedRequestsOfOneScriptShareOnePromptDigest() throws {
        func digest(_ hint: Qwen3SupportedLanguage) throws -> String {
            let request = GenerationRequest(
                mode: .custom,
                modelID: "pro_custom_speed",
                text: "Le train a quitté la gare à l'aube.",
                outputPath: "/tmp/unused.wav",
                shouldStream: true,
                languageHint: hint.rawValue,
                payload: .custom(speakerID: "aiden", deliveryStyle: nil),
                seed: hint == .auto ? 2 : 1
            )
            return try XCTUnwrap(GenerationSemantics.promptAssemblyDigest(
                GenerationSemantics.qwen3PromptAssembly(for: request, capabilities: Self.customCapabilities)
            ))
        }
        let pinned = try digest(.french)
        XCTAssertEqual(pinned.count, 64)
        XCTAssertEqual(try digest(.auto), pinned)
        XCTAssertNotEqual(try digest(.english), pinned)
    }

    private static let customCapabilities = Qwen3TTSModelCapabilities(
        modelSize: .pro1b7,
        familyType: .customVoice,
        supportsInstructionControl: true,
        supportsVoiceClone: false,
        supportsXVectorOnlyClone: false,
        requiresSpeakerEncoder: false,
        tokenizerProfile: Qwen3TTSTokenizerProfile(
            name: "qwen3",
            sampleRateHz: 24_000,
            frameRateHz: 12.5,
            decoderQuantizers: 16,
            encoderValidQuantizers: 8,
            encoderConfiguredQuantizers: 8,
            codebookSize: 2_048,
            semanticCodebookSize: 4_096
        ),
        generationDefaults: Qwen3TTSGenerationDefaultsProfile(
            checkpointMaxNewTokens: nil,
            wrapperFallbackMaxNewTokens: 2_048,
            appPolicyMaxNewTokens: 2_048,
            temperature: 0.9,
            topP: 1,
            topK: 50,
            doSample: true,
            repetitionPenalty: 1.05,
            source: .appPolicy
        ),
        artifactAvailability: .publicArtifact
    )
}
