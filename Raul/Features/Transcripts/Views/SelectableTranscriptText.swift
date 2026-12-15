import SwiftUI

#if canImport(UIKit)
import UIKit

/// Keeps UIKit's selection intact while playback changes the highlighted span.
struct SelectableTranscriptText: UIViewRepresentable {
    let segment: TranscriptSegment
    let active: TranscriptPlaybackTracker.Active?
    let underlineForSearch: Bool
    let onSelectionChange: (Bool) -> Void
    /// Called with the transcript time of a tapped word that has verified
    /// word timing. Untimed words, cue-level spans and taps while text is
    /// selected do nothing.
    var onWordTap: ((TimeInterval) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(onSelectionChange: onSelectionChange) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.onSelectionChange = onSelectionChange
        context.coordinator.onWordTap = onWordTap
        context.coordinator.segment = segment
        guard view.selectedRange.length == 0 else { return }
        let font = UIFont.preferredFont(forTextStyle: .body)
        let value = NSMutableAttributedString(string: segment.text, attributes: [.font: font, .foregroundColor: UIColor.label])
        if underlineForSearch {
            value.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: value.length))
        }
        if active?.segmentID == segment.id, let location = active?.location, let length = active?.length,
           location >= 0, length > 0, location <= value.length, length <= value.length - location,
           Range(NSRange(location: location, length: length), in: segment.text) != nil {
            let range = NSRange(location: location, length: length)
            let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) ?? font.fontDescriptor
            value.addAttribute(.font, value: UIFont(descriptor: descriptor, size: font.pointSize), range: range)
            value.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        }
        if view.attributedText != value { view.attributedText = value }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var onSelectionChange: (Bool) -> Void
        var onWordTap: ((TimeInterval) -> Void)?
        var segment: TranscriptSegment?
        private var wasSelected = false
        init(onSelectionChange: @escaping (Bool) -> Void) { self.onSelectionChange = onSelectionChange }
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        /// A plain tap on a word with verified timing seeks to that word.
        /// A tap while text is selected only clears the selection.
        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view as? UITextView,
                  view.selectedRange.length == 0, let onWordTap, let segment else { return }
            let point = recognizer.location(in: view)
            guard let range = view.characterRange(at: point) else { return }
            let offset = view.offset(from: view.beginningOfDocument, to: range.start)
            let words = TranscriptHighlightContinuity.validWordSpans(segment.timedSpans, in: segment.text)
            guard let word = words.first(where: { offset >= $0.location && offset < $0.location + $0.length }) else { return }
            onWordTap(word.startTime)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let hasSelection = textView.selectedRange.length > 0
            guard hasSelection != wasSelected else { return }
            wasSelected = hasSelection
            DispatchQueue.main.async { [weak self] in self?.onSelectionChange(hasSelection) }
        }
    }
}
#endif
