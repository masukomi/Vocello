import AVFoundation
import Foundation
@testable import QwenVoiceCore
import XCTest

final class LongFormAssemblyTests: XCTestCase {
    @concurrent func testOneSegmentPublishesReadableTrimmedAtomicWAVAndFrameMap() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let source = try fixture.makeSegment(index: 1, audibleFrames: 800, edgeSilence: 200)
        let output = fixture.directory.appendingPathComponent("joined.wav")
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: [source],
            outputURL: output,
            configuration: fixture.configuration
        )

        XCTAssertTrue(evidence.outputReadable)
        XCTAssertEqual(evidence.segmentCount, 1)
        XCTAssertEqual(evidence.segments[0].trimmedLeadingFrames, 200)
        XCTAssertEqual(evidence.segments[0].trimmedTrailingFrames, 200)
        XCTAssertEqual(evidence.segments[0].contentOutputRange.count, 800)
        XCTAssertEqual(evidence.segments[0].insertedPauseOutputRange.count, 0)
        XCTAssertEqual(evidence.outputFrameCount, 800)
        XCTAssertEqual(try AVAudioFile(forReading: output).length, 800)
        XCTAssertEqual(evidence.outputDigest.count, 64)
        XCTAssertEqual(try fixture.visibleFiles(named: "joined"), ["joined.wav"])
    }

    @concurrent func testTenSegmentsUseBoundaryPausesAndContiguousFrameMap() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let segments = try (1...10).map {
            try fixture.makeSegment(index: $0, audibleFrames: 500, edgeSilence: 64)
        }
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: segments,
            outputURL: fixture.directory.appendingPathComponent("joined.wav"),
            configuration: fixture.configuration
        )

        XCTAssertEqual(evidence.segmentCount, 10)
        XCTAssertEqual(
            evidence.workingSetFrameUpperBound,
            fixture.configuration.blockFrames * 3
        )
        for index in evidence.segments.indices {
            let map = evidence.segments[index]
            XCTAssertEqual(map.contentOutputRange.count, 500)
            if index < evidence.segments.count - 1 {
                XCTAssertEqual(map.insertedPauseOutputRange.count, 480)
                XCTAssertEqual(
                    map.insertedPauseOutputRange.upperBound,
                    evidence.segments[index + 1].contentOutputRange.lowerBound
                )
            } else {
                XCTAssertEqual(map.insertedPauseOutputRange.count, 0)
            }
        }
        XCTAssertEqual(evidence.outputFrameCount, 10 * 500 + 9 * 480)
        XCTAssertGreaterThan(evidence.maximumSegmentBoundaryJump, 0)
        XCTAssertLessThan(evidence.maximumSegmentBoundaryJump, 4_000)
    }

    @concurrent func testStepDiscontinuityRecordsBoundaryJumpAdvisoryWarning() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        // Two loud square-wave segments joined with no pause: an even audible
        // frame count ends the first segment at -amplitude while the next
        // starts at +amplitude, so the join is a full-scale step.
        let sources = try [1, 2].map { index in
            LongFormAssemblySegmentSource(
                segmentID: "segment-\(index)",
                audioURL: try fixture.makeAudioFile(
                    name: "segment-\(index)",
                    audibleFrames: 2_000,
                    edgeSilence: 0,
                    amplitude: 20_000
                ),
                boundary: .safeClause,
                intendedPauseMilliseconds: 0
            )
        }
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: sources,
            outputURL: fixture.directory.appendingPathComponent("joined.wav"),
            configuration: fixture.configuration
        )

        XCTAssertGreaterThan(
            evidence.maximumSegmentBoundaryJump,
            LongFormAssemblyEvidence.advisoryMaximumSegmentBoundaryJump
        )
        XCTAssertTrue(evidence.exceedsAdvisoryBoundaryJump)
        XCTAssertEqual(
            evidence.advisoryWarnings,
            ["boundary_jump:\(evidence.maximumSegmentBoundaryJump)"]
        )

        // The derived typed gate mirrors the warn-first advisory contract and
        // carries the joined output digest plus the measured boundary jump.
        let gate = evidence.longFormContinuityGateResult()
        XCTAssertEqual(gate.gate, .longFormContinuity)
        XCTAssertEqual(gate.outcome, .warning)
        XCTAssertEqual(gate.evidenceDigest, evidence.outputDigest)
        XCTAssertEqual(
            gate.measurements.first { $0.key == .boundaryDiscontinuity }?.value,
            Double(evidence.maximumSegmentBoundaryJump)
        )
    }

    /// CORE-12: a quiet segment with a near-ceiling peak is boosted only up to
    /// the limiter's ceiling, never clipped at full scale; a quiet segment
    /// without such a peak still gets the full loudness gain.
    @concurrent func testLoudnessGainNeverPushesAPeakPastTheCeiling() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let peak: Int16 = 31_000
        // The spikes sit past the first 60 ms, outside the v3 onset window,
        // so this stays a gain case and nothing is cut.
        var peaky = (0..<3_500).map { frame -> Int16 in frame.isMultiple(of: 2) ? 1_000 : -1_000 }
        for index in stride(from: 1_500, to: 3_500, by: 400) {
            peaky[index] = peak
            peaky[index + 1] = -peak
        }
        let peakyURL = fixture.directory.appendingPathComponent("peaky.wav")
        try AtomicPCM16WAVWriter.write(
            pcmSamples: peaky,
            sampleRate: fixture.configuration.sampleRate,
            outputURL: peakyURL
        )
        let quietURL = try fixture.makeAudioFile(
            name: "quiet",
            audibleFrames: 2_000,
            edgeSilence: 0,
            amplitude: 1_000
        )
        let output = fixture.directory.appendingPathComponent("joined.wav")
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: [
                LongFormAssemblySegmentSource(
                    segmentID: "peaky",
                    audioURL: peakyURL,
                    boundary: .sentence,
                    intendedPauseMilliseconds: 0
                ),
                LongFormAssemblySegmentSource(
                    segmentID: "quiet",
                    audioURL: quietURL,
                    boundary: .endOfText,
                    intendedPauseMilliseconds: 0
                ),
            ],
            outputURL: output,
            configuration: fixture.configuration
        )

        let ceiling = Double(PCM16StreamLimiter.ceiling) * Double(Int16.max)
        let peakyGain = evidence.segments[0].appliedGain
        XCTAssertNil(evidence.segments[0].onsetDeclickFrames)
        XCTAssertEqual(evidence.segments[0].contentOutputRange.count, 3_500)
        XCTAssertGreaterThan(peakyGain, 1, "the quiet body still gets a boost")
        XCTAssertLessThan(peakyGain, fixture.configuration.maximumGain)
        XCTAssertLessThanOrEqual(Double(peak) * peakyGain, ceiling + 0.5)
        XCTAssertEqual(evidence.segments[1].appliedGain, fixture.configuration.maximumGain)

        let file = try AVAudioFile(forReading: output, commonFormat: .pcmFormatInt16, interleaved: false)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        )
        try file.read(into: buffer)
        let samples = unsafe try XCTUnwrap(buffer.int16ChannelData?[0])
        let maximum = (0..<Int(buffer.frameLength)).map { unsafe abs(Int(samples[$0])) }.max() ?? 0
        XCTAssertLessThanOrEqual(Double(maximum), ceiling + 0.5)
        XCTAssertLessThan(maximum, Int(Int16.max), "no sample reaches the 16-bit clamp")
    }

    @concurrent func testSmoothJoinRecordsNoAdvisoryAndOldEvidenceDecodesWithoutTheField() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let segments = try (1...2).map {
            try fixture.makeSegment(index: $0, audibleFrames: 500, edgeSilence: 64)
        }
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: segments,
            outputURL: fixture.directory.appendingPathComponent("joined.wav"),
            configuration: fixture.configuration
        )
        XCTAssertFalse(evidence.exceedsAdvisoryBoundaryJump)
        XCTAssertNil(evidence.advisoryWarnings)
        XCTAssertEqual(evidence.longFormContinuityGateResult().outcome, .pass)

        // Pre-advisory manifests carry no advisoryWarnings key; decoding them
        // must keep working.
        var payload = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(evidence)) as? [String: Any]
        )
        payload.removeValue(forKey: "advisoryWarnings")
        let decoded = try JSONDecoder().decode(
            LongFormAssemblyEvidence.self,
            from: JSONSerialization.data(withJSONObject: payload)
        )
        XCTAssertNil(decoded.advisoryWarnings)
        XCTAssertEqual(decoded.maximumSegmentBoundaryJump, evidence.maximumSegmentBoundaryJump)
    }

    @concurrent func testDefaultPauseComesFromPlannerBoundarySemantics() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let firstURL = try fixture.makeAudioFile(
            name: "paragraph",
            audibleFrames: 100,
            edgeSilence: 0
        )
        let secondURL = try fixture.makeAudioFile(
            name: "ending",
            audibleFrames: 100,
            edgeSilence: 0
        )
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: [
                LongFormAssemblySegmentSource(
                    segmentID: "paragraph",
                    lineage: LongFormRevisionLineage(
                        revision: 2,
                        parentPlanDigest: "parent-plan-digest",
                        replacesSegmentID: "paragraph-v1"
                    ),
                    audioURL: firstURL,
                    boundary: .paragraph
                ),
                LongFormAssemblySegmentSource(
                    segmentID: "ending",
                    audioURL: secondURL,
                    boundary: .endOfText
                ),
            ],
            outputURL: fixture.directory.appendingPathComponent("joined.wav"),
            configuration: fixture.configuration
        )

        XCTAssertEqual(
            evidence.segments[0].insertedPauseOutputRange.count,
            12_000
        )
        XCTAssertEqual(evidence.segments[0].lineage.revision, 2)
        XCTAssertEqual(evidence.segments[0].lineage.replacesSegmentID, "paragraph-v1")
        XCTAssertEqual(evidence.segments[1].insertedPauseOutputRange.count, 0)
    }

    /// GitHub #117: a planned `<2s>` pause is written as exactly that much
    /// silence after its segment, and the joined length counts it.
    @concurrent func testScriptPauseIsWrittenAsExactlyThatMuchSilence() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let first = try fixture.makeAudioFile(name: "before", audibleFrames: 100, edgeSilence: 0)
        let second = try fixture.makeAudioFile(name: "after", audibleFrames: 100, edgeSilence: 0)
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: [
                LongFormAssemblySegmentSource(
                    segmentID: "before", audioURL: first, boundary: .pause, intendedPauseMilliseconds: 2_000
                ),
                LongFormAssemblySegmentSource(segmentID: "after", audioURL: second, boundary: .endOfText),
            ],
            outputURL: fixture.directory.appendingPathComponent("joined.wav"),
            configuration: fixture.configuration
        )

        XCTAssertEqual(evidence.segments[0].boundary, .pause)
        XCTAssertEqual(evidence.segments[0].insertedPauseOutputRange.count, 48_000)
        XCTAssertEqual(evidence.outputFrameCount, 200 + 48_000)
        // The joined check skips exactly the script's pause, so a 2 s pause is
        // not the dropout it would otherwise be (GitHub #117).
        XCTAssertEqual(evidence.scriptPauseOutputFrameRanges, [100 ..< 48_100])
    }

    @concurrent func testOnlyScriptPausesAreExcludedFromTheJoinedCheck() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let segments = try (1...3).map {
            try fixture.makeSegment(index: $0, audibleFrames: 500, edgeSilence: 0)
        }
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: [
                LongFormAssemblySegmentSource(
                    segmentID: segments[0].segmentID, audioURL: segments[0].audioURL, boundary: .sentence
                ),
                LongFormAssemblySegmentSource(
                    segmentID: segments[1].segmentID, audioURL: segments[1].audioURL,
                    boundary: .pause, intendedPauseMilliseconds: 250
                ),
                LongFormAssemblySegmentSource(
                    segmentID: segments[2].segmentID, audioURL: segments[2].audioURL, boundary: .endOfText
                ),
            ],
            outputURL: fixture.directory.appendingPathComponent("joined.wav"),
            configuration: fixture.configuration
        )

        // The sentence boundary's own pause stays in the check (the plan's
        // pause budget counts it); only the marker's 250 ms (6,000 frames) leaves.
        let sentencePause = evidence.segments[0].insertedPauseOutputRange
        XCTAssertGreaterThan(sentencePause.count, 0)
        let markerPause = evidence.segments[1].insertedPauseOutputRange
        XCTAssertEqual(markerPause.count, 6_000)
        XCTAssertEqual(
            evidence.scriptPauseOutputFrameRanges,
            [Int(markerPause.lowerBound) ..< Int(markerPause.upperBound)]
        )
    }

    @concurrent func testHundredSegmentsRetainFixedWorkingSetProxy() async throws {
        let fixture = try Fixture(blockFrames: 128)
        defer { fixture.cleanup() }
        let segments = try (1...100).map {
            try fixture.makeSegment(index: $0, audibleFrames: 257, edgeSilence: 32)
        }
        let output = fixture.directory.appendingPathComponent("joined.wav")
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: segments,
            outputURL: output,
            configuration: fixture.configuration
        )

        XCTAssertEqual(evidence.segmentCount, 100)
        XCTAssertEqual(evidence.workingSetFrameUpperBound, 384)
        XCTAssertEqual(evidence.outputFrameCount, 100 * 257 + 99 * 480)
        XCTAssertEqual(try AVAudioFile(forReading: output).length, evidence.outputFrameCount)
        XCTAssertTrue(evidence.segments.allSatisfy { $0.contentOutputRange.count == 257 })
    }

    @concurrent func testGainIsBoundedAndFadesAreRestrictedToVerifiedNonSpeech() async throws {
        let fixture = try Fixture(maximumTrimMillisecondsPerEdge: 1)
        defer { fixture.cleanup() }
        let source = try fixture.makeSegment(
            index: 1,
            audibleFrames: 400,
            edgeSilence: 100,
            amplitude: 500
        )
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: [source],
            outputURL: fixture.directory.appendingPathComponent("joined.wav"),
            configuration: fixture.configuration
        )
        let map = evidence.segments[0]

        XCTAssertEqual(map.appliedGain, fixture.configuration.maximumGain, accuracy: 0.0001)
        XCTAssertGreaterThan(map.verifiedNonSpeechFadeInFrames, 0)
        XCTAssertGreaterThan(map.verifiedNonSpeechFadeOutFrames, 0)
        XCTAssertLessThanOrEqual(map.verifiedNonSpeechFadeInFrames, 240)
        XCTAssertLessThanOrEqual(map.verifiedNonSpeechFadeOutFrames, 240)
    }

    @concurrent func testCancellationLeavesNoPartialOrStagingOutput() async throws {
        let fixture = try Fixture(blockFrames: 64)
        defer { fixture.cleanup() }
        let segments = try (1...100).map {
            try fixture.makeSegment(index: $0, audibleFrames: 8_000, edgeSilence: 100)
        }
        let output = fixture.directory.appendingPathComponent("joined.wav")
        let configuration = fixture.configuration
        let task = Task.detached { @concurrent @Sendable in
            try await BoundedLongFormAssembler.assemble(
                segments: segments,
                outputURL: output,
                configuration: configuration
            )
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try fixture.visibleFiles(named: "joined"), [])
    }

    @concurrent func testSilentSegmentFailsClosedWithoutPublishing() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let url = fixture.directory.appendingPathComponent("silent.wav")
        try AtomicPCM16WAVWriter.write(
            pcmSamples: [Int16](repeating: 0, count: 1_000),
            sampleRate: fixture.configuration.sampleRate,
            outputURL: url
        )
        let output = fixture.directory.appendingPathComponent("joined.wav")
        do {
            _ = try await BoundedLongFormAssembler.assemble(
                segments: [
                    LongFormAssemblySegmentSource(
                        segmentID: "silent",
                        audioURL: url,
                        boundary: .endOfText
                    ),
                ],
                outputURL: output,
                configuration: fixture.configuration
            )
            XCTFail("Expected silent segment rejection")
        } catch {
            XCTAssertEqual(error as? LongFormAssemblyError, .emptyOrSilentSegment(segmentID: "silent"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    // MARK: - Onset declick (v3, GitHub #117)

    /// Reads the joined output's samples.
    private func samples(of url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw LongFormAssemblyError.unreadablePublishedOutput
        }
        try file.read(into: buffer)
        guard let channel = unsafe buffer.int16ChannelData?[0] else { throw LongFormAssemblyError.unreadablePublishedOutput }
        return unsafe Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private func joinAlone(_ fixture: Fixture, _ url: URL, name: String) async throws -> (LongFormSegmentOutputFrameMap, [Int16]) {
        let output = fixture.directory.appendingPathComponent("\(name)-joined.wav")
        let evidence = try await BoundedLongFormAssembler.assemble(
            segments: [LongFormAssemblySegmentSource(segmentID: name, audioURL: url, boundary: .endOfText)],
            outputURL: output,
            configuration: fixture.configuration
        )
        return (evidence.segments[0], try samples(of: output))
    }

    /// A near-full-scale burst in a take's first 2 ms (the decoder's first
    /// frames) is cut, and the content fades in over 5 ms from the cut.
    @concurrent func testADecoderBurstAtTheTakeStartIsCutBeforeTheJoin() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let burst = fixture.click(frames: 48, amplitude: 20_000)
        let url = try fixture.makeAudioFile(
            name: "burst", samples: burst + fixture.silence(milliseconds: 20) + fixture.speechLikeTone(frames: 2_400)
        )

        let (map, joined) = try await joinAlone(fixture, url, name: "burst")

        XCTAssertEqual(map.onsetDeclickFrames, 48, "the two milliseconds of the burst")
        XCTAssertEqual(map.trimmedLeadingFrames, 48)
        XCTAssertEqual(map.verifiedNonSpeechFadeInFrames, 120, "5 ms after the cut")
        XCTAssertEqual(joined.count, 480 + 2_400)
        XCTAssertEqual(joined.prefix(480).map { abs(Int($0)) }.max(), 0, "the silence before the tone is intact")
        XCTAssertGreaterThan(joined.suffix(2_400).map { abs(Int($0)) }.max() ?? 0, 5_000, "the tone follows whole")
    }

    /// A 3 ms spike 23 ms in, before speech, is cut with everything before it.
    @concurrent func testASpikeBeforeSpeechIsCutBeforeTheJoin() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let url = try fixture.makeAudioFile(
            name: "spike",
            samples: fixture.silence(milliseconds: 23) + fixture.click(frames: 72, amplitude: 9_000)
                + fixture.silence(milliseconds: 54) + fixture.speechLikeTone(frames: 2_400)
        )

        let (map, joined) = try await joinAlone(fixture, url, name: "spike")

        // The leading silence alone would be trimmed to the spike; the cut
        // moves the content past it.
        XCTAssertEqual(map.trimmedLeadingFrames, 26 * 24)
        XCTAssertEqual(map.onsetDeclickFrames, 3 * 24)
        XCTAssertEqual(joined.prefix(54 * 24).map { abs(Int($0)) }.max(), 0)
        XCTAssertEqual(joined.count, 54 * 24 + 2_400)
    }

    /// Speech from the first frame has no sharp step and joins untouched; a
    /// short take that is only a transient is kept whole, not cut to nothing.
    @concurrent func testSpeechAndAShortTakeAreNotMistakenForAClick() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let speech = try fixture.makeAudioFile(name: "speech", samples: fixture.speechLikeTone(frames: 4_800))
        let (speechMap, joinedSpeech) = try await joinAlone(fixture, speech, name: "speech")
        XCTAssertNil(speechMap.onsetDeclickFrames)
        XCTAssertLessThanOrEqual(speechMap.trimmedLeadingFrames, 1, "the sine's zero crossing at most")
        XCTAssertEqual(speechMap.verifiedNonSpeechFadeInFrames, 0, "no fade over speech")
        XCTAssertGreaterThanOrEqual(joinedSpeech.count, 4_798)

        let short = try fixture.makeAudioFile(
            name: "short", samples: fixture.silence(milliseconds: 4) + fixture.click(frames: 400, amplitude: 3_000)
                + fixture.silence(milliseconds: 100)
        )
        let (shortMap, _) = try await joinAlone(fixture, short, name: "short")
        XCTAssertNil(shortMap.onsetDeclickFrames, "nothing audible follows, so it is the content")
        XCTAssertEqual(shortMap.contentOutputRange.count, 400)
    }

    /// A sharp step past the first 50 ms is speech to the join.
    @concurrent func testAStepAfterTheOnsetWindowIsLeftAlone() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let url = try fixture.makeAudioFile(
            name: "late",
            samples: fixture.silence(milliseconds: 60) + fixture.click(frames: 72, amplitude: 9_000)
                + fixture.silence(milliseconds: 30) + fixture.speechLikeTone(frames: 2_400)
        )
        let (map, _) = try await joinAlone(fixture, url, name: "late")
        XCTAssertNil(map.onsetDeclickFrames)
        XCTAssertEqual(map.trimmedLeadingFrames, 60 * 24)
    }

    func testTheOnsetRuleReadsTheProfileItIsGiven() {
        // A burst in ms 0-2 up to 31,000 ahead of speech at 10,000 from ms 3:
        // the cut takes the burst and the one quieter millisecond after it.
        var peaks = [Int](repeating: 10_000, count: 60)
        var steps = [Int](repeating: 600, count: 60)
        peaks[0] = 20_000; peaks[1] = 31_000; peaks[2] = 11_000
        steps[0] = 14_000; steps[1] = 14_500; steps[2] = 8_500
        XCTAssertEqual(
            BoundedLongFormAssembler.onsetDeclickCut(peaks: peaks, steps: steps, framesPerMillisecond: 24, lastAudibleExclusive: 100_000),
            4 * 24
        )
        // A spike at ms 22 that decays over four milliseconds before quiet:
        // the cut ends where its tail does.
        var spikePeaks = [Int](repeating: 300, count: 60)
        var spikeSteps = [Int](repeating: 60, count: 60)
        spikePeaks[22] = 6_349; spikePeaks[23] = 5_953; spikePeaks[24] = 3_684; spikePeaks[25] = 1_720; spikePeaks[26] = 1_677
        spikeSteps[22] = 2_237; spikeSteps[23] = 1_831; spikeSteps[24] = 1_665
        XCTAssertEqual(
            BoundedLongFormAssembler.onsetDeclickCut(
                peaks: spikePeaks, steps: spikeSteps, framesPerMillisecond: 24, lastAudibleExclusive: 100_000
            ),
            27 * 24
        )
        // The same burst with nothing audible past any millisecond's lookahead is kept.
        XCTAssertNil(
            BoundedLongFormAssembler.onsetDeclickCut(peaks: peaks, steps: steps, framesPerMillisecond: 24, lastAudibleExclusive: 10 * 24)
        )
        // A level that only drops to 70 percent is speech.
        peaks[3...12] = ArraySlice(repeating: 22_000, count: 10)
        XCTAssertNil(
            BoundedLongFormAssembler.onsetDeclickCut(peaks: peaks, steps: steps, framesPerMillisecond: 24, lastAudibleExclusive: 100_000)
        )
    }
}

