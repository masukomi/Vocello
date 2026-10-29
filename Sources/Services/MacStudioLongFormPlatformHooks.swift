import Foundation
import QwenVoiceCore

/// macOS adapter of `IOSLongFormPlatformHooks` (the long-form twin of
/// `MacStudioSingleTakeGenerationHooks`): the Settings variation preference,
/// the desktop waveform hash, the two-layer telemetry merge instead of the
/// devicectl diagnostics mirror, the History library event instead of the
/// iOS notification and Files export, the interface language selected in
/// Settings, and no haptics.
@MainActor
final class MacStudioLongFormPlatformHooks: IOSLongFormPlatformHooks {
    init() {}

    /// The voice name of the project started from the Studio, set by the start
    /// path before the project begins: its live and joined cards then carry
    /// the same title a single take of that voice would, so a script that runs
    /// as several takes looks like one (GitHub #117). Nil titles the cards as
    /// the batch sheet always has.
    var projectTitle: String?

    var presentation: VocelloPresentationText {
        VocelloPresentationText(localization: MacInterfaceLanguage.current)
    }

    func requestVariation() -> Qwen3SamplingVariation? {
        GenerationVariationPreference.requestValue()
    }

    func waveformSeed(for text: String) -> Int {
        VocelloStableVisualHash.int(text)
    }

    func segmentTitle(index: Int, total: Int) -> String {
        projectTitle ?? MacInterfaceText.batchSegmentTitle(String(index + 1), String(total))
    }

    var longFormModeLabel: String { MacInterfaceText.batchLongFormMode }

    var longFormProjectTitle: String { projectTitle ?? MacInterfaceText.batchLongFormProject }

    func segmentTelemetryFinalized(generationID: UUID, publishedAudioURL: URL?) {
        GenerationTelemetryMerger.scheduleMerge(generationID: generationID)
    }

    func projectAccepted(_ saved: Generation, joinedAudioPath: String) {
        GenerationLibraryEvents.shared.announceGenerationAppended(saved)
    }

    func notifySuccess() {}

    func notifyWarning() {}
}
