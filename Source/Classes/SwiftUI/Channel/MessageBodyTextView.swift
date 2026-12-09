import SwiftUI

private let messageLinkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

func makeMessageBodyAttributedString(text: String) -> AttributedString {
    var attributedText = AttributedString(text)
    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)

    messageLinkDetector?.enumerateMatches(in: text, options: [], range: fullRange) { result, _, _ in
        guard let result,
              let url = result.url,
              let stringRange = Range(result.range, in: text),
              let attributedRange = Range(stringRange, in: attributedText) else { return }
        attributedText[attributedRange].link = url
    }

    return attributedText
}

struct MessageBodyTextView: View {
    let text: String
    let isSentBySelf: Bool
    var contentInset: CGSize = .zero

    var body: some View {
        let attributedText = makeMessageBodyAttributedString(text: text)
        #if os(macOS)
        MacMessageTextView(
            attributedText: attributedText,
            isSentBySelf: isSentBySelf,
            contentInset: contentInset
        )
        #else
        IOSMessageTextView(
            attributedText: attributedText,
            isSentBySelf: isSentBySelf,
            contentInset: contentInset
        )
        #endif
    }
}

#if os(macOS)
import AppKit
import QuickLookUI

struct MacMessageTextView: NSViewRepresentable {
    let attributedText: AttributedString
    let isSentBySelf: Bool
    var contentInset: CGSize = .zero

    func makeNSView(context: Context) -> MessageNSTextView {
        let view = MessageNSTextView()
        view.setContentInset(NSSize(width: contentInset.width, height: contentInset.height))
        view.setMessage(attributedText, isSentBySelf: isSentBySelf)
        return view
    }

    func updateNSView(_ nsView: MessageNSTextView, context: Context) {
        nsView.setContentInset(NSSize(width: contentInset.width, height: contentInset.height))
        nsView.setMessage(attributedText, isSentBySelf: isSentBySelf)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MessageNSTextView, context: Context) -> CGSize? {
        nsView.messageSize(fitting: proposal.width)
    }
}

final class MessageNSTextView: NSTextView {
    private var displayedMessage: AttributedString?
    private var displayedSentBySelf = false
    private var contextMenuLink: (url: URL, text: String)?

