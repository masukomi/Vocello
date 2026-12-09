import QwenVoiceCore
import SwiftUI

/// The Pronunciations destination: one editor of `word -> replacement` lines
/// the engine store applies to every script on its way to the model
/// (`PronunciationCorrections`, installed by `MacEngineBootstrap`). The text
/// is the stored preference itself, so an edit is saved as it is typed and
/// applies to the next take.
///
/// The screen does not scroll: the header and the hint keep their height and
/// the editor takes what is left of the window, scrolling its own text. The
/// copy therefore wraps without `fixedSize(vertical:)`. Outside a scroll view
/// that modifier makes the text's minimum height its height at zero width
/// (one character per line), which becomes the detail column's minimum
/// height and pushes the whole window's content past its edges.
struct MacPronunciationsScreen: View {
    @AppStorage(MacAppSettingsKeys.pronunciations, store: AppDefaults.store) private var pronunciations = ""
    @FocusState private var isEditorFocused: Bool

    private let contentMaxWidth: CGFloat = 680
    private let tint = MacTheme.tint(for: SidebarItem.pronunciations)

    var body: some View {
        VStack(alignment: .leading, spacing: MacTheme.Spacing.lg) {
            VStack(alignment: .leading, spacing: MacTheme.Spacing.sm) {
                Text(MacInterfaceText.pronunciationsTitle)
                    .macType(.screenTitle)
                    .accessibilityAddTraits(.isHeader)
                Text(MacInterfaceText.pronunciationsDetail)
                    .macType(.body)
                    .foregroundStyle(MacTheme.Text.secondary)
                    .accessibilityIdentifier("pronunciations_detail")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The copy is laid out before the editor, so it is never the
            // part that gives way in a short window.
            .layoutPriority(1)

            editor

            Text(MacInterfaceText.pronunciationsFormatHint)
                .macType(.caption)
                .foregroundStyle(MacTheme.Text.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
                .accessibilityIdentifier("pronunciations_formatHint")
        }
        .frame(maxWidth: contentMaxWidth, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.horizontal, MacTheme.Spacing.xl)
        .padding(.vertical, MacTheme.Spacing.xl)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen_pronunciations")
    }

    private var editor: some View {
        TextEditor(text: $pronunciations)
            .macType(.body)
            .scrollContentBackground(.hidden)
            .autocorrectionDisabled()
            .focused($isEditorFocused)
            .frame(maxWidth: .infinity, minHeight: 80, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if pronunciations.isEmpty {
                    Text(MacInterfaceText.pronunciationsPlaceholder)
                        .macType(.body)
                        .foregroundStyle(MacTheme.Text.tertiary)
                        // The text view's own line-fragment padding.
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(VocelloTheme.Spacing.tight)
            .modifier(MacFieldChrome(tint: tint, isFocused: isEditorFocused))
            .accessibilityLabel(MacInterfaceText.pronunciationsTitle)
            .accessibilityHint(MacInterfaceText.pronunciationsFormatHint)
            .accessibilityIdentifier("pronunciations_editor")
    }
}
