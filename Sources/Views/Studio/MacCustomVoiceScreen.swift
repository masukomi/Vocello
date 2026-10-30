import AppKit
import QwenVoiceCore
import SwiftUI

/// Built-in Voice on the iOS Studio canvas (`IOSCustomVoiceView`): the
/// composer, the Voice / Delivery / Language chips (menus on the desktop),
/// the readiness line and the dock with the line-by-line toggle and
/// Generate CTA, the generating bar or the player card. Generation runs on
/// the shared pipeline: the screen builds the request with
/// `MacStudioGenerationRequestFactory` and hands the immutable plan to
/// `MacStudioGenerationActions`, which runs `IOSSingleTakeGenerationExecutor`
/// with the macOS hooks under the `StudioGenerationCoordinator` owned by
/// `MacAppModel`; the screen never holds a generation task. Generate opens the
/// batch sheet for long scripts or the line-by-line override. Every `customVoice_*`,
/// `textInput_*` and `delivery_*` identifier is the lane contract.
struct MacCustomVoiceScreen: View {
    @EnvironmentObject private var ttsEngineStore: TTSEngineStore
    @Environment(AudioPlayerViewModel.self) private var audioPlayer
    @Environment(ModelManagerViewModel.self) private var modelManager
    @Environment(MacAppModel.self) private var appModel

    @Binding var draft: CustomVoiceDraft

    @State private var lineByLine = false
    @State private var detectedPromptLanguage: Qwen3SupportedLanguage = .auto
    @State private var presentedSheet: CustomVoicePresentedSheet?
    /// Retry's discard of the retained project is under way; a second click waits.
    @State private var isDiscardingRetainedProject = false
    private var promptContentLanguage: Qwen3SupportedLanguage {
        StudioPromptContent.language(
            selected: draft.selectedLanguage,
            detected: detectedPromptLanguage,
            interfaceLanguage: MacInterfaceLanguage.current.language ?? "en"
        )
    }

    private let tint = MacTheme.Brand.modeCustom

    private var coordinator: StudioGenerationCoordinator { appModel.customCoordinator }

    // MARK: - Derived state

    private var activeModel: TTSModel? {
        modelManager.generationActiveVariant(for: .custom)
    }

    private var isModelAvailable: Bool {
        guard let activeModel else { return false }
        return modelManager.isAvailable(activeModel)
    }

    private var modelDisplayName: String {
        activeModel.map { modelManager.generationVariantDisplayName(for: $0) } ?? MacInterfaceText.workflowNoModel
    }

    private var supportsDeliveryControl: Bool {
        activeModel?.supportsInstructionControl ?? false
    }

    private var speakerDisplayName: String {
        TTSModel.speakerDescriptor(id: draft.selectedSpeaker)?.displayName ?? draft.selectedSpeaker.capitalized
    }

    private var speakerNativeLanguage: Qwen3SupportedLanguage {
        TTSModel.qwenLanguage(forSpeaker: draft.selectedSpeaker)
    }

    private var effectiveLanguage: Qwen3SupportedLanguage {
        LanguageSelectionPresentation.effective(selected: draft.selectedLanguage, detected: detectedPromptLanguage)
    }

    private var languageHintMessage: String? {
        // Judge the effective language (the detected one while the selector
        // follows Auto) so the native-speaker hint fires before any manual pick.
        guard effectiveLanguage != .auto, effectiveLanguage != speakerNativeLanguage else { return nil }
        return MacInterfaceText.customSpeakerNativeLanguageHint(
            speakerDisplayName,
            MacInterfaceText.languageName(speakerNativeLanguage),
            MacInterfaceText.languageName(effectiveLanguage)
        )
    }

    private var isGenerationActive: Bool {
        coordinator.isGenerating || ttsEngineStore.hasActiveGeneration
    }

    private var studioGenState: MacStudioGenState {
        if coordinator.isGenerating {
            // The live card appears once the shared player is actually
            // streaming audible audio; the compact bar covers prepare/buffering.
            if audioPlayer.isLiveStream,
               audioPlayer.activeGeneratePreviewVisibilityState == .ready,
               let live = coordinator.liveItem {
                return .live(live)
            }
            return .generating
        }
        if let output = coordinator.lastCompletedOutput { return .complete(output) }
        return .idle
    }

