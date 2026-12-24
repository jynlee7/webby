import AppKit
import SwiftUI
import WebbyCore

/// Visible state of the dictation controls.
enum DictationUIState: Equatable, Sendable {
    case idle
    case recording
    case stopping
    case unavailable(String)
    case failed(String)
}

/// Pure presentation rules for the Cartesia dictation notice and retry actions.
enum DictationNotice {
    static let cartesiaText = "AI speech processing by Cartesia. Audio is recorded and may be shared with Cartesia."

    static func showsCartesiaNotice(isActive: Bool, usesCartesia: Bool) -> Bool {
        isActive && usesCartesia
    }

    static func showsRetryActions(canRetry: Bool, state: DictationUIState) -> Bool {
        guard canRetry else { return false }
        if case .failed = state { return true }
        return false
    }
}

/// Pure text insertion helpers for final dictation segments.
enum DictationInsertion {
    /// Appends a final segment at the current end of the text. Empty segments are
    /// ignored; meaningful whitespace and newlines are preserved exactly.
    static func append(_ segment: String, to text: String) -> String {
        guard !segment.isEmpty else { return text }
        return text + segment
    }
}

/// Bounded queue of dictation segments received during marked-text composition.
struct PendingDictationBuffer: Equatable {
    static let capacity = 2_000
    static let overflowMessage = "Dictation text was not added because the pending limit was reached."

    private(set) var segments: [String] = []
    private(set) var utf16Count = 0
    private(set) var overflowMessage: String?

    var isEmpty: Bool { segments.isEmpty }
    var didOverflow: Bool { overflowMessage != nil }

    /// Adds a segment in FIFO order. A segment that would exceed 2,000 UTF-16 units
    /// is dropped whole and records the overflow message.
    @discardableResult
    mutating func append(_ segment: String) -> Bool {
        guard !segment.isEmpty else { return true }
        let length = segment.utf16.count
        guard utf16Count + length <= Self.capacity else {
            overflowMessage = Self.overflowMessage
            return false
        }
        segments.append(segment)
        utf16Count += length
        return true
    }

    /// Removes and returns all pending segments in order.
    mutating func flush() -> String {
        let text = segments.joined()
        segments.removeAll()
        utf16Count = 0
        overflowMessage = nil
        return text
    }

    /// Drops all pending segments without inserting them.
    mutating func discard() {
        segments.removeAll()
        utf16Count = 0
        overflowMessage = nil
    }
}

/// Pure editor decisions shared by the AppKit coordinator and tests.
enum DictationEditorPolicy {
    static func shouldCancelDictation(onEscape: Bool, state: DictationUIState) -> Bool {
        guard onEscape else { return false }
        switch state {
        case .recording, .stopping:
            return true
        case .idle, .unavailable, .failed:
            return false
        }
    }

    static func shouldDeferInsertion(hasMarkedText: Bool) -> Bool {
        hasMarkedText
    }
}

@MainActor
protocol DictationTextEditing: AnyObject {
    func insertDictation(_ segment: String)
    func flushPendingDictation()
    func discardPendingDictation()
}

/// One note window's state. `text` is the draft: `NotesController` commits it to the
/// store when the autosave fires, on blur and on Done, so the content revision goes up
/// once per pause in typing rather than once per keystroke.
@MainActor @Observable
final class NoteModel {
    let id: UUID
    var text: String
    var collapsed: Bool
    var isEditable: Bool
    var themes: NoteThemes
    /// The note's saved palette slot and decoration choice.
    var appearance: NoteAppearance?
    /// Bumped to move keyboard focus into the text.
    var focusRequest = 0
    /// Where the note can stick in the current context ("This page", each parent path,
    /// "Whole site", "This app"), and the choice its anchor matches.
    var scopes: [NoteScope] = []
    var selectedScope: Int?
    /// Re-attached after a Chrome restart by its page address and not yet confirmed.
    var restored = false
    /// Whether the Dictate control is offered. False until dictation is wired in.
    var dictationAvailable = false
    var dictationState: DictationUIState = .idle
    /// Visible feedback for unavailable, failed and pending-limit states.
    var dictationStatusMessage: String?
    /// True while the active dictation session sends audio to Cartesia.
    var dictationShowsCartesiaNotice = false
    /// True when a failed Cartesia session still has audio to retry on-device.
    var dictationCanRetry = false

    /// The active editor receives final dictation segments through its normal
    /// NSTextView change path; without one, the draft is appended directly.
    @ObservationIgnored weak var dictationEditor: (any DictationTextEditing)?

