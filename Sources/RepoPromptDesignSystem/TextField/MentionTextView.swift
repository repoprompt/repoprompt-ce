import AppKit

// MARK: – Delegate ----------------------------------------------------------

/// Receives mention events for search, suggestion presentation and navigation.
@MainActor
package protocol MentionTextViewDelegate: AnyObject {
    func mentionStarted(at caret: NSRect)
    func mentionQueryChanged(_ query: String, parent: MentionSuggestion?)
    func mentionNavigate(_ cmd: MentionNavigationCommand)
    func mentionAccept()
    func mentionAbort()
    func tokenRemoved(_ payload: MentionTokenPayload)
}

/// Arrow / esc navigation coming from the text-view.
package enum MentionNavigationCommand { case up, down, left, right }

/// Detects mention ranges and converts accepted suggestions into attributed tokens.
@MainActor
package final class MentionTextView: NSTextView {
    // MARK: – External delegate

    package weak var mentionDelegate: MentionTextViewDelegate?

    // MARK: – Mention session state (local only)

    private var mentionStartLocation: Int?

    // Track teardown so we never "repair" a view that's leaving the hierarchy.
    private var isTearingDown: Bool = false
    private let backingLayerGuard = SynchronousBackingLayerGuard()

    override package var layer: CALayer? {
        didSet {
            backingLayerGuard.attach(to: layer)
        }
    }

    override package func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            backingLayerGuard.clear()
        } else {
            backingLayerGuard.attach(to: layer)
        }
    }

    private var isComposingText: Bool {
        hasMarkedText()
    }

    // MARK: – TextKit safety / repair --------------------------------------

    // MARK: – Teardown

    package func beginTeardown() {
        isTearingDown = true
        endMentionSession()
    }

    // MARK: – First-click always focuses the text view

    override package func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        super.mouseDown(with: event)
    }

    // MARK: – Key handling ---------------------------------------------------

    override package func keyDown(with event: NSEvent) {
        guard window != nil, !isTearingDown else { return }
        if isComposingText {
            super.keyDown(with: event)
            return
        }

        guard let chars = event.characters else {
            super.keyDown(with: event)
            return
        }

        // Detect the beginning "@"
        if chars == "@" {
            beginMentionSession()
            super.keyDown(with: event)
            let selection = clampSelectionToCurrentString()
            guard selection.length == 0,
                  let start = clampedMentionStartLocation(),
                  selection.location > start
            else {
                resetTransientEditingState()
                return
            }
            notifyCaretPosition()
            return
        }

        // If a mention session is active, refine or terminate it
        if let _ = mentionStartLocation {
            // ----------------------------------------------------------------
            // Navigation keys that should be forwarded to the delegate
            // ----------------------------------------------------------------
            switch event.keyCode {
            case 53: // esc
                mentionDelegate?.mentionAbort()
                endMentionSession()
                return
            case 125: // ↓
                mentionDelegate?.mentionNavigate(.down)
                return
            case 126: // ↑
                mentionDelegate?.mentionNavigate(.up)
                return
            case 123: // ←
                mentionDelegate?.mentionNavigate(.left)
                return
            case 124: // →
                mentionDelegate?.mentionNavigate(.right)
                return
            case 36, 76: // return / enter
                mentionDelegate?.mentionAccept()
                return
            default:
                break
            }

            // Regular character or deletion ⇒ update query
            super.keyDown(with: event)

            let selection = clampSelectionToCurrentString()
            guard selection.length == 0,
                  let start = clampedMentionStartLocation(),
                  selection.location > start
            else {
                resetTransientEditingState()
                return
            }
            mentionDelegate?.mentionQueryChanged(queryString(), parent: nil)
            return
        }

        super.keyDown(with: event)
    }

    // MARK: – Command handling ----------------------------------------------

    override package func doCommand(by selector: Selector) {
        guard window != nil, !isTearingDown else { return }
        if isComposingText {
            super.doCommand(by: selector)
            return
        }
        clampSelectionToCurrentString()
        super.doCommand(by: selector)
    }

    // MARK: – Mention lifecycle ---------------------------------------------

    private func beginMentionSession() {
        guard mentionStartLocation == nil else { return }
        let selection = currentClampedSelection()
        guard selection.location != NSNotFound else { return }
        mentionStartLocation = selection.location
    }

    package func endMentionSession() {
        mentionStartLocation = nil
        // Inform coordinator so any overlay still showing is closed.
        mentionDelegate?.mentionAbort()
    }

    package func resetTransientEditingState() {
        clampSelectionToCurrentString()
        guard mentionStartLocation != nil else { return }
        endMentionSession()
    }

    private func queryString() -> String {
        guard let start = clampedMentionStartLocation() else { return "" }
        let selection = currentClampedSelection()
        guard selection.length == 0, selection.location > start else { return "" }
        let textLength = currentStringLength()
        let queryStart = min(start + 1, textLength)
        let range = NSRange(
            location: queryStart,
            length: max(0, selection.location - queryStart)
        ).clamped(to: textLength)
        guard NSMaxRange(range) <= textLength else { return "" }
        return (string as NSString).substring(with: range)
    }

    // MARK: – Insert token ---------------------------------------------------

    // MARK: – Focus handling -------------------------------------------------

    override package func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign {
            endMentionSession()
        }
        return didResign
    }

    // MARK: – Window-lifecycle ----------------------------------------------

    /// Called whenever the text view is detached from or attached to a window.
    /// We use it to guarantee the suggestion overlays disappear when the view
    /// is removed (e.g. the parent window is closing).
    override package func viewWillMove(toWindow newWindow: NSWindow?) {
        // If we are being detached (`newWindow == nil`) close any active overlays.
        if newWindow == nil {
            beginTeardown()
        } else {
            isTearingDown = false
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Called whenever the NSView is added to or removed from a super-view
    override package func viewWillMove(toSuperview newSuperview: NSView?) {
        // If we are being removed from the view hierarchy, end any mention session
        if newSuperview == nil {
            beginTeardown()
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    // MARK: – Token-aware deletion ------------------------------------------

    override package func deleteBackward(_ sender: Any?) {
        if !deleteTokenIfNeeded(isForwardDelete: false) {
            super.deleteBackward(sender)
        }
    }

    override package func deleteForward(_ sender: Any?) {
        if !deleteTokenIfNeeded(isForwardDelete: true) {
            super.deleteForward(sender)
        }
    }

    /// Returns `true` if a mention token was found & removed.
    private func deleteTokenIfNeeded(isForwardDelete: Bool) -> Bool {
        guard
            let ts = textStorage,
            let delegate = mentionDelegate
        else { return false }

        // When there's a selection, let the normal delete behavior handle it.
        // We just need to notify about any tokens that will be removed.
        if selectedRange.length > 0 {
            notifyTokensInRange(selectedRange, delegate: delegate)
            return false // Let super handle the actual deletion
        }

        // Single-character delete: determine the character index to inspect.
        let indexToInspect: Int = isForwardDelete
            ? selectedRange.location
            : max(selectedRange.location - 1, 0)

        // Ensure index is within bounds
        guard indexToInspect < ts.length else { return false }

        var effective = NSRange(location: 0, length: 0)
        guard let payload = ts.attribute(
            .mentionToken,
            at: indexToInspect,
            effectiveRange: &effective
        ) as? MentionTokenPayload
        else { return false }

        // Remove the whole token in one shot.
        ts.replaceCharacters(in: effective, with: "")
        // Place the caret at the start of the now-deleted token.
        setSelectedRange(NSRange(location: effective.location, length: 0))

        // Notify delegate so the model can de-select.
        delegate.tokenRemoved(payload)

        // Inform AppKit that the text changed so delegates/bindings update
        didChangeText()
        return true
    }

    /// Finds all mention tokens in the given range and notifies the delegate about each.
    private func notifyTokensInRange(_ range: NSRange, delegate: MentionTextViewDelegate) {
        guard let ts = textStorage else { return }
        let clampedRange = NSIntersectionRange(range, NSRange(location: 0, length: ts.length))
        guard clampedRange.length > 0 else { return }

        ts.enumerateAttribute(.mentionToken, in: clampedRange, options: []) { value, _, _ in
            if let payload = value as? MentionTokenPayload {
                delegate.tokenRemoved(payload)
            }
        }
    }

    // MARK: – Helpers

    private func notifyCaretPosition() {
        guard !isComposingText else {
            resetTransientEditingState()
            return
        }
        let selection = clampSelectionToCurrentString()
        let caret = firstRect(
            forCharacterRange: selection,
            actualRange: nil
        )
        mentionDelegate?.mentionStarted(at: caret)
        mentionDelegate?.mentionQueryChanged("", parent: nil)
    }

    private func currentClampedSelection() -> NSRange {
        clampSelectionToCurrentString()
    }

    private func clampedMentionStartLocation() -> Int? {
        guard let start = mentionStartLocation, start != NSNotFound else { return nil }
        let textLength = currentStringLength()
        guard start >= 0, start <= textLength else { return nil }
        return start
    }
}