    private var readinessPresentation: CustomVoiceReadinessPresentation {
        CustomVoiceReadinessPresentation.resolve(
            snapshot: ttsEngineStore.snapshot,
            activeModelID: activeModel?.id,
            isModelAvailable: isModelAvailable,
            hasText: draft.hasText,
            isGenerating: isGenerationActive,
            modelDisplayName: modelDisplayName
        )
    }

    private var canGenerate: Bool {
        GenerationEnginePresentation.allowsGenerationStart(
            snapshot: ttsEngineStore.snapshot,
            activeModelID: activeModel?.id,
            isModelAvailable: isModelAvailable,
            hasScriptContent: draft.hasText,
            isUserGenerating: coordinator.isGenerating,
            hasActiveGeneration: ttsEngineStore.hasActiveGeneration
        )
    }

    private var canRunBatch: Bool {
        ttsEngineStore.isReady && isModelAvailable && !ttsEngineStore.hasActiveGeneration
    }

    /// The phone's meta line names the mode and nothing else; the package is
    /// the toolbar's Speed/Quality switch, and the readiness caption follows.
    private var modeMetaLabel: String {
        MacInterfaceText.modeName(.custom)
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MacStudioCanvas(
                mode: .custom,
                accessibilityPrefix: "customVoice",
                script: $draft.text,
                placeholder: MacInterfaceText.textInputPlaceholder,
                modeMetaLabel: modeMetaLabel,
                readiness: MacStudioReadinessState(
                    isReady: readinessPresentation.isReady,
                    title: readinessPresentation.title,
                    detail: readinessPresentation.detail,
                    accessibilityIdentifier: "customVoice_readiness"
                ),
                tint: tint,
                genState: studioGenState,
                errorMessage: coordinator.errorMessage,
                canGenerate: canGenerate,
                canRunBatch: canRunBatch,
                lineByLine: $lineByLine,
                modelInstalled: isModelAvailable,
                setupChips: { setupChips },
                footer: { chipFooter },
                onGenerate: generate,
                onCancel: cancelGeneration,
                onInstallModel: openSettingsForModel,
                onPlayerDismiss: { coordinator.dismissInlinePlayer() },
                onOpenLongFormSheet: openLongFormSheet,
                onRetry: retryAction,
                onEditSegments: editSegmentsAction
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // A container, so the screen identifier stays on the screen and does not
        // replace its descendants' own identifiers (the player card names its take).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen_customVoice")
        .onAppear {
            reconcileGenerationVariantSelection()
        }
        .task(id: draft.text) {
            // Debounced: the detector loads a language recognizer per call, so it
            // never runs per keystroke, and it reads off the main actor (MAC-22).
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            let detected = await MacPromptLanguageDetection.detect(draft.text)
            guard !Task.isCancelled else { return }
            if detected != detectedPromptLanguage {
                detectedPromptLanguage = detected
            }
        }
        // Availability, not download progress: `statuses` changes ten times a
        // second during a download and re-rendered the screen each time (MAC-22).
        .onChange(of: modelManager.modelInfoByID) { _, _ in reconcileGenerationVariantSelection() }
        .onChange(of: modelManager.activeVariantRevision) { _, _ in reconcileGenerationVariantSelection() }
        .sheet(item: $presentedSheet) { presentedSheet in
            switch presentedSheet {
            case .batch(let configuration):
                MacBatchGenerationSheet(configuration: configuration)
                .environmentObject(ttsEngineStore)
                .environment(audioPlayer)
            }
        }
    }


    // MARK: - Chips

    @ViewBuilder
    private var setupChips: some View {
        MacStudioChipContainer(accessibilityIdentifier: "customVoice_voiceSetup") { speakerChip }
        if supportsDeliveryControl {
            MacStudioChipContainer(accessibilityIdentifier: "customVoice_toneSpeed") {
                MacStudioDeliveryChip(
                    delivery: $draft.delivery,
                    tint: tint,
                    contentLanguage: promptContentLanguage
                )
            }
        }
        MacStudioChipContainer(accessibilityIdentifier: "customVoice_languageSetup") {
            MacStudioLanguageChip(
                selectedLanguage: $draft.selectedLanguage,
                detectedLanguage: detectedPromptLanguage,
                tint: tint,
                accessibilityIdentifier: "customVoice_languagePicker"
            )
        }
        MacSeedPinChip(pinnedSeed: $draft.pinnedSeed, tint: tint)
    }

    private var recommendedSpeakers: [String] {
        guard detectedPromptLanguage != .auto else { return [] }
        return TTSModel.allSpeakers.filter { TTSModel.qwenLanguage(forSpeaker: $0) == detectedPromptLanguage }
    }

    private var speakerChip: some View {
        MacStudioSetupChip(
            eyebrow: MacInterfaceText.customSpeaker,
            value: speakerDisplayName,
            leadingSymbol: "person.wave.2.fill",
            tint: tint,
            accessibilityIdentifier: "customVoice_speakerPicker",
            accessibilityValue: TTSModel.speakerPickerLabel(for: draft.selectedSpeaker)
        ) {
            if !recommendedSpeakers.isEmpty {
                Section(MacInterfaceText.recommendedForScript) {
                    ForEach(recommendedSpeakers, id: \.self) { speaker in
                        speakerRow(speaker)
                    }
                }
                Section(MacInterfaceText.customAllSpeakers) {
                    ForEach(TTSModel.allSpeakers.filter { !recommendedSpeakers.contains($0) }, id: \.self) { speaker in
                        speakerRow(speaker)
                    }
                }
            } else {
                ForEach(TTSModel.allSpeakers, id: \.self) { speaker in
                    speakerRow(speaker)
                }
            }
        }
    }

    /// One checkable menu row; macOS renders Menu `Toggle`s as checkmarked
    /// items and the setter only ever selects.
    private func speakerRow(_ speaker: String) -> some View {
        Toggle(
            TTSModel.speakerPickerLabel(for: speaker),
            isOn: Binding(
                get: { draft.selectedSpeaker == speaker },
                set: { _ in draft.selectedSpeaker = speaker }
            )
        )
    }

    // MARK: - Footer rows under the chips

    @ViewBuilder
    private var chipFooter: some View {
        if supportsDeliveryControl {
            MacStudioDeliveryFooter(
                delivery: $draft.delivery,
                tint: tint,
                contentLanguage: promptContentLanguage
            )
        } else {
            Label(MacInterfaceText.customDeliveryUnsupported, systemImage: "slider.horizontal.3")
                .macType(.caption)
                .foregroundStyle(MacTheme.Text.secondary)
                .accessibilityIdentifier("customVoice_deliveryUnsupported")
        }
        if let languageHintMessage {
            Label(languageHintMessage, systemImage: "globe")
                .macType(.caption)
                .foregroundStyle(MacTheme.Text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("customVoice_languageHint")
        }
    }

    // MARK: - Actions

    private func reconcileGenerationVariantSelection() {
        modelManager.reconcileGenerationVariantSelectionIfNeeded(for: .custom)
    }

    private func openSettingsForModel() {
        appModel.pendingHighlightedMode = .custom
        appModel.selectedItem = .settings
    }

    private func cancelGeneration() {
        MacStudioGenerationActions.cancelStudioGeneration(
            mode: .custom,
            appModel: appModel,
            ttsEngine: ttsEngineStore,
            audioPlayer: audioPlayer
        )
    }

    /// The long-form indicator's action: the script as a project in the batch
    /// sheet, for its segment review, Resume and per-segment Regenerate.
    private func openLongFormSheet() {
        guard !coordinator.isGenerating, let model = activeModel else { return }
        presentedSheet = .batch(.custom(draft: draft, model: model, initialText: draft.text, initialSegmentationMode: .longForm))
    }

    /// The retained long-form project when the dock shows it (its joined clip
    /// as the completed output, or its failure as the error): the one Retry
    /// discards and Edit opens. A later single take hides it.
    private var shownRetainedProject: RetainedLongFormProject? {
        guard appModel.longForm.lastMode == .custom, let retained = appModel.longForm.retainedProject,
              retained.isShown(
                  completedAudioPath: coordinator.lastCompletedOutput?.audioURL.path,
                  errorMessage: coordinator.errorMessage
              )
        else { return nil }
        return retained
    }

    /// The card's and the error bar's Edit: the shown project in the sheet,
    /// with per-segment Regenerate.
    private var editSegmentsAction: (() -> Void)? {
        guard shownRetainedProject != nil, appModel.longForm.canRegenerateSegments, let model = activeModel else { return nil }
        return {
            presentedSheet = .batch(.custom(draft: draft, model: model, initialText: "", initialSegmentationMode: .longForm))
        }
    }

    /// Retry on the shown project: its files and rows go before the script
    /// runs again (GitHub #117); on any other output Retry is Generate.
    private var retryAction: (() -> Void)? {
        guard shownRetainedProject != nil else { return nil }
        return { retryGeneration() }
    }

    private func retryGeneration() {
        guard canGenerate, !isDiscardingRetainedProject else { return }
        isDiscardingRetainedProject = true
        let shownAudioPath = coordinator.lastCompletedOutput?.audioURL.path
        let shownError = coordinator.errorMessage
        Task { @MainActor in
            let discarded = await MacStudioGenerationActions.discardRetainedLongFormProject(
                mode: .custom, appModel: appModel, shownCompletedAudioPath: shownAudioPath, shownErrorMessage: shownError
            )
            isDiscardingRetainedProject = false
            if discarded {
                generate()
            } else {
                coordinator.rejectStart(MacInterfaceText.historyDeleteError)
            }
        }
    }

    private func generate() {
        guard draft.hasText, ttsEngineStore.isReady, !ttsEngineStore.hasActiveGeneration else { return }
        guard !coordinator.isGenerating else { return }
        guard let model = activeModel else { return }
        guard isModelAvailable else {
            coordinator.rejectStart(modelManager.recoveryDetail(for: model))
            return
        }
        if let batchMode = LongTextGenerationRouter.batchMode(for: draft.text, lineByLine: lineByLine) {
            let configuration = MacBatchSheetConfiguration.custom(
                draft: draft, model: model, initialText: draft.text, initialSegmentationMode: batchMode
            )
            // A long-form script runs from the Studio like a single take; only
            // a line-by-line batch opens the sheet.
            if batchMode == .longForm {
                MacStudioGenerationActions.startLongFormProject(
                    script: draft.text,
                    configuration: configuration,
                    model: model,
                    displayVoiceName: speakerDisplayName,
                    appModel: appModel,
                    coordinator: coordinator,
                    ttsEngine: ttsEngineStore,
                    audioPlayer: audioPlayer
                )
            } else {
                presentedSheet = .batch(configuration)
            }
            return
        }

        let text = draft.text
        let speaker = draft.selectedSpeaker
        let request = MacStudioGenerationRequestFactory.customVoice(
            modelID: model.id,
            text: text,
            outputPath: makeOutputPath(subfolder: model.outputSubfolder),
            language: draft.selectedLanguage,
            speakerID: speaker,
            deliveryStyle: model.supportsInstructionControl ? draft.emotion : nil,
            deliveryInstructionCellID: draft.resolvedDeliveryProfile.instructionCellID,
            seed: draft.pinnedSeed,
            variation: GenerationVariationPreference.requestValue()
        )
        let plan: IOSSingleTakeGenerationPlan
        do {
            plan = try IOSSingleTakeGenerationPlan(
                request: request,
                modelTier: model.tier,
                historyVoice: speaker,
                historyEmotion: model.supportsInstructionControl ? draft.emotion : nil,
                displayVoiceName: speakerDisplayName,
                modeLabel: MacInterfaceText.modeName(.custom),
                // Same seed for the live and final card so the decorative waveform keeps its shape.
                waveformSeed: VocelloStableVisualHash.int(text),
                persistenceCaller: "MacCustomVoiceScreen"
            )
        } catch {
            coordinator.rejectStart(MacInterfaceText.generationFailureMessage(error))
            return
        }
        MacStudioGenerationActions.startSingleTake(
            plan,
            coordinator: coordinator,
            ttsEngine: ttsEngineStore,
            audioPlayer: audioPlayer
        )
    }
}

/// Readiness copy of the Built-in Voice screen, resolved from the engine
/// snapshot, the active package and the draft (unchanged from the legacy screen).
struct CustomVoiceReadinessPresentation: Equatable {
    let isReady: Bool
    let title: String
    let detail: String
    let trailingText: String?
    let isBusy: Bool

    static func resolve(
        snapshot: TTSEngineSnapshot,
        activeModelID: String?,
        isModelAvailable: Bool,
        hasText: Bool,
        isGenerating: Bool,
        modelDisplayName: String
    ) -> CustomVoiceReadinessPresentation {
        if isGenerating {
            return CustomVoiceReadinessPresentation(
                isReady: false,
                title: MacInterfaceText.customGeneratingFinalAudio,
                detail: MacInterfaceText.customGeneratingFinalAudioDetail,
                trailingText: MacInterfaceText.statusGenerating,
                isBusy: true
            )
        }

        guard snapshot.isReady else {
            return CustomVoiceReadinessPresentation(
                isReady: false,
                title: MacInterfaceText.readinessEngineStarting,
                detail: MacInterfaceText.readinessEngineStartingDetail,
                trailingText: nil,
                isBusy: snapshot.loadState == .starting
            )
        }

        guard isModelAvailable else {
            return CustomVoiceReadinessPresentation(
                isReady: false,
                title: MacInterfaceText.readinessInstallActiveModel,
                detail: MacInterfaceText.readinessInstallActiveModelDetail(modelDisplayName),
                trailingText: nil,
                isBusy: false
            )
        }

        guard hasText else {
            return CustomVoiceReadinessPresentation(
                isReady: false,
                title: MacInterfaceText.readinessAddScript,
                detail: MacInterfaceText.customAddScriptDetail,
                trailingText: nil,
                isBusy: false
            )
        }

        switch GenerationEnginePresentation.modelWarmPath(snapshot: snapshot, activeModelID: activeModelID) {
        case .modelReady:
            return CustomVoiceReadinessPresentation(
                isReady: true,
                title: MacInterfaceText.readinessReadyToGenerate,
                detail: MacInterfaceText.customReadyDetail,
                trailingText: MacInterfaceText.statusReady,
                isBusy: false
            )
        case .modelCold:
            return CustomVoiceReadinessPresentation(
                isReady: true,
                title: MacInterfaceText.readinessReadyToGenerate,
                detail: GenerationEnginePresentation.coldStartDetail(),
                trailingText: MacInterfaceText.statusReady,
                isBusy: false
            )
        case .modelWarming, .modelActivePrep:
            return CustomVoiceReadinessPresentation(
                isReady: true,
                title: MacInterfaceText.customPreparing,
                detail: MacInterfaceText.customPreparingDetail,
                trailingText: MacInterfaceText.statusPreparing,
                isBusy: true
            )
        case .engineBusy:
            return CustomVoiceReadinessPresentation(
                isReady: false,
                title: MacInterfaceText.customEngineBusy,
                detail: MacInterfaceText.customEngineBusyDetail,
                trailingText: nil,
                isBusy: true
            )
        case .modelMismatch:
            return CustomVoiceReadinessPresentation(
                isReady: true,
                title: MacInterfaceText.readinessReadyToGenerate,
                detail: MacInterfaceText.customModelMismatchDetail,
                trailingText: MacInterfaceText.statusReady,
                isBusy: false
            )
        case .failed(let message):
            return CustomVoiceReadinessPresentation(
                isReady: false,
                title: MacInterfaceText.customEngineNeedsAttention,
                detail: message,
                trailingText: nil,
                isBusy: false
            )
        case .engineUnavailable:
            return CustomVoiceReadinessPresentation(
                isReady: false,
                title: MacInterfaceText.readinessEngineStarting,
                detail: MacInterfaceText.readinessEngineStartingDetail,
                trailingText: nil,
                isBusy: snapshot.loadState == .starting
            )
        }
    }
}