    @ObservationIgnored var onTextChange: @MainActor () -> Void = {}
    @ObservationIgnored var onToggleCollapsed: @MainActor () -> Void = {}
    @ObservationIgnored var onHide: @MainActor () -> Void = {}
    @ObservationIgnored var onTrash: @MainActor () -> Void = {}
    @ObservationIgnored var onDone: @MainActor () -> Void = {}
    @ObservationIgnored var onSelectPalette: @MainActor (Int?) -> Void = { _ in }
    @ObservationIgnored var onSetDecorationHidden: @MainActor (Bool) -> Void = { _ in }
    @ObservationIgnored var onResizeEnded: @MainActor () -> Void = {}
    @ObservationIgnored var onScope: @MainActor (NoteScope.Choice) -> Void = { _ in }
    @ObservationIgnored var onKeepRestored: @MainActor () -> Void = {}
    @ObservationIgnored var onMoveToClosedTabs: @MainActor () -> Void = {}
    @ObservationIgnored var startDictation: @MainActor () -> Void = {}
    @ObservationIgnored var stopDictation: @MainActor () -> Void = {}
    @ObservationIgnored var cancelDictation: @MainActor () -> Void = {}
    @ObservationIgnored var typeInstead: @MainActor () -> Void = {}
    @ObservationIgnored var retryDictation: @MainActor () -> Void = {}
    @ObservationIgnored var dismissRetry: @MainActor () -> Void = {}

    init(id: UUID, text: String, collapsed: Bool, isEditable: Bool, themes: NoteThemes) {
        self.id = id
        self.text = text
        self.collapsed = collapsed
        self.isEditable = isEditable
        self.themes = themes
    }

    /// Replaces the draft without reporting an edit, so a Library write can sync an
    /// open overlay without scheduling another commit or changing the revision again.
    func setTextSilently(_ text: String) {
        guard self.text != text else { return }
        self.text = text
    }

    var isDictationActive: Bool {
        switch dictationState {
        case .recording, .stopping:
            return true
        case .idle, .unavailable, .failed:
            return false
        }
    }

    /// Delivers a final speech segment. The visible editor defers it during marked
    /// text, then inserts it through the normal editing path so autosave, Library
    /// sync and undo all run.
    func insertDictation(_ segment: String) {
        guard !segment.isEmpty else { return }
        if let dictationEditor {
            dictationEditor.insertDictation(segment)
        } else {
            text = DictationInsertion.append(segment, to: text)
            onTextChange()
        }
    }

    /// Stops dictation after flushing any deferred segments through the editor.
    func stopDictationSession() {
        dictationEditor?.flushPendingDictation()
        stopDictation()
    }

    /// Cancels dictation and discards any deferred segments.
    func cancelDictationSession() {
        dictationEditor?.discardPendingDictation()
        cancelDictation()
    }

    var title: String {
        Note.summaryLine(of: text) ?? "Empty note"
    }

    /// Re-attaches the note to another scope. Choosing the current one changes nothing,
    /// so a page anchor stored without a query is never rewritten by accident.
    func chooseScope(at index: Int) {
        guard index != selectedScope, scopes.indices.contains(index) else { return }
        onScope(scopes[index].choice)
    }
}

/// Injects the theme for the panel's current appearance, so every view below reads
/// `webbyTheme` and none hard-codes styling.
struct NoteRootView: View {
    let model: NoteModel
    let assets: SkinAssetCache

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = model.themes.theme(for: scheme)
        ZStack {
            DecorationView(decoration: theme.decoration)
            NoteView(model: model)
                .padding(Geometry.decorationMargin)
        }
        .environment(\.webbyTheme, theme)
        .environment(\.skinAssetCache, assets)
    }
}

struct NoteView: View {
    /// Room for the note's controls. Skins without a header (height 0, as in
    /// `webby.clear`) still need a row for collapse, ⋯ and close.
    static let minimumControlRowHeight = 28.0

    /// The smallest panel: the minimum note plus the decoration margin on every side.
    static let minimumPanelSize = CGSize(
        width: OverlayPlanner.minimumNoteSize.width + 2 * Geometry.decorationMargin,
        height: OverlayPlanner.minimumNoteSize.height + 2 * Geometry.decorationMargin
    )

    let model: NoteModel

