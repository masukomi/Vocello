import Foundation
import QwenVoiceCore
import OSLog

/// The shared start and cancel path of the Studio screens (the iOS
/// `IOSStudioGenerationActions` without haptics), bound to the engine store on
/// `MacStudioSingleTakeRunner`. A screen validates its draft, builds the
/// immutable plan and calls `startSingleTake`; the runner owns the task and the
/// mode's `StudioGenerationCoordinator` retains it, so no view starts or holds
/// a generation task. Cancellation stops audible preview at once, keeps the
/// coordinator nonterminal until the engine-owned cancellation barrier confirms
/// that MLX compute has exited, and the attempt token keeps an older barrier
/// from clearing a later generation.
@MainActor
enum MacStudioGenerationActions {
    /// Starts one take through the shared executor with the macOS hooks.
    /// `clonePriming` primes the clone reference on demand when the screen's
    /// proactive priming has not prepared it; `onCompleted` runs only for a
    /// take the coordinator accepted. Returns `false` when the coordinator
    /// refuses the start.
    @discardableResult
    static func startSingleTake(
        _ plan: IOSSingleTakeGenerationPlan,
        coordinator: StudioGenerationCoordinator,
        ttsEngine: TTSEngineStore,
        audioPlayer: AudioPlayerViewModel,
        clonePriming: MacStudioClonePriming? = nil,
        onCompleted: @escaping @MainActor @Sendable (GenerationResult) -> Void = { _ in }
    ) -> Bool {
        MacStudioSingleTakeRunner.start(
            plan: plan,
            estimatedAudioDuration: LivePreviewEstimate(text: plan.request.text)?.estimatedAudioDuration ?? 0,
            coordinator: coordinator,
            hooks: MacStudioSingleTakeGenerationHooks(engine: ttsEngine, audioPlayer: audioPlayer),
            prepare: {
                if let clonePriming {
                    await Self.primeCloneReferenceIfNeeded(clonePriming, ttsEngine: ttsEngine)
                }
            },
            onCompleted: onCompleted
        )
    }

    static func cancelGeneration(
        coordinator: StudioGenerationCoordinator,
        ttsEngine: TTSEngineStore,
        audioPlayer: AudioPlayerViewModel
    ) {
        MacStudioSingleTakeRunner.cancel(
            coordinator: coordinator,
            stopLivePreview: { audioPlayer.abortLivePreviewIfNeeded() },
            barrier: { try await ttsEngine.cancelActiveGeneration() }
        )
    }

    /// Starts a script that needs several takes (over the single-take budget,
    /// or with a `<2s>` pause marker) as a long-form project from the Studio
    /// itself, under the mode's coordinator like a single take: the dock shows
    /// the live card while the takes stream, then the joined clip, and History
    /// gets one project row (GitHub #117). Retry generates the whole script
    /// again; the batch sheet, opened from the Long-form indicator above the
    /// script, keeps the project's segment review, Resume and per-segment
    /// Regenerate. `configuration` is the sheet's own conditioning for the
    /// mode, so the two paths cannot drift. Returns `false` when the start was
    /// refused, with the reason on the coordinator.
    @discardableResult
    static func startLongFormProject(
        script: String,
        configuration: MacBatchSheetConfiguration,
        model: TTSModel,
        displayVoiceName: String,
        appModel: MacAppModel,
        coordinator: StudioGenerationCoordinator,
        ttsEngine: TTSEngineStore,
        audioPlayer: AudioPlayerViewModel
    ) -> Bool {
        guard !appModel.longForm.isProcessing, !appModel.lineBatch.isProcessing else {
            coordinator.rejectStart(MacInterfaceText.batchBusy)
            return false
        }
        let plan: LongFormPlan
        do {
            plan = try IOSLongFormCoordinator.plan(originalText: script, baseSeed: configuration.pinnedSeed)
        } catch {
            coordinator.rejectStart(MacInterfaceText.batchPlanningFailed(error.localizedDescription))
            return false
        }
        guard !plan.segments.isEmpty else { return false }
        guard plan.segments.count <= IOSLongFormCoordinator.maxSegments else {
            coordinator.rejectStart(
                MacInterfaceText.batchTooLarge(String(plan.segments.count), String(IOSLongFormCoordinator.maxSegments))
            )
            return false
        }
        appModel.longFormHooks.projectTitle = displayVoiceName
        appModel.longForm.start(
            request: IOSLongFormProjectRequest(
                mode: configuration.mode,
                model: model,
                plan: plan,
                voice: configuration.voice,
                emotion: configuration.emotion,
                deliveryInstructionCellID: configuration.deliveryInstructionCellID,
                languageHint: configuration.language.rawValue,
                voiceDescription: configuration.voiceDescription,
                refAudio: configuration.refAudio,
                refText: configuration.refText,
                preparedVoiceID: configuration.preparedVoiceID
            ),
            ttsEngine: ttsEngine,
            audioPlayer: audioPlayer,
            studioCoordinator: coordinator
        )
        // The coordinator refuses silently when the engine is busy or the
        // attempt authority declines; the sheet reads the same state.
        guard appModel.longForm.isProcessing, appModel.longForm.lastMode == configuration.mode else {
            coordinator.rejectStart(MacInterfaceText.batchBusy)
            return false
        }
        return true
    }