private final class Fixture {
    let directory: URL
    let configuration: LongFormAssemblyConfiguration

    init(
        blockFrames: Int = 256,
        maximumTrimMillisecondsPerEdge: Int = 500
    ) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-long-form-assembly-\(UUID().uuidString)", isDirectory: true)
        configuration = LongFormAssemblyConfiguration(
            blockFrames: blockFrames,
            maximumTrimMillisecondsPerEdge: maximumTrimMillisecondsPerEdge
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func makeSegment(
        index: Int,
        audibleFrames: Int,
        edgeSilence: Int,
        amplitude: Int16 = 3_000
    ) throws -> LongFormAssemblySegmentSource {
        let url = try makeAudioFile(
            name: "segment-\(index)",
            audibleFrames: audibleFrames,
            edgeSilence: edgeSilence,
            amplitude: amplitude
        )
        return LongFormAssemblySegmentSource(
            segmentID: "segment-\(index)",
            audioURL: url,
            boundary: index.isMultiple(of: 5) ? .paragraph : .safeClause,
            intendedPauseMilliseconds: 20
        )
    }

    func makeAudioFile(
        name: String,
        audibleFrames: Int,
        edgeSilence: Int,
        amplitude: Int16 = 3_000
    ) throws -> URL {
        let tone = (0..<audibleFrames).map { frame -> Int16 in
            frame.isMultiple(of: 2) ? amplitude : -amplitude
        }
        return try makeAudioFile(
            name: name,
            samples: [Int16](repeating: 0, count: edgeSilence)
                + tone
                + [Int16](repeating: 0, count: edgeSilence)
        )
    }

    func makeAudioFile(name: String, samples: [Int16]) throws -> URL {
        let url = directory.appendingPathComponent("\(name).wav")
        try AtomicPCM16WAVWriter.write(pcmSamples: samples, sampleRate: configuration.sampleRate, outputURL: url)
        return url
    }

    /// A 250 Hz tone at `amplitude`: its largest sample-to-sample step is
    /// about 0.065 of the amplitude, speech-like, never a sharp step.
    func speechLikeTone(frames: Int, amplitude: Double = 8_000) -> [Int16] {
        (0..<frames).map { frame in
            Int16((sin(Double(frame) * 2 * .pi * 250 / Double(configuration.sampleRate)) * amplitude).rounded())
        }
    }

    /// A decoder onset click: `frames` alternating samples at `amplitude`.
    func click(frames: Int, amplitude: Int16) -> [Int16] {
        (0..<frames).map { $0.isMultiple(of: 2) ? amplitude : -amplitude }
    }

    func silence(milliseconds: Int) -> [Int16] {
        [Int16](repeating: 0, count: milliseconds * configuration.sampleRate / 1_000)
    }

    func visibleFiles(named prefix: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.contains(prefix) }
            .sorted()
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}