    @Environment(\.webbyTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var surface: ResolvedSurface { theme.surface }

    private var palette: RGBAColor? { theme.selectedPaletteColor }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: surface.cornerRadius, style: .continuous)
    }

    private var controlRowHeight: Double {
        model.collapsed ? theme.collapsed.height : max(theme.header.height, Self.minimumControlRowHeight)
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            if !model.collapsed {
                if showsDictationControls {
                    dictationControls
                }
                content
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            ZStack {
                if let material = surface.material.visualEffectMaterial {
                    VisualEffectBackground(material: material, cornerRadius: surface.cornerRadius)
                }
                Color(surface.fill)
                // The selected slot over the surface: the pair the contrast checks measure.
                if let palette {
                    Color(palette)
                }
                if let image = surface.image {
                    SurfaceArtwork(image: image, tint: palette)
                }
                if model.collapsed {
                    Color(theme.collapsed.fill)
                }
            }
        }
        .overlay {
            if surface.border.width > 0 {
                shape.strokeBorder(Color(surface.border.color), lineWidth: surface.border.width)
            }
        }
        .clipShape(shape)
        .onHover { hovering = $0 }
    }

    private var controls: some View {
        HStack(spacing: 2) {
            NoteIconButton(
                symbol: model.collapsed ? "chevron.right" : "chevron.down",
                label: model.collapsed ? "Expand note" : "Collapse note",
                action: model.onToggleCollapsed
            )
            .disabled(!model.isEditable)

            ZStack(alignment: .leading) {
                WindowDragArea(onDoubleClick: model.isEditable ? model.onToggleCollapsed : nil)
                    .accessibilityHidden(true)
                if model.collapsed ? theme.collapsed.showsFirstLine : theme.header.showsTitle {
                    Text(model.title)
                        .font(theme.typography.swiftUIFont)
                        .foregroundStyle(Color(surface.text))
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if model.restored {
                restoredBadge
            }

            Menu {
                if model.scopes.count > 1 {
                    Menu("Stick To") {
                        ForEach(model.scopes.indices, id: \.self) { index in
                            Toggle(model.scopes[index].title, isOn: Binding(
                                get: { model.selectedScope == index },
                                set: { if $0 { model.chooseScope(at: index) } }
                            ))
                        }
                    }
                    Divider()
                }
                Button("Hide Here", action: model.onHide)
                if model.themes.paletteSlotCount > 0 || model.themes.hasDecoration {
                    Divider()
                    skinItems
                }
                Divider()
                Button("Move to Trash", action: model.onTrash)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: 22, height: 22)
            .tint(Color(theme.icons.tint))
            .foregroundStyle(Color(theme.icons.tint))
            .help("Note options")
            .accessibilityLabel("Note options")
            .disabled(!model.isEditable)

            NoteIconButton(symbol: "xmark", label: "Close note", action: model.onTrash)
                .disabled(!model.isEditable)
        }
        .padding(.horizontal, 6)
        .frame(height: controlRowHeight)
        .background {
            if surface.image != nil {
                // Titles and collapsed first lines need the same measured backing
                // as body text. Transparent header fills otherwise expose artwork.
                Color(theme.textBacking(page: scheme == .dark ? .dark : .light))
                    .allowsHitTesting(false)
            } else {
                model.collapsed ? Color.clear : Color(theme.header.fill)
            }
        }
    }

    private var showsDictationControls: Bool {
        guard model.isEditable else { return false }
        switch model.dictationState {
        case .idle:
            return model.dictationAvailable || model.dictationStatusMessage != nil
        case .recording, .stopping, .unavailable, .failed:
            return true
        }
    }

    private var dictationControls: some View {
        VStack(alignment: .leading, spacing: 3) {
            if DictationNotice.showsCartesiaNotice(
                isActive: model.isDictationActive,
                usesCartesia: model.dictationShowsCartesiaNotice
            ) {
                Text(DictationNotice.cartesiaText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color(surface.text))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(DictationNotice.cartesiaText)
            }
            HStack(spacing: 4) {
                switch model.dictationState {
                case .idle:
                    if let message = model.dictationStatusMessage {
                        dictationStatusText(message)
                    }
                    if model.dictationAvailable {
                        NoteIconButton(symbol: "mic", label: "Dictate", action: model.startDictation)
                    }
                case .recording:
                    dictationStatusText("Listening…")
                    if let message = model.dictationStatusMessage {
                        dictationStatusText(message)
                    }
                    Spacer(minLength: 4)
                    NoteIconButton(symbol: "stop.fill", label: "Stop dictation", action: { model.stopDictationSession() })
                    NoteIconButton(symbol: "xmark", label: "Cancel dictation", action: { model.cancelDictationSession() })
                case .stopping:
                    dictationStatusText("Stopping…")
                    if let message = model.dictationStatusMessage {
                        dictationStatusText(message)
                    }
                    Spacer(minLength: 4)
                    NoteIconButton(symbol: "stop.fill", label: "Stop dictation", action: { model.stopDictationSession() })
                        .disabled(true)
                    NoteIconButton(symbol: "xmark", label: "Cancel dictation", action: { model.cancelDictationSession() })
                case .unavailable(let message), .failed(let message):
                    dictationStatusText(model.dictationStatusMessage ?? message)
                    Spacer(minLength: 4)
                    if DictationNotice.showsRetryActions(canRetry: model.dictationCanRetry, state: model.dictationState) {
                        Button("Retry on Device") {
                            model.retryDictation()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(theme.icons.tint))
                        .accessibilityLabel("Retry on Device")
                    }
                    Button("Type instead") {
                        model.dismissRetry()
                        model.typeInstead()
                        model.focusRequest += 1
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(theme.icons.tint))
                    .accessibilityLabel("Type instead")
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(minHeight: 24)
        .background {
            if surface.image != nil {
                Color(theme.textBacking(page: scheme == .dark ? .dark : .light))
                    .allowsHitTesting(false)
            } else {
                Color.clear
            }
        }
    }

    private func dictationStatusText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color(surface.text))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    @ViewBuilder
    private var skinItems: some View {
        let themes = model.themes
        if themes.paletteSlotCount > 0 {
            // The resolver's slot, so a saved index past the end of a shrunken palette
            // checks Color 1, which is the color it shows.
            let saved = model.appearance?.paletteIndex
            let selected = saved == nil ? nil : themes.light.selectedIndex
            Menu("Color") {
                Toggle("Skin Default", isOn: Binding(get: { saved == nil }, set: { _ in model.onSelectPalette(nil) }))
                Divider()
                ForEach(0..<themes.paletteSlotCount, id: \.self) { index in
                    Toggle("Color \(index + 1)", isOn: Binding(get: { selected == index }, set: { _ in model.onSelectPalette(index) }))
                }
            }
        }
        if themes.hasDecoration {
            Toggle("Show Decoration", isOn: Binding(
                get: { !(model.appearance?.hideDecoration ?? false) },
                set: { model.onSetDecorationHidden(!$0) }
            ))
        }
    }

    /// Decision: the header shows the note's first line, not a scope label, so the badge
    /// is its own label after the title instead of "· RESTORED" appended to a scope. It
    /// uses the moodboard's scope style (mono caps, 10.5 pt, wide tracking, the icon ink)
    /// and is a real control (design.md principle 6), with text rather than colour alone.
    /// It appears without animation (principle 4) and never covers the title or icons.
    private var restoredBadge: some View {
        Menu {
            Button("Keep on This Tab", action: model.onKeepRestored)
            Button("Move to Closed Tabs", action: model.onMoveToClosedTabs)
        } label: {
            Text("Restored")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .tracking(0.84)
                .textCase(.uppercase)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(minHeight: 22)
        .tint(Color(theme.icons.tint))
        .foregroundStyle(Color(theme.icons.tint))
        .help("Restored after Chrome restarted, matched by page address")
        .accessibilityLabel("Restored after Chrome restarted, matched by page address")
        .accessibilityHint("Keep the note on this tab, or move it to Closed Tabs.")
        .disabled(!model.isEditable)
    }

    private var content: some View {
        let padding = surface.padding
        return ZStack(alignment: .topLeading) {
            NoteTextView(
                model: model,
                text: model.text,
                isEditable: model.isEditable,
                focusRequest: model.focusRequest,
                theme: theme
            )
            if model.text.isEmpty {
                Text(model.isEditable ? "Type a note…" : "Notes are read-only")
                    .font(theme.typography.swiftUIFont)
                    .foregroundStyle(Color(surface.placeholder))
                    .padding(.leading, NoteTextView.lineFragmentPadding)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .background {
            // Artwork is never measured, so text over it sits on the opaque fill the
            // checks did measure. The artwork shows in the padding around the text.
            if surface.image != nil {
                Color(theme.textBacking(page: scheme == .dark ? .dark : .light))
                    .allowsHitTesting(false)
            }
        }
        // The control row already sits above the text, so only padding beyond it applies.
        .padding(.top, max((padding.top ?? 0) - controlRowHeight, 0))
        .padding(.leading, max((padding.left ?? 0) - NoteTextView.lineFragmentPadding, 0))
        .padding(.trailing, max((padding.right ?? 0) - NoteTextView.lineFragmentPadding, 0))
        .padding(.bottom, padding.bottom ?? 0)
        .overlay(alignment: .bottomTrailing) {
            if model.isEditable {
                ResizeGrip(minimumSize: Self.minimumPanelSize, onEnded: model.onResizeEnded)
                    .frame(width: 18, height: 18)
                    .overlay {
                        if theme.resizeHandle.visibility.isShown(hovering: hovering) {
                            GripMark()
                                .stroke(Color(theme.resizeHandle.tint), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    .accessibilityHidden(true)
            }
        }
    }
}

/// A control with a hit area of at least 20×20 pt and a spoken label.
private struct NoteIconButton: View {
    let symbol: String
    let label: String
    let action: @MainActor () -> Void

    @Environment(\.webbyTheme) private var theme

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color(theme.icons.tint))
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Three short diagonal strokes in the bottom-right corner.
private struct GripMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for inset in [4.0, 8.0, 12.0] {
            path.move(to: CGPoint(x: rect.maxX - inset, y: rect.maxY - 3))
            path.addLine(to: CGPoint(x: rect.maxX - 3, y: rect.maxY - inset))
        }
        return path
    }
}

// MARK: - AppKit pieces

/// The note's text: a plain-text `NSTextView`, because the note needs Done on ⌘Return
/// and Esc, and editing shortcuts in an app that has no active menu bar.
struct NoteTextView: NSViewRepresentable {
    static let lineFragmentPadding: CGFloat = 5

    let model: NoteModel
    let text: String
    let isEditable: Bool
    let focusRequest: Int
    let theme: ResolvedTheme

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSScrollView {
        let textView = NoteTextEditor(frame: .zero)
        textView.delegate = context.coordinator
        context.coordinator.textView = textView
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = Self.lineFragmentPadding
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel("Note text")
        Self.style(textView, theme: theme)
        context.coordinator.theme = theme
        textView.string = text
        textView.isEditable = isEditable

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: NSViewRepresentableContext<Self>) {
        guard let textView = scrollView.documentView as? NoteTextEditor else { return }
        if context.coordinator.model !== model {
            if context.coordinator.model.dictationEditor === context.coordinator {
                context.coordinator.model.dictationEditor = nil
            }
            context.coordinator.model = model
        }
        context.coordinator.textView = textView
        model.dictationEditor = context.coordinator
        if context.coordinator.theme != theme {
            context.coordinator.theme = theme
            Self.style(textView, theme: theme)
        }
        textView.onDone = { [weak model] in model?.onDone() }
        textView.onEscape = { [weak model] in
            guard let model,
                  DictationEditorPolicy.shouldCancelDictation(onEscape: true, state: model.dictationState)
            else { return false }
            model.cancelDictationSession()
            return true
        }
        textView.isEditable = isEditable
        // Never replace text mid-composition, or an input method loses its marked text.
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
        }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            Task { @MainActor in
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    private static func style(_ textView: NSTextView, theme: ResolvedTheme) {
        let font = theme.typography.nsFont
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = theme.typography.lineSpacing
        let color = NSColor(theme.surface.text)
        textView.font = font
        textView.textColor = color
        textView.insertionPointColor = NSColor(theme.surface.caret)
        textView.selectedTextAttributes = [.backgroundColor: NSColor(theme.surface.selection)]
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        // Plain text keeps one style, so restyle what is already there too.
        if let storage = textView.textStorage, storage.length > 0 {
            storage.setAttributes(textView.typingAttributes, range: NSRange(location: 0, length: storage.length))
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, DictationTextEditing {
        var model: NoteModel
        var focusRequest = 0
        var theme: ResolvedTheme?
        weak var textView: NoteTextEditor?
        private var pendingDictation = PendingDictationBuffer()

        init(model: NoteModel) {
            self.model = model
            super.init()
            model.dictationEditor = self
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            model.text = textView.string
            model.onTextChange()
            flushPendingIfCompositionEnded(in: textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            flushPendingIfCompositionEnded(in: textView)
        }

        func insertDictation(_ segment: String) {
            guard !segment.isEmpty else { return }
            guard let textView else {
                appendToModel(segment)
                return
            }
            if DictationEditorPolicy.shouldDeferInsertion(hasMarkedText: textView.hasMarkedText()) {
                pendingDictation.append(segment)
                if let message = pendingDictation.overflowMessage {
                    model.dictationStatusMessage = message
                }
                return
            }
            commitDictationText(segment, into: textView)
        }

        func flushPendingDictation() {
            guard !pendingDictation.isEmpty else { return }
            if let textView {
                flushPendingIfCompositionEnded(in: textView)
            } else {
                let overflow = pendingDictation.overflowMessage
                let text = pendingDictation.flush()
                if let overflow {
                    model.dictationStatusMessage = overflow
                }
                appendToModel(text)
            }
        }

        func discardPendingDictation() {
            pendingDictation.discard()
        }

        private func flushPendingIfCompositionEnded(in textView: NSTextView) {
            guard !pendingDictation.isEmpty, !textView.hasMarkedText() else { return }
            let overflow = pendingDictation.overflowMessage
            let text = pendingDictation.flush()
            if let overflow {
                model.dictationStatusMessage = overflow
            }
            guard !text.isEmpty else { return }
            commitDictationText(text, into: textView)
        }

        private func commitDictationText(_ segment: String, into textView: NSTextView) {
            guard !segment.isEmpty else { return }
            let end = NSRange(location: (textView.string as NSString).length, length: 0)
            // The standard editing path registers undo and posts NSTextDidChange,
            // so autosave and Library sync run as for typing. AppKit places the
            // selection after the inserted text at the end range.
            textView.insertText(segment, replacementRange: end)
            if model.text != textView.string {
                model.text = textView.string
                model.onTextChange()
            }
        }

        private func appendToModel(_ segment: String) {
            guard !segment.isEmpty else { return }
            model.text = DictationInsertion.append(segment, to: model.text)
            model.onTextChange()
        }
    }
}

final class NoteTextEditor: NSTextView {
    var onDone: (@MainActor () -> Void)?
    var onEscape: (@MainActor () -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Return and keypad Enter.
        if flags == .command, event.keyCode == 0x24 || event.keyCode == 0x4C {
            onDone?()
            return true
        }
        guard flags == .command || flags == [.command, .shift] else {
            return super.performKeyEquivalent(with: event)
        }
        switch (event.charactersIgnoringModifiers?.lowercased(), flags.contains(.shift)) {
        case ("x", false): cut(nil)
        case ("c", false): copy(nil)
        case ("v", false): paste(nil)
        case ("a", false): selectAll(nil)
        case ("z", false): undoManager?.undo()
        case ("z", true): undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    /// Esc cancels an active dictation session; otherwise it keeps the existing
    /// Done/stop-editing behavior.
    override func cancelOperation(_ sender: Any?) {
        if onEscape?() == true { return }
        onDone?()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The empty part of the header. Dragging it moves the note; a double-click collapses.
struct WindowDragArea: NSViewRepresentable {
    var onDoubleClick: (@MainActor () -> Void)?

    func makeNSView(context: NSViewRepresentableContext<Self>) -> DragView {
        let view = DragView()
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ view: DragView, context: NSViewRepresentableContext<Self>) {
        view.onDoubleClick = onDoubleClick
    }

    final class DragView: NSView {
        var onDoubleClick: (@MainActor () -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2, let onDoubleClick {
                onDoubleClick()
                return
            }
            window?.performDrag(with: event)
        }
    }
}

/// The bottom-right corner. Dragging it resizes the note with its top-left fixed.
struct ResizeGrip: NSViewRepresentable {
    let minimumSize: CGSize
    let onEnded: @MainActor () -> Void

    func makeNSView(context: NSViewRepresentableContext<Self>) -> GripView {
        let view = GripView()
        view.minimumSize = minimumSize
        view.onEnded = onEnded
        return view
    }

    func updateNSView(_ view: GripView, context: NSViewRepresentableContext<Self>) {
        view.minimumSize = minimumSize
        view.onEnded = onEnded
    }

    final class GripView: NSView {
        var minimumSize = CGSize.zero
        var onEnded: (@MainActor () -> Void)?
        private var start: (frame: NSRect, mouse: NSPoint)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            start = (window.frame, NSEvent.mouseLocation)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start, let window else { return }
            let mouse = NSEvent.mouseLocation
            let width = max(minimumSize.width, start.frame.width + mouse.x - start.mouse.x)
            let height = max(minimumSize.height, start.frame.height - (mouse.y - start.mouse.y))
            // AppKit's y axis points up, so keep the top edge where it was.
            window.setFrame(NSRect(x: start.frame.minX, y: start.frame.maxY - height, width: width, height: height),
                            display: true)
        }

        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            window?.invalidateShadow()
            onEnded?()
        }
    }
}