    init() {
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textStorage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)
        super.init(frame: .zero, textContainer: textContainer)
        isEditable = false
        isSelectable = true
        isRichText = true
        importsGraphics = false
        drawsBackground = false
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true
        isHorizontallyResizable = false
        isVerticallyResizable = false
        linkTextAttributes = [
            .foregroundColor: NSColor.systemPink,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        // Never allow NSTextView's built-in link preview to hijack Quick Look
        // when the user clicks an image in chat.
        false
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            clearSelection()
        }
        return resigned
    }

    func clearSelection() {
        if selectedRange().length > 0 {
            setSelectedRange(NSRange(location: 0, length: 0))
        }
    }

    func setContentInset(_ inset: NSSize) {
        guard textContainerInset != inset else { return }
        textContainerInset = inset
    }

    func setMessage(_ message: AttributedString, isSentBySelf: Bool) {
        // AppKit 会规范化存储属性；按上次输入判断，避免刷新时清掉选区。
        guard displayedMessage != message || displayedSentBySelf != isSentBySelf else { return }
        let attributedText = NSMutableAttributedString(attributedString: NSAttributedString(message))
        attributedText.addAttributes([
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: isSentBySelf ? NSColor.white : NSColor.labelColor
        ], range: NSRange(location: 0, length: attributedText.length))

        textStorage?.setAttributedString(attributedText)
        displayedMessage = message
        displayedSentBySelf = isSentBySelf
    }

    func messageSize(fitting proposedWidth: CGFloat?) -> CGSize {
        guard let textContainer, let layoutManager else { return .zero }
        let horizontalInset = textContainerInset.width * 2
        let verticalInset = textContainerInset.height * 2
        let naturalBounds = attributedString().boundingRect(
            with: NSSize(width: 1_000_000, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let naturalWidth = max(1, ceil(naturalBounds.width))
        let availableTextWidth = proposedWidth.flatMap { $0.isFinite ? max(1, $0 - horizontalInset) : nil }
        let textWidth = min(naturalWidth, availableTextWidth ?? naturalWidth)
        textContainer.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let usedRect = layoutManager.usedRect(for: textContainer)
        // 短消息按内容收窄，长消息按聊天区域宽度换行。
        return CGSize(width: textWidth + horizontalInset, height: ceil(usedRect.height) + verticalInset)
    }

    func linkInfo(at viewPoint: NSPoint) -> (url: URL, range: NSRange, text: String)? {
        guard let textContainer, let layoutManager, let textStorage else { return nil }
        let length = textStorage.length
        guard length > 0 else { return nil }

        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: viewPoint.x - origin.x, y: viewPoint.y - origin.y)
        layoutManager.ensureLayout(for: textContainer)
        guard layoutManager.usedRect(for: textContainer).contains(containerPoint) else { return nil }

        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }

        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1),
            in: textContainer
        )
        guard glyphRect.contains(containerPoint) else { return nil }

        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < length else { return nil }

        var effectiveRange = NSRange(location: 0, length: 0)
        guard let linkValue = textStorage.attribute(
            .link,
            at: charIndex,
            longestEffectiveRange: &effectiveRange,
            in: NSRange(location: 0, length: length)
        ) else {
            return nil
        }

        let resolvedURL: URL?
        if let url = linkValue as? URL {
            resolvedURL = url
        } else if let urlString = linkValue as? String {
            resolvedURL = URL(string: urlString)
        } else {
            resolvedURL = nil
        }
        guard let url = resolvedURL else { return nil }

        let text = (textStorage.string as NSString).substring(with: effectiveRange)
        return (url, effectiveRange, text)
    }

    static func copyableLinkString(url: URL, text: String) -> String {
        if url.scheme?.lowercased() == "mailto" {
            return text
        }
        if text.contains("://") {
            return text
        }
        return url.absoluteString
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }

        let startPoint = convert(event.locationInWindow, from: nil)
        guard let link = linkInfo(at: startPoint) else {
            super.mouseDown(with: event)
            return
        }

        window?.makeFirstResponder(self)
        let textLength = (string as NSString).length
        let anchorIndex = min(characterIndexForInsertion(at: startPoint), textLength)

        if event.modifierFlags.contains(.shift) {
            let current = selectedRange()
            let anchor = current.length > 0
                ? (anchorIndex >= current.location ? current.location : NSMaxRange(current))
                : anchorIndex
            let start = min(anchor, anchorIndex)
            let end = max(anchor, anchorIndex)
            setSelectedRange(NSRange(location: start, length: end - start))
            return
        }

        if event.clickCount >= 2 {
            let granularity: NSSelectionGranularity = event.clickCount >= 3 ? .selectByParagraph : .selectByWord
            let proposed = NSRange(location: anchorIndex, length: 0)
            let range = selectionRange(forProposedRange: proposed, granularity: granularity)
            setSelectedRange(range)
            return
        }

        let forceSelection = event.modifierFlags.contains(.option)
        guard let window else {
            if !forceSelection {
                clicked(onLink: link.url, at: link.range.location)
            }
            return
        }

        var didDrag = false
        while let nextEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let currentPoint = convert(nextEvent.locationInWindow, from: nil)
            switch nextEvent.type {
            case .leftMouseDragged:
                if !didDrag && hypot(currentPoint.x - startPoint.x, currentPoint.y - startPoint.y) >= 3.0 {
                    didDrag = true
                }
                if didDrag {
                    let currentIndex = min(characterIndexForInsertion(at: currentPoint), textLength)
                    let start = min(anchorIndex, currentIndex)
                    let end = max(anchorIndex, currentIndex)
                    setSelectedRange(NSRange(location: start, length: end - start))
                    autoscroll(with: nextEvent)
                }
            case .leftMouseUp:
                if !didDrag && !forceSelection {
                    setSelectedRange(NSRange(location: anchorIndex, length: 0))
                    clicked(onLink: link.url, at: link.range.location)
                }
                return
            default:
                break
            }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let localPoint = convert(event.locationInWindow, from: nil)
        let link = linkInfo(at: localPoint)
        contextMenuLink = link.map { ($0.url, $0.text) }

        let menu = NSMenu()
        menu.autoenablesItems = false

        if selectedRange().length > 0 {
            let copyItem = NSMenuItem(
                title: NSLocalizedString("Copy", comment: ""),
                action: #selector(copy(_:)),
                keyEquivalent: ""
            )
            copyItem.target = self
            menu.addItem(copyItem)
        }

        if link != nil {
            let copyLinkItem = NSMenuItem(
                title: NSLocalizedString("Copy Link", comment: ""),
                action: #selector(copyContextLink(_:)),
                keyEquivalent: ""
            )
            copyLinkItem.target = self
            menu.addItem(copyLinkItem)

            let openLinkItem = NSMenuItem(
                title: NSLocalizedString("Open Link", comment: ""),
                action: #selector(openContextLink(_:)),
                keyEquivalent: ""
            )
            openLinkItem.target = self
            menu.addItem(openLinkItem)
        }

        if !menu.items.isEmpty && !string.isEmpty {
            menu.addItem(.separator())
        }

        if !string.isEmpty {
            let copyMessageItem = NSMenuItem(
                title: NSLocalizedString("Copy Message", comment: ""),
                action: #selector(copyWholeMessage(_:)),
                keyEquivalent: ""
            )
            copyMessageItem.target = self
            menu.addItem(copyMessageItem)

            let selectAllItem = NSMenuItem(
                title: NSLocalizedString("Select All", comment: ""),
                action: #selector(selectAllMessageText(_:)),
                keyEquivalent: ""
            )
            selectAllItem.target = self
            menu.addItem(selectAllItem)
        }

        return menu.items.isEmpty ? nil : menu
    }

    @objc private func copyContextLink(_ sender: Any?) {
        guard let link = contextMenuLink else { return }
        let value = Self.copyableLinkString(url: link.url, text: link.text)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }

    @objc private func openContextLink(_ sender: Any?) {
        guard let link = contextMenuLink else { return }
        NSWorkspace.shared.open(link.url)
    }

    @objc private func copyWholeMessage(_ sender: Any?) {
        let value = string
        guard !value.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }

    @objc private func selectAllMessageText(_ sender: Any?) {
        window?.makeFirstResponder(self)
        selectAll(sender)
    }
}
#endif