    /// The Studio's Retry (GitHub #117): the retained long-form project of
    /// `mode`, the one the dock shows, goes before the script runs again, so
    /// the outputs folder holds no run the listener gave up on. Its History
    /// rows go through the single-row delete (which removes each take and the
    /// joined clip when nothing else uses them, and keeps a removal it could
    /// not make for recovery, as History's own delete does), takes before the
    /// joined row, then its manifest (`LongFormRetainedProjectDiscard`).
    /// Returns false when the project could not be discarded, in whole or in
    /// part: its rows then stay in History and the coordinator keeps it; a
    /// caller does not generate over it. True when nothing was retained.
    static func discardRetainedLongFormProject(
        mode: GenerationMode,
        appModel: MacAppModel,
        shownCompletedAudioPath: String?,
        shownErrorMessage: String?
    ) async -> Bool {
        guard appModel.longForm.lastMode == mode, let retained = appModel.longForm.retainedProject,
              retained.isShown(completedAudioPath: shownCompletedAudioPath, errorMessage: shownErrorMessage)
        else { return true }
        let projectID = retained.historyProjectID
        let rows: [Generation]
        do {
            rows = try await Task.detached(priority: .userInitiated) { @concurrent () async throws -> [Generation] in
                try DatabaseService.shared.fetchGenerations(longFormProjectID: projectID)
            }.value
        } catch {
            return false
        }
        let localization = MacInterfaceLanguage.current
        let discarded = await LongFormRetainedProjectDiscard.run(
            rows: rows,
            manifestURL: retained.manifestURL,
            deleteRow: { row in
                switch await GenerationHistoryRecovery.deleteSingle(
                    recordID: row.id, audioPath: row.audioPath, localization: localization
                ) {
                case .deleted:
                    return .deleted
                case .audioCleanupFailure:
                    _ = await GenerationHistoryRecovery.retainAudioRemoval(row.audioPath)
                    return .audioKept
                case .databaseFailure, .removalUnrecorded:
                    return .failed
                }
            },
            removeManifest: { try FileManager.default.removeItem(at: $0) }
        )
        // Rows may have gone before a failure; History shows what is left.
        GenerationLibraryEvents.shared.announceGenerationsRemoved()
        guard discarded else { return false }
        appModel.longForm.releaseRetainedProject()
        return true
    }

    /// The Studio's Cancel for `mode`: the long-form project running from the
    /// Studio cancels through its own coordinator (as its sheet's Cancel does),
    /// anything else through the single-take runner.
    static func cancelStudioGeneration(
        mode: GenerationMode,
        appModel: MacAppModel,
        ttsEngine: TTSEngineStore,
        audioPlayer: AudioPlayerViewModel
    ) {
        let coordinator = appModel.coordinator(for: mode)
        if appModel.longForm.isProcessing, appModel.longForm.lastMode == mode {
            appModel.longForm.cancel(ttsEngine: ttsEngine, audioPlayer: audioPlayer, studioCoordinator: coordinator)
            return
        }
        cancelGeneration(coordinator: coordinator, ttsEngine: ttsEngine, audioPlayer: audioPlayer)
    }

    /// Stop (⌘.) while a take runs (MAC-23): the line batch and the long-form
    /// project cancel through their own runners, as their sheet's Cancel does,
    /// and a single take through its mode's coordinator, as the Studio's Cancel
    /// does. Returns whether anything was running.
    @discardableResult
    static func cancelActiveGeneration(
        appModel: MacAppModel,
        ttsEngine: TTSEngineStore,
        audioPlayer: AudioPlayerViewModel
    ) -> Bool {
        if appModel.lineBatch.isProcessing, let mode = appModel.lineBatch.lastMode {
            appModel.lineBatch.cancel(
                ttsEngine: ttsEngine,
                audioPlayer: audioPlayer,
                studioCoordinator: appModel.coordinator(for: mode)
            )
            return true
        }
        if appModel.longForm.isProcessing, let mode = appModel.longForm.lastMode {
            return appModel.longForm.cancel(
                ttsEngine: ttsEngine,
                audioPlayer: audioPlayer,
                studioCoordinator: appModel.coordinator(for: mode)
            )
        }
        var cancelled = false
        for mode in GenerationMode.allCases where appModel.coordinator(for: mode).isGenerating {
            cancelGeneration(coordinator: appModel.coordinator(for: mode), ttsEngine: ttsEngine, audioPlayer: audioPlayer)
            cancelled = true
        }
        return cancelled
    }

    private static func primeCloneReferenceIfNeeded(
        _ priming: MacStudioClonePriming,
        ttsEngine: TTSEngineStore
    ) async {
        guard !priming.isSatisfied(by: ttsEngine.clonePreparationState) else { return }
        do {
            try await ttsEngine.ensureCloneReferencePrimed(modelID: priming.modelID, reference: priming.reference)
        } catch {
            if DebugMode.isEnabled {
                let summary = DiagnosticPrivacy.summary(of: error).description
                MacStudioGenerationActionsLog.logger.error(
                    "[Performance][MacStudioGenerationActions] clone priming degraded: \(summary, privacy: .public)"
                )
            }
        }
    }
}

/// Unified-log channel for this file (DW-03: no console `print`). Only the
/// typed error summary is public.
private enum MacStudioGenerationActionsLog {
    static let logger = Logger(subsystem: "com.qwenvoice.app", category: "performance")
}
