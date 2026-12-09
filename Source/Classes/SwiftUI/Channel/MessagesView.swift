// 文件: MessagesView.swift

import SwiftUI
import PhotosUI
import QuartzCore
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import AppKit
import ImageIO
import QuickLook
import QuickLookUI
#endif
import UniformTypeIdentifiers

// MARK: - 1. 预览状态模型
typealias MessageImageLiveSourceFrame = @MainActor () -> CGRect?

struct MessageImageTapPayload {
    let sourceID: String
    let sourceFrame: CGRect?
    let liveSourceFrame: MessageImageLiveSourceFrame?

    init(
        sourceID: String,
        sourceFrame: CGRect? = nil,
        liveSourceFrame: MessageImageLiveSourceFrame? = nil
    ) {
        self.sourceID = sourceID
        self.sourceFrame = sourceFrame
        self.liveSourceFrame = liveSourceFrame
    }
}

struct MessageImagePreviewItem: Identifiable {
    let id: String
    let image: PlatformImage
    let encodedData: Data?
    let sourceFrame: CGRect?
    let liveSourceFrame: MessageImageLiveSourceFrame?
}

struct MessageImagePreviewGallery {
    let items: [MessageImagePreviewItem]
    let selectedIndex: Int

    var selectedItem: MessageImagePreviewItem? {
        guard items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    static func make(
        messages: [ChatMessage],
        selectedSourceID: String,
        sourceFrames: [String: CGRect] = [:],
        selectedSourceFrame: CGRect? = nil,
        selectedLiveSourceFrame: MessageImageLiveSourceFrame? = nil
    ) -> MessageImagePreviewGallery? {
        let items = messages.flatMap { message in
            message.images.indices.map { imageIndex in
                let sourceID = "\(message.id.uuidString)-\(imageIndex)"
                return MessageImagePreviewItem(
                    id: sourceID,
                    image: message.images[imageIndex],
                    encodedData: message.imageData.indices.contains(imageIndex)
                        ? message.imageData[imageIndex]
                        : nil,
                    sourceFrame: sourceID == selectedSourceID
                        ? (selectedSourceFrame ?? sourceFrames[sourceID])
                        : sourceFrames[sourceID],
                    liveSourceFrame: sourceID == selectedSourceID
                        ? selectedLiveSourceFrame
                        : nil
                )
            }
        }
        guard !items.isEmpty,
              let selectedIndex = items.firstIndex(where: { $0.id == selectedSourceID }) else {
            return nil
        }
        return MessageImagePreviewGallery(items: items, selectedIndex: selectedIndex)
    }
}

private final class SendablePlatformImageBox: @unchecked Sendable {
    let image: PlatformImage

    init(_ image: PlatformImage) {
        self.image = image
    }
}

#if os(macOS)
@MainActor
private final class MacThumbnailSourceFrameProvider: ObservableObject {
    weak var view: NSView?

    var frameOnScreen: CGRect? {
        guard let view,
              let window = view.window,
              !view.bounds.isEmpty else {
            return nil
        }
        let frameInWindow = view.convert(view.bounds, to: nil)
        let frame = window.convertToScreen(frameInWindow)
        let scale = window.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        let minX = (frame.minX * scale).rounded() / scale
        let minY = (frame.minY * scale).rounded() / scale
        let maxX = (frame.maxX * scale).rounded() / scale
        let maxY = (frame.maxY * scale).rounded() / scale
        return CGRect(
            x: minX,
            y: minY,
            width: max(1 / scale, maxX - minX),
            height: max(1 / scale, maxY - minY)
        )
    }
}

private struct MacThumbnailSourceFrameReader: NSViewRepresentable {
    let provider: MacThumbnailSourceFrameProvider

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        provider.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if provider.view !== nsView {
            provider.view = nsView
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Void) {
        // The provider is owned by its thumbnail and disappears with it. Avoid
        // retaining or publishing geometry from a detached AppKit view.
    }
}
#endif

private struct MessageThumbnailFramePreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct MessageListContentHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct MessageListViewportHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct MessageListBottomFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

// MARK: - 2. iOS 全屏图片预览
#if os(iOS)
private struct MessageTopAnchorFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero {
            value = next
        }
    }
}

struct IOSMessageImageGalleryPreview: View {
    let gallery: MessageImagePreviewGallery
    let liveSourceFrames: [String: CGRect]
    let onSelectionChanged: (Int) -> Void
    let onEntryAnimationCompleted: (String) -> Void
    let onDismissWillStart: (String) -> Void
    let onDismiss: () -> Void

    @State private var selectedIndex: Int
    @State private var openingSourceID: String
    @State private var backdropOpacity: Double = 0
    @State private var isDismissing = false
    @State private var hasCompletedOpeningTransition = false

    init(
        gallery: MessageImagePreviewGallery,
        liveSourceFrames: [String: CGRect],
        onSelectionChanged: @escaping (Int) -> Void,
        onEntryAnimationCompleted: @escaping (String) -> Void,
        onDismissWillStart: @escaping (String) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.gallery = gallery
        self.liveSourceFrames = liveSourceFrames
        self.onSelectionChanged = onSelectionChanged
        self.onEntryAnimationCompleted = onEntryAnimationCompleted
        self.onDismissWillStart = onDismissWillStart
        self.onDismiss = onDismiss
        _selectedIndex = State(initialValue: gallery.selectedIndex)
        _openingSourceID = State(initialValue: gallery.selectedItem?.id ?? "")
    }

    var body: some View {
        ZStack {
            // Keep one backdrop outside the native pager. A background inside
            // each page moves with UIPageViewController during horizontal swipes.
            Color.black.opacity(backdropOpacity)
                .ignoresSafeArea()

            TabView(selection: $selectedIndex) {
                ForEach(Array(gallery.items.enumerated()), id: \.element.id) { index, item in
                    IOSMessageImageFullscreenPreview(
                        item: item,
                        liveSourceFrame: liveSourceFrames[item.id],
                        animatesFromSource: item.id == openingSourceID
                            && !hasCompletedOpeningTransition,
                        isActive: selectedIndex == index,
                        onEntryAnimationCompleted: {
                            guard item.id == openingSourceID,
                                  !hasCompletedOpeningTransition else { return }
                            hasCompletedOpeningTransition = true
                            onEntryAnimationCompleted(item.id)
                        },
                        onDismissWillStart: {
                            guard !isDismissing else { return }
                            isDismissing = true
                            withAnimation(.easeInOut(duration: 0.14)) {
                                backdropOpacity = 0
                            }

                            // Start the image transition immediately. Revealing
                            // the source shortly afterwards avoids rebuilding the
                            // message list on the gesture-release frame.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                onDismissWillStart(item.id)
                            }
                        },
                        onDismiss: onDismiss
                    )
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .onChange(of: selectedIndex) { _, index in
            guard gallery.items.indices.contains(index) else { return }
            if !isDismissing {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    backdropOpacity = 0.96
                }
            }
            onSelectionChanged(index)
        }
        .onAppear {
            DispatchQueue.main.async {
                guard !isDismissing else { return }
                withAnimation(.easeInOut(duration: 0.20)) {
                    backdropOpacity = 0.96
                }
            }
        }
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                selectedIndex = min(selectedIndex + 1, gallery.items.count - 1)
            case .decrement:
                selectedIndex = max(selectedIndex - 1, 0)
            @unknown default:
                break
            }
        }
        .ignoresSafeArea()
    }
}

struct IOSMessageImageFullscreenPreview: View {
    let item: MessageImagePreviewItem
    let liveSourceFrame: CGRect?
    let animatesFromSource: Bool
    let isActive: Bool
    let onEntryAnimationCompleted: () -> Void
    let onDismissWillStart: () -> Void
    let onDismiss: () -> Void
    
    @State private var transitionScale: CGFloat = 1.0
    @State private var transitionOffset: CGSize = .zero
    @State private var baseScale: CGFloat = 1.0
    @State private var gestureScale: CGFloat = 1.0
    @State private var baseOffset: CGSize = .zero
    @State private var dragOffset: CGSize = .zero
    @State private var dismissDragY: CGFloat = 0.0
    @State private var isAnimatingDismiss = false
    @State private var isPinching = false
    @State private var pinchStartScale: CGFloat = 1.0
    @State private var pinchAnchorVector: CGVector = .zero
    @State private var pinchAnchorScreenPoint: CGPoint = .zero
    @State private var pinchSmoothedCenter: CGPoint?
    @State private var panSmoothedOffset: CGSize?
    @State private var dragUnlockAfterPinchAt: TimeInterval = 0
    @State private var lastImageTapTimestamp: TimeInterval = 0
    @State private var pendingSingleTapDismiss: DispatchWorkItem?
    @State private var didNotifyEntryAnimationCompleted = false
    
    private let doubleTapDecisionWindow: TimeInterval = 0.18
    
    private var scale: CGFloat {
        min(max(baseScale * gestureScale, 0.55), 5.0)
    }
    
    private var isZoomed: Bool {
        scale > 1.01
    }
    
    private var transitionCompositeScale: CGFloat {
        transitionScale * scale
    }
    
    private var effectiveOffset: CGSize {
        if isZoomed || isPinching || scale < 0.999 {
            return CGSize(
                width: transitionOffset.width + baseOffset.width + dragOffset.width,
                height: transitionOffset.height + baseOffset.height + dragOffset.height
            )
        }
        return CGSize(width: transitionOffset.width, height: transitionOffset.height + dismissDragY)
    }
    
    private var isDismissDragInProgress: Bool {
        dismissDragY > 1.0
    }

    private var currentSourceFrame: CGRect? {
        liveSourceFrame ?? item.sourceFrame
    }
    
    var body: some View {
        GeometryReader { geo in
            let containerSize = geo.size
            let containerFrame = geo.frame(in: .global)
            let targetRect = fittedRect(in: containerSize)
            
            ZStack {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !isZoomed {
                            dismissAnimated(targetRect: targetRect)
                        }
                    }
                
                Image(platformImage: item.image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: targetRect.width, height: targetRect.height)
                    .position(x: targetRect.midX, y: targetRect.midY)
                    .scaleEffect(transitionCompositeScale)
                    .offset(effectiveOffset)
                    .animation(
                        .spring(
                            response: isAnimatingDismiss ? 0.24 : 0.34,
                            dampingFraction: isAnimatingDismiss ? 0.92 : 0.88
                        ),
                        value: transitionScale
                    )
                    .animation(
                        .spring(
                            response: isAnimatingDismiss ? 0.24 : 0.34,
                            dampingFraction: isAnimatingDismiss ? 0.92 : 0.88
                        ),
                        value: transitionOffset
                    )
                    .gesture(
                        zoomedPanGesture(targetRect: targetRect, containerSize: containerSize),
                        including: isZoomed ? .all : .none
                    )
                    .simultaneousGesture(
                        SpatialTapGesture(count: 1, coordinateSpace: .global)
                            .onEnded { value in
                                let localPoint = CGPoint(
                                    x: value.location.x - containerFrame.minX,
                                    y: value.location.y - containerFrame.minY
                                )
                                handleImageTapGesture(
                                    at: localPoint,
                                    targetRect: targetRect,
                                    containerSize: containerSize
                                )
                            }
                    )

                IOSPinchGestureBridge(
                    isActive: isActive,
                    allowsVerticalDismiss: !isZoomed && !isAnimatingDismiss,
                    onBegan: { globalCenter in
                        let localCenter = CGPoint(
                            x: globalCenter.x - containerFrame.minX,
                            y: globalCenter.y - containerFrame.minY
                        )
                        beginPinch(at: localCenter, targetRect: targetRect)
                    },
                    onChanged: { magnification, globalCenter in
                        let localCenter = CGPoint(
                            x: globalCenter.x - containerFrame.minX,
                            y: globalCenter.y - containerFrame.minY
                        )
                        updatePinch(
                            magnification: magnification,
                            center: localCenter,
                            targetRect: targetRect,
                            containerSize: containerSize
                        )
                    },
                    onEnded: {
                        endPinch(targetRect: targetRect, containerSize: containerSize)
                    },
                    onVerticalDismissChanged: { translationY in
                        dismissDragY = max(0, translationY)
                    },
                    onVerticalDismissEnded: { translationY, velocityY in
                        let shouldDismiss = translationY > 140
                            || (translationY > 30 && velocityY > 900)
                        if shouldDismiss {
                            dismissAnimated(targetRect: targetRect)
                        } else {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                dismissDragY = 0
                            }
                        }
                    }
                )
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
            }
            .onAppear {
                applyEntryAnimation(targetRect: targetRect)
            }
            .onChange(of: liveSourceFrame) { _, _ in
                updateDismissTargetIfNeeded(targetRect: targetRect)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(isActive && !isAnimatingDismiss)
    }

    private func fittedRect(in containerSize: CGSize) -> CGRect {
        let availableWidth = max(containerSize.width, 1)
        let availableHeight = max(containerSize.height, 1)
        let imageSize = item.image.size
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGRect(
                x: 0,
                y: (containerSize.height - availableHeight) * 0.5,
                width: availableWidth,
                height: availableHeight
            )
        }
        
        let widthScale = availableWidth / imageSize.width
        let heightScale = availableHeight / imageSize.height
        let fitScale = min(widthScale, heightScale)
        let width = imageSize.width * fitScale
        let height = imageSize.height * fitScale
        let x = (containerSize.width - width) * 0.5
        let y = (containerSize.height - height) * 0.5
        return CGRect(x: x, y: y, width: width, height: height)
    }
    
    private func initialTransition(for targetRect: CGRect) -> (scale: CGFloat, offset: CGSize) {
        guard let source = currentSourceFrame,
              source.width > 0,
              source.height > 0 else {
            return (0.95, .zero)
        }
        let sourceCenter = CGPoint(x: source.midX, y: source.midY)
        let targetCenter = CGPoint(x: targetRect.midX, y: targetRect.midY)
        let offset = CGSize(width: sourceCenter.x - targetCenter.x, height: sourceCenter.y - targetCenter.y)
        let scale = min(max(source.width / targetRect.width, 0.1), 1.0)
        return (scale, offset)
    }

    private func updateDismissTargetIfNeeded(targetRect: CGRect) {
        guard isAnimatingDismiss, !isZoomed else { return }
        let latest = initialTransition(for: targetRect)
        withAnimation(.interactiveSpring(response: 0.16, dampingFraction: 0.96, blendDuration: 0.02)) {
            transitionScale = latest.scale
            transitionOffset = latest.offset
            dismissDragY = 0
        }
    }
    
    private func applyEntryAnimation(targetRect: CGRect) {
        let initial = initialTransition(for: targetRect)
        var initialTransaction = Transaction()
        initialTransaction.disablesAnimations = true
        withTransaction(initialTransaction) {
            transitionScale = initial.scale
            transitionOffset = initial.offset
            dismissDragY = 0
            baseScale = 1.0
            gestureScale = 1.0
            baseOffset = .zero
            dragOffset = .zero
            isPinching = false
            pinchSmoothedCenter = nil
            panSmoothedOffset = nil
            dragUnlockAfterPinchAt = 0
            didNotifyEntryAnimationCompleted = false
        }

        guard animatesFromSource else {
            var finalTransaction = Transaction()
            finalTransaction.disablesAnimations = true
            withTransaction(finalTransaction) {
                transitionScale = 1
                transitionOffset = .zero
            }
            DispatchQueue.main.async {
                guard !isAnimatingDismiss, !didNotifyEntryAnimationCompleted else { return }
                didNotifyEntryAnimationCompleted = true
                onEntryAnimationCompleted()
            }
            return
        }

        // PageTabViewStyle preloads pages. Commit the thumbnail-sized state
        // first, then animate on the following run-loop turn so SwiftUI cannot
        // coalesce both states into an already-fullscreen first frame.
        DispatchQueue.main.async {
            guard !isAnimatingDismiss else { return }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                transitionScale = 1.0
                transitionOffset = .zero
            }
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            guard !isAnimatingDismiss, !didNotifyEntryAnimationCompleted else { return }
            didNotifyEntryAnimationCompleted = true
            onEntryAnimationCompleted()
        }
    }
    
    private func handleImageTapGesture(at location: CGPoint, targetRect: CGRect, containerSize: CGSize) {
        let now = Date().timeIntervalSinceReferenceDate
        let isSecondTap = (now - lastImageTapTimestamp) <= doubleTapDecisionWindow
        
        if isSecondTap {
            pendingSingleTapDismiss?.cancel()
            pendingSingleTapDismiss = nil
            lastImageTapTimestamp = 0
            toggleZoom(at: location, targetRect: targetRect, containerSize: containerSize)
            return
        }
        
        lastImageTapTimestamp = now
        pendingSingleTapDismiss?.cancel()
        pendingSingleTapDismiss = nil
        
        guard !isZoomed else { return }
        
        let workItem = DispatchWorkItem {
            if !isZoomed {
                dismissAnimated(targetRect: targetRect)
            }
        }
        pendingSingleTapDismiss = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapDecisionWindow, execute: workItem)
    }
    
    private func clampedBaseOffset(
        _ proposed: CGSize,
        targetRect: CGRect,
        containerSize: CGSize,
        scale: CGFloat
    ) -> CGSize {
        guard scale > 1.01 else { return .zero }
        let scaledWidth = targetRect.width * transitionScale * scale
        let scaledHeight = targetRect.height * transitionScale * scale
        let maxX = max((scaledWidth - containerSize.width) * 0.5, 0)
        let maxY = max((scaledHeight - containerSize.height) * 0.5, 0)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }
    
    private func resistedBaseOffset(
        _ proposed: CGSize,
        targetRect: CGRect,
        containerSize: CGSize,
        scale: CGFloat
    ) -> CGSize {
        let scaledWidth = targetRect.width * transitionScale * scale
        let scaledHeight = targetRect.height * transitionScale * scale
        let maxX = max((scaledWidth - containerSize.width) * 0.5, 0)
        let maxY = max((scaledHeight - containerSize.height) * 0.5, 0)
        
        func rubberBand(_ value: CGFloat, limit: CGFloat) -> CGFloat {
            let absValue = abs(value)
            let sign: CGFloat = value >= 0 ? 1 : -1
            guard absValue > limit else { return value }
            let overflow = absValue - limit
            let resistedOverflow = overflow * 0.28
            return sign * (limit + resistedOverflow)
        }
        
        return CGSize(
            width: rubberBand(proposed.width, limit: maxX),
            height: rubberBand(proposed.height, limit: maxY)
        )
    }
    
    private func resistedScaleForPinch(_ proposed: CGFloat) -> CGFloat {
        if proposed < 1.0 {
            let undershoot = 1.0 - proposed
            return max(0.55, 1.0 - undershoot * 0.42)
        }
        return min(proposed, 5.0)
    }
    
    private func estimatedReleaseVelocity(from value: DragGesture.Value) -> CGSize {
        // DragGesture does not expose direct velocity here; estimate from predicted end.
        let predictionHorizon: CGFloat = 0.12
        return CGSize(
            width: (value.predictedEndTranslation.width - value.translation.width) / predictionHorizon,
            height: (value.predictedEndTranslation.height - value.translation.height) / predictionHorizon
        )
    }
    
    private func smoothedPinchCenter(from rawCenter: CGPoint) -> CGPoint {
        guard let previous = pinchSmoothedCenter else { return rawCenter }
        let dx = rawCenter.x - previous.x
        let dy = rawCenter.y - previous.y
        let distance = hypot(dx, dy)
        // Small movements use heavier smoothing to suppress jitter.
        let alpha: CGFloat = distance < 5 ? 0.22 : 0.45
        return CGPoint(
            x: previous.x + dx * alpha,
            y: previous.y + dy * alpha
        )
    }
    
    private func smoothedPanOffset(from rawOffset: CGSize) -> CGSize {
        guard let previous = panSmoothedOffset else { return rawOffset }
        let dx = rawOffset.width - previous.width
        let dy = rawOffset.height - previous.height
        let distance = hypot(dx, dy)
        // Keep small finger jitter smooth, while large swipes remain responsive.
        let alpha: CGFloat = distance < 6 ? 0.24 : 0.48
        return CGSize(
            width: previous.width + dx * alpha,
            height: previous.height + dy * alpha
        )
    }
    
    private func restoreToDefaultPreviewState(animated: Bool) {
        let updates = {
            baseScale = 1.0
            gestureScale = 1.0
            baseOffset = .zero
            dragOffset = .zero
            dismissDragY = 0
            isPinching = false
            pinchSmoothedCenter = nil
            panSmoothedOffset = nil
            dragUnlockAfterPinchAt = 0
        }
        if animated {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                updates()
            }
        } else {
            updates()
        }
    }
    
    private func beginPinch(at center: CGPoint, targetRect: CGRect) {
        if isDismissDragInProgress {
            // If a second finger appears during drag-to-dismiss, immediately snap back.
            restoreToDefaultPreviewState(animated: true)
            return
        }
        guard !isDismissDragInProgress, !isAnimatingDismiss else { return }
        if !isPinching {
            isPinching = true
            pinchStartScale = baseScale
            baseOffset.width += dragOffset.width
            baseOffset.height += dragOffset.height
            dragOffset = .zero
            panSmoothedOffset = nil
        }
        pinchSmoothedCenter = center
        let currentCenter = CGPoint(
            x: targetRect.midX + transitionOffset.width + baseOffset.width,
            y: targetRect.midY + transitionOffset.height + baseOffset.height
        )
        let currentRenderedScale = max(transitionScale * baseScale, 0.0001)
        pinchAnchorVector = CGVector(
            dx: (center.x - currentCenter.x) / currentRenderedScale,
            dy: (center.y - currentCenter.y) / currentRenderedScale
        )
        pinchAnchorScreenPoint = center
    }
    
    private func updatePinch(
        magnification: CGFloat,
        center: CGPoint,
        targetRect: CGRect,
        containerSize: CGSize
    ) {
        if isDismissDragInProgress {
            restoreToDefaultPreviewState(animated: true)
            return
        }
        guard !isDismissDragInProgress, !isAnimatingDismiss else { return }
        if !isPinching {
            beginPinch(at: center, targetRect: targetRect)
        }
        let filteredCenter = smoothedPinchCenter(from: center)
        pinchSmoothedCenter = filteredCenter
        pinchAnchorScreenPoint = filteredCenter
        
        let proposedScale = pinchStartScale * magnification
        let newScale = resistedScaleForPinch(proposedScale)
        baseScale = newScale
        
        let targetCenter = CGPoint(
            x: targetRect.midX + transitionOffset.width,
            y: targetRect.midY + transitionOffset.height
        )
        let newCenter = CGPoint(
            x: filteredCenter.x - pinchAnchorVector.dx * (transitionScale * newScale),
            y: filteredCenter.y - pinchAnchorVector.dy * (transitionScale * newScale)
        )
        let proposedOffset = CGSize(
            width: newCenter.x - targetCenter.x,
            height: newCenter.y - targetCenter.y
        )
        
        baseOffset = resistedBaseOffset(
            proposedOffset,
            targetRect: targetRect,
            containerSize: containerSize,
            scale: newScale
        )
    }
    
    private func endPinch(targetRect: CGRect, containerSize: CGSize) {
        guard isPinching else { return }
        isPinching = false
        pinchSmoothedCenter = nil
        panSmoothedOffset = nil
        dragUnlockAfterPinchAt = Date().timeIntervalSinceReferenceDate + 0.12
        gestureScale = 1.0
        if baseScale <= 1.01 {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                baseScale = 1.0
                baseOffset = .zero
                dragOffset = .zero
            }
        } else {
            let clamped = clampedBaseOffset(
                baseOffset,
                targetRect: targetRect,
                containerSize: containerSize,
                scale: baseScale
            )
            let needsBounceBack =
                abs(clamped.width - baseOffset.width) > 0.5 ||
                abs(clamped.height - baseOffset.height) > 0.5
            if needsBounceBack {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                    baseOffset = clamped
                }
            } else {
                baseOffset = clamped
            }
        }
    }
    
    private func zoomedPanGesture(targetRect: CGRect, containerSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onChanged { value in
                let now = Date().timeIntervalSinceReferenceDate
                if now < dragUnlockAfterPinchAt {
                    dragOffset = .zero
                    panSmoothedOffset = nil
                    return
                }
                if isPinching {
                    return
                }
                guard isZoomed else { return }
                let proposed = CGSize(
                    width: baseOffset.width + value.translation.width,
                    height: baseOffset.height + value.translation.height
                )
                let resisted = resistedBaseOffset(
                    proposed,
                    targetRect: targetRect,
                    containerSize: containerSize,
                    scale: baseScale
                )
                let smoothed = smoothedPanOffset(from: resisted)
                panSmoothedOffset = smoothed
                dragOffset = CGSize(
                    width: smoothed.width - baseOffset.width,
                    height: smoothed.height - baseOffset.height
                )
            }
            .onEnded { value in
                let now = Date().timeIntervalSinceReferenceDate
                if now < dragUnlockAfterPinchAt {
                    dragOffset = .zero
                    panSmoothedOffset = nil
                    return
                }
                if isPinching {
                    return
                }
                guard isZoomed else { return }
                let currentOffset = CGSize(
                    width: baseOffset.width + dragOffset.width,
                    height: baseOffset.height + dragOffset.height
                )
                baseOffset = currentOffset
                dragOffset = .zero
                panSmoothedOffset = nil
                let momentumDelta = CGSize(
                    width: value.predictedEndTranslation.width - value.translation.width,
                    height: value.predictedEndTranslation.height - value.translation.height
                )
                let momentumMagnitude = hypot(momentumDelta.width, momentumDelta.height)
                let inertiaScale: CGFloat = 0.9
                let projectedOffset = CGSize(
                    width: currentOffset.width + momentumDelta.width * inertiaScale,
                    height: currentOffset.height + momentumDelta.height * inertiaScale
                )
                let finalOffset = clampedBaseOffset(
                    projectedOffset,
                    targetRect: targetRect,
                    containerSize: containerSize,
                    scale: baseScale
                )
                let hasVisibleMovement =
                    abs(finalOffset.width - currentOffset.width) > 0.5 ||
                    abs(finalOffset.height - currentOffset.height) > 0.5
                if hasVisibleMovement {
                    let releaseVelocity = estimatedReleaseVelocity(from: value)
                    let deltaX = finalOffset.width - currentOffset.width
                    let deltaY = finalOffset.height - currentOffset.height
                    let distance = hypot(
                        finalOffset.width - currentOffset.width,
                        finalOffset.height - currentOffset.height
                    )
                    let direction = CGPoint(
                        x: distance > 0.001 ? deltaX / distance : 0,
                        y: distance > 0.001 ? deltaY / distance : 0
                    )
                    let projectedSpeed =
                        releaseVelocity.width * direction.x +
                        releaseVelocity.height * direction.y
                    let normalizedInitialVelocity = min(max(projectedSpeed / max(distance, 1), 0), 14)
                    if momentumMagnitude > 4 {
                        withAnimation(
                            .interpolatingSpring(
                                mass: 1.0,
                                stiffness: 170,
                                damping: 23,
                                initialVelocity: normalizedInitialVelocity
                            )
                        ) {
                            baseOffset = finalOffset
                        }
                    } else {
                        withAnimation(.easeOut(duration: 0.18)) {
                            baseOffset = finalOffset
                        }
                    }
                } else {
                    baseOffset = finalOffset
                }
            }
    }

    private func dismissAnimated(targetRect: CGRect) {
        guard !isAnimatingDismiss else { return }
        pendingSingleTapDismiss?.cancel()
        pendingSingleTapDismiss = nil
        lastImageTapTimestamp = 0
        isAnimatingDismiss = true
        panSmoothedOffset = nil
        onDismissWillStart()
        
        let initial = initialTransition(for: targetRect)
        var returnTransaction = Transaction(
            animation: .spring(response: 0.24, dampingFraction: 0.92)
        )
        returnTransaction.disablesAnimations = false
        withTransaction(returnTransaction) {
            transitionScale = initial.scale
            transitionOffset = initial.offset
            dismissDragY = 0
            baseScale = 1
            gestureScale = 1
            baseOffset = .zero
            dragOffset = .zero
            isPinching = false
            pinchSmoothedCenter = nil
            panSmoothedOffset = nil
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            onDismiss()
        }
    }
    
    private func toggleZoom(at location: CGPoint, targetRect: CGRect, containerSize: CGSize) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            if isZoomed {
                baseScale = 1.0
                gestureScale = 1.0
                isPinching = false
                pinchSmoothedCenter = nil
                panSmoothedOffset = nil
                dragUnlockAfterPinchAt = 0
                baseOffset = .zero
                dragOffset = .zero
                dismissDragY = 0
            } else {
                let targetScale: CGFloat = 2.2
                let currentTotalScale = max(transitionScale * baseScale, 0.0001)
                let currentTotalOffset = CGSize(
                    width: transitionOffset.width + baseOffset.width,
                    height: transitionOffset.height + baseOffset.height
                )
                let imageCenter = CGPoint(
                    x: targetRect.midX + currentTotalOffset.width,
                    y: targetRect.midY + currentTotalOffset.height
                )
                let localVector = CGVector(
                    dx: (location.x - imageCenter.x) / currentTotalScale,
                    dy: (location.y - imageCenter.y) / currentTotalScale
                )
                let targetTotalScale = transitionScale * targetScale
                let targetCenter = CGPoint(
                    x: location.x - localVector.dx * targetTotalScale,
                    y: location.y - localVector.dy * targetTotalScale
                )
                let proposedBaseOffset = CGSize(
                    width: targetCenter.x - targetRect.midX - transitionOffset.width,
                    height: targetCenter.y - targetRect.midY - transitionOffset.height
                )
                
                baseScale = targetScale
                gestureScale = 1.0
                isPinching = false
                pinchSmoothedCenter = nil
                panSmoothedOffset = nil
                dragUnlockAfterPinchAt = 0
                baseOffset = clampedBaseOffset(
                    proposedBaseOffset,
                    targetRect: targetRect,
                    containerSize: containerSize,
                    scale: targetScale
                )
                dragOffset = .zero
                dismissDragY = 0
            }
        }
    }
}

private struct IOSPinchGestureBridge: UIViewRepresentable {
    let isActive: Bool
    let allowsVerticalDismiss: Bool
    let onBegan: (CGPoint) -> Void
    let onChanged: (CGFloat, CGPoint) -> Void
    let onEnded: () -> Void
    let onVerticalDismissChanged: (CGFloat) -> Void
    let onVerticalDismissEnded: (CGFloat, CGFloat) -> Void
    
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }
    
    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
        if isActive {
            context.coordinator.attachIfNeeded(hostView: uiView)
        } else {
            context.coordinator.detach()
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }
    
    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.detach()
    }
    
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: IOSPinchGestureBridge
        private weak var attachedView: UIView?
        private lazy var pinchRecognizer: UIPinchGestureRecognizer = {
            let recognizer = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            return recognizer
        }()
        private lazy var verticalDismissRecognizer: UIPanGestureRecognizer = {
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handleVerticalDismiss(_:)))
            recognizer.cancelsTouchesInView = false
            recognizer.maximumNumberOfTouches = 1
            recognizer.delegate = self
            return recognizer
        }()
        
        init(parent: IOSPinchGestureBridge) {
            self.parent = parent
        }
        
        func attachIfNeeded(hostView: UIView) {
            DispatchQueue.main.async { [weak self, weak hostView] in
                guard let self, let hostView, let window = hostView.window else { return }
                guard self.parent.isActive else { return }
                guard self.attachedView !== window else { return }
                self.detach()
                window.addGestureRecognizer(self.pinchRecognizer)
                window.addGestureRecognizer(self.verticalDismissRecognizer)
                self.attachedView = window
            }
        }
        
        func detach() {
            if let attachedView {
                attachedView.removeGestureRecognizer(pinchRecognizer)
                attachedView.removeGestureRecognizer(verticalDismissRecognizer)
            }
            attachedView = nil
        }
        
        @objc
        private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            guard let targetView = attachedView else { return }
            switch recognizer.state {
            case .began:
                guard recognizer.numberOfTouches >= 2 else { return }
                let center = recognizer.location(in: targetView)
                parent.onBegan(center)
                parent.onChanged(recognizer.scale, center)
            case .changed:
                guard recognizer.numberOfTouches >= 2 else { return }
                let center = recognizer.location(in: targetView)
                parent.onChanged(recognizer.scale, center)
            case .ended, .cancelled, .failed:
                parent.onEnded()
            default:
                break
            }
        }

        @objc
        private func handleVerticalDismiss(_ recognizer: UIPanGestureRecognizer) {
            guard let targetView = attachedView else { return }
            let translationY = recognizer.translation(in: targetView).y
            switch recognizer.state {
            case .began, .changed:
                parent.onVerticalDismissChanged(translationY)
            case .ended:
                let velocityY = recognizer.velocity(in: targetView).y
                parent.onVerticalDismissEnded(translationY, velocityY)
            case .cancelled, .failed:
                parent.onVerticalDismissEnded(0, 0)
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === verticalDismissRecognizer else { return true }
            guard parent.isActive, parent.allowsVerticalDismiss,
                  let targetView = attachedView else { return false }
            let velocity = verticalDismissRecognizer.velocity(in: targetView)
            return velocity.y > 0 && abs(velocity.y) > abs(velocity.x)
        }
        
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

private struct IOSChromeFadeController: UIViewControllerRepresentable {
    let immersive: Bool
    
    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }
    
    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.setImmersive(immersive)
    }
    
    final class Controller: UIViewController {
        private var currentImmersive: Bool?
        
        override var prefersStatusBarHidden: Bool {
            currentImmersive ?? false
        }
        
        override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
            .fade
        }
        
        private var savedStandardAppearance: UINavigationBarAppearance?
        private var savedScrollEdgeAppearance: UINavigationBarAppearance?
        private var savedCompactAppearance: UINavigationBarAppearance?
        
        private func findNavigationController(from root: UIViewController?) -> UINavigationController? {
            guard let root else { return nil }
            if let nav = root as? UINavigationController { return nav }
            for child in root.children {
                if let nav = findNavigationController(from: child) { return nav }
            }
            if let presented = root.presentedViewController {
                if let nav = findNavigationController(from: presented) { return nav }
            }
            return nil
        }
        
        private func findTabBarController(from root: UIViewController?) -> UITabBarController? {
            guard let root else { return nil }
            if let tab = root as? UITabBarController { return tab }
            for child in root.children {
                if let tab = findTabBarController(from: child) { return tab }
            }
            if let presented = root.presentedViewController {
                if let tab = findTabBarController(from: presented) { return tab }
            }
            return nil
        }
        
        private func resolvedNavigationController() -> UINavigationController? {
            if let nav = navigationController { return nav }
            if let nav = findNavigationController(from: parent) { return nav }
            return findNavigationController(from: view.window?.rootViewController)
        }
        
        private func resolvedTabBarController() -> UITabBarController? {
            if let tab = tabBarController { return tab }
            if let tab = findTabBarController(from: parent) { return tab }
            return findTabBarController(from: view.window?.rootViewController)
        }
        
        func setImmersive(_ immersive: Bool) {
            guard currentImmersive != immersive else { return }
            currentImmersive = immersive
            applyChromeAlpha(immersive: immersive)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.setNeedsStatusBarAppearanceUpdate()
                self.navigationController?.setNeedsStatusBarAppearanceUpdate()
                self.tabBarController?.setNeedsStatusBarAppearanceUpdate()
            }
        }
        
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // Safety: never leave bars hidden/inactive when leaving this view tree.
            restoreChromeImmediately()
        }
        
        private func applyChromeAlpha(immersive: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let navBar = self.resolvedNavigationController()?.navigationBar
                let tabBar = self.resolvedTabBarController()?.tabBar
                let duration: TimeInterval = 0.20
                
                if immersive {
                    self.applyTransparentNavigationBarAppearance(navBar)
                    navBar?.isUserInteractionEnabled = false
                    tabBar?.isUserInteractionEnabled = false
                    UIView.animate(
                        withDuration: duration,
                        delay: 0,
                        options: [.beginFromCurrentState, .curveEaseInOut]
                    ) {
                        navBar?.alpha = 0
                        tabBar?.alpha = 0
                    }
                } else {
                    self.restoreNavigationBarAppearance(navBar)
                    UIView.animate(
                        withDuration: duration,
                        delay: 0,
                        options: [.beginFromCurrentState, .curveEaseInOut]
                    ) {
                        navBar?.alpha = 1
                        tabBar?.alpha = 1
                    } completion: { _ in
                        navBar?.isUserInteractionEnabled = true
                        tabBar?.isUserInteractionEnabled = true
                    }
                }
            }
        }
        
        private func restoreChromeImmediately() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let navBar = self.resolvedNavigationController()?.navigationBar
                let tabBar = self.resolvedTabBarController()?.tabBar
                navBar?.alpha = 1
                navBar?.isUserInteractionEnabled = true
                tabBar?.alpha = 1
                tabBar?.isUserInteractionEnabled = true
                self.restoreNavigationBarAppearance(navBar)
            }
        }
        
        private func applyTransparentNavigationBarAppearance(_ navBar: UINavigationBar?) {
            guard let navBar else { return }
            if savedStandardAppearance == nil {
                savedStandardAppearance = navBar.standardAppearance.copy()
                savedScrollEdgeAppearance = navBar.scrollEdgeAppearance?.copy()
                savedCompactAppearance = navBar.compactAppearance?.copy()
            }
            let transparent = UINavigationBarAppearance()
            transparent.configureWithTransparentBackground()
            transparent.backgroundColor = .clear
            transparent.shadowColor = .clear
            navBar.standardAppearance = transparent
            navBar.scrollEdgeAppearance = transparent
            navBar.compactAppearance = transparent
        }
        
        private func restoreNavigationBarAppearance(_ navBar: UINavigationBar?) {
            guard let navBar else { return }
            guard let standard = savedStandardAppearance else { return }
            navBar.standardAppearance = standard
            navBar.scrollEdgeAppearance = savedScrollEdgeAppearance ?? standard
            navBar.compactAppearance = savedCompactAppearance
            savedStandardAppearance = nil
            savedScrollEdgeAppearance = nil
            savedCompactAppearance = nil
        }
    }
}
#endif

// MARK: - 3. 主容器 (Stable Container)
struct MessagesView: View {
    let serverManager: ServerModelManager
    let isSplitLayout: Bool
    @ObservedObject private var appState = AppState.shared
    @Environment(\.colorScheme) private var colorScheme
    
    // 状态管理中心
    @State private var isLayoutLockActive = false
    @State private var lockedTopAnchorMinY: CGFloat?
    @State private var latestTopAnchorMinY: CGFloat = 0
    @State private var topLayoutCompensationY: CGFloat = 01
    @State private var messagesLayoutCompensationY: CGFloat = 0
    @State private var messageImageFrames: [String: CGRect] = [:]
    
    private var hiddenPreviewSourceID: String? {
        #if os(iOS)
        return appState.hiddenPreviewSourceID
        #else
        return appState.hiddenMacPreviewSourceID
        #endif
    }

    private var shouldTrackThumbnailFrames: Bool {
        #if os(iOS)
        return appState.activeImagePreview != nil
        #else
        return false
        #endif
    }
    
    var body: some View {
        ZStack {
            // 1. 动态内容层
            MessagesList(
                serverManager: serverManager,
                isSplitLayout: isSplitLayout,
                layoutCompensationY: messagesLayoutCompensationY,
                hiddenPreviewSourceID: hiddenPreviewSourceID,
                tracksThumbnailFrames: shouldTrackThumbnailFrames,
                onPreviewRequest: { payload in handleImageTap(payload: payload) },
                onThumbnailFramesChanged: { frames in updateMessageImageFrames(frames) },
                onTopAnchorFrameChanged: { frame in
                    handleTopAnchorFrameChange(frame)
                },
                onImageSelected: { image in
                    await serverManager.sendImageMessage(image: image)
                }
            )
        }
        #if os(iOS)
        .onChange(of: appState.activeImagePreview?.id) { _, value in
            let isPreviewActive = (value != nil)
            if !isPreviewActive {
                isLayoutLockActive = false
                lockedTopAnchorMinY = nil
                topLayoutCompensationY = 0
                messagesLayoutCompensationY = 0
                appState.hiddenPreviewSourceID = nil
            }
        }
        .onDisappear {
            appState.isImmersiveStatusBarHidden = false
        }
        #endif
    }
    
    private func handleImageTap(payload: MessageImageTapPayload) {
        guard let gallery = makeImagePreviewGallery(for: payload),
              let selectedItem = gallery.selectedItem else { return }

        #if os(macOS)
        MacMessageImageQuickLookPresenter.shared.present(gallery: gallery)
        #else
        isLayoutLockActive = true
        if latestTopAnchorMinY > 0 {
            lockedTopAnchorMinY = latestTopAnchorMinY
        }
        appState.isImmersiveStatusBarHidden = true
        // Keep source visible during entry animation; hide it after animation completes.
        appState.hiddenPreviewSourceID = nil
        appState.activeImagePreviewGallery = gallery
        appState.activeImagePreview = selectedItem
        #endif
    }

    private func makeImagePreviewGallery(for payload: MessageImageTapPayload) -> MessageImagePreviewGallery? {
        MessageImagePreviewGallery.make(
            messages: serverManager.messages,
            selectedSourceID: payload.sourceID,
            sourceFrames: messageImageFrames,
            selectedSourceFrame: payload.sourceFrame,
            selectedLiveSourceFrame: payload.liveSourceFrame
        )
    }
    
    private func handleTopAnchorFrameChange(_ frame: CGRect) {
        guard frame.minY > 0 else { return }
        latestTopAnchorMinY = frame.minY
        
        if isLayoutLockActive, let lockedTop = lockedTopAnchorMinY {
            // Freeze top occupied height during immersive preview.
            topLayoutCompensationY = max(0, lockedTop - frame.minY)
        } else {
            topLayoutCompensationY = 0
        }
        recomputeLayoutCompensation()
    }
    
    private func recomputeLayoutCompensation() {
        messagesLayoutCompensationY = topLayoutCompensationY
    }

    private func updateMessageImageFrames(_ frames: [String: CGRect]) {
        #if os(iOS)
        var nextFrames = frames
        if let activeID = appState.activeImagePreview?.id,
           nextFrames[activeID] == nil,
           let previousFrame = appState.imagePreviewSourceFrames[activeID] {
            nextFrames[activeID] = previousFrame
        }
        guard messageImageFrames != nextFrames || appState.imagePreviewSourceFrames != nextFrames else { return }
        messageImageFrames = nextFrames
        appState.imagePreviewSourceFrames = nextFrames
        #elseif os(macOS)
        var nextFrames = frames
        if let activeID = appState.activeMacImagePreview?.id,
           nextFrames[activeID] == nil,
           let previousFrame = appState.macImagePreviewSourceFrames[activeID] {
            nextFrames[activeID] = previousFrame
        }
        guard messageImageFrames != nextFrames || appState.macImagePreviewSourceFrames != nextFrames else { return }
        messageImageFrames = nextFrames
        appState.macImagePreviewSourceFrames = nextFrames
        #endif
    }
}

#if os(macOS)
private final class MacImagePreviewExportRequest: @unchecked Sendable {
    let id: String
    let originalIndex: Int
    let image: NSImage
    let encodedData: Data?
    let url: URL

    init(id: String, originalIndex: Int, image: NSImage, encodedData: Data?, url: URL) {
        self.id = id
        self.originalIndex = originalIndex
        self.image = image
        self.encodedData = encodedData
        self.url = url
    }
}

private struct MacImagePreviewExportResult: Sendable {
    let id: String
    let originalIndex: Int
    let url: URL
}

private struct MacImagePreviewTransition {
    let fallbackSourceFrameOnScreen: NSRect
    let liveSourceFrame: MessageImageLiveSourceFrame?
    let image: NSImage
}

@MainActor
final class MacMessageImageQuickLookPresenter: NSObject,
                                                   @preconcurrency QLPreviewPanelDataSource,
                                                   @preconcurrency QLPreviewPanelDelegate {
    static let shared = MacMessageImageQuickLookPresenter()

    private var previewItems: [NSURL] = []
    private var transitionsByURL: [URL: MacImagePreviewTransition] = [:]
    private var previewDirectory: URL?
    private var previewGeneration = UUID()
    private var preparationTask: Task<Void, Never>?
    private var isPresenting = false

    override private init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(previewPanelWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    func present(gallery: MessageImagePreviewGallery) {
        guard let selectedItem = gallery.selectedItem else { return }

        preparationTask?.cancel()
        let generation = UUID()
        previewGeneration = generation
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MumbleImagePreview-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            MumbleLogger.general.error("Failed to create Quick Look preview directory: \(error.localizedDescription)")
            return
        }

        let requests = gallery.items.enumerated().map { index, item in
            let pathExtension = Self.previewFileExtension(for: item.encodedData)
            return MacImagePreviewExportRequest(
                id: item.id,
                originalIndex: index,
                image: item.image,
                encodedData: item.encodedData,
                url: directory.appendingPathComponent(
                    String(format: "image-%04d.%@", index + 1, pathExtension)
                )
            )
        }
        guard let selectedRequest = requests.first(where: { $0.id == selectedItem.id }) else { return }
        let selectedSourceFrameOnScreen: NSRect? = selectedItem.sourceFrame

        if let selectedResult = Self.writeEncodedPreviewImage(selectedRequest) {
            activatePreview(
                selectedResult: selectedResult,
                selectedItem: selectedItem,
                sourceFrameOnScreen: selectedSourceFrameOnScreen,
                requests: requests,
                directory: directory
            )
            preparationTask = Task { [weak self] in
                await self?.exportRemainingPreviewImages(
                    requests,
                    excludingID: selectedResult.id,
                    generation: generation
                )
            }
            return
        }

        preparationTask = Task { [weak self] in
            guard let self,
                  let selectedResult = await Self.exportPreviewImage(selectedRequest),
                  !Task.isCancelled,
                  self.previewGeneration == generation else {
                try? FileManager.default.removeItem(at: directory)
                return
            }

            self.activatePreview(
                selectedResult: selectedResult,
                selectedItem: selectedItem,
                sourceFrameOnScreen: selectedSourceFrameOnScreen,
                requests: requests,
                directory: directory
            )
            await self.exportRemainingPreviewImages(
                requests,
                excludingID: selectedResult.id,
                generation: generation
            )
        }
    }

    private func activatePreview(
        selectedResult: MacImagePreviewExportResult,
        selectedItem: MessageImagePreviewItem,
        sourceFrameOnScreen: NSRect?,
        requests: [MacImagePreviewExportRequest],
        directory: URL
    ) {
        let previouslyUsedDirectory = previewDirectory
        previewDirectory = directory

        // Keep the final order and selected index stable from the first frame.
        // Quick Look can start loading the selected URL immediately and does
        // not need to recreate the current preview when other files are ready.
        previewItems = requests.map { $0.url as NSURL }
        transitionsByURL.removeAll(keepingCapacity: true)
        if let sourceFrameOnScreen = selectedItem.liveSourceFrame?() ?? sourceFrameOnScreen {
            transitionsByURL[selectedResult.url.standardizedFileURL] = MacImagePreviewTransition(
                fallbackSourceFrameOnScreen: sourceFrameOnScreen,
                liveSourceFrame: selectedItem.liveSourceFrame,
                image: selectedItem.image
            )
        }

        showPreviewPanel(
            initialIndex: selectedResult.originalIndex,
            resetsDisplayState: true
        )
        if let previouslyUsedDirectory, previouslyUsedDirectory != directory {
            try? FileManager.default.removeItem(at: previouslyUsedDirectory)
        }
    }

    private func exportRemainingPreviewImages(
        _ requests: [MacImagePreviewExportRequest],
        excludingID: String,
        generation: UUID
    ) async {
        for request in requests where request.id != excludingID {
            guard !Task.isCancelled, previewGeneration == generation else { return }
            _ = await Self.exportPreviewImage(request)
        }

        guard !Task.isCancelled, previewGeneration == generation,
              let panel = QLPreviewPanel.shared(),
              panel.currentPreviewItemIndex != requests.first(where: { $0.id == excludingID })?.originalIndex else {
            return
        }
        // Only refresh when the user navigated to an item before its background
        // export completed. The originally selected image is never reloaded.
        panel.refreshCurrentPreviewItem()
    }

    private func showPreviewPanel(initialIndex: Int, resetsDisplayState: Bool) {
        guard let panel = QLPreviewPanel.shared() else { return }
        isPresenting = true

        // Resign any active NSTextView (including chat bubbles with links)
        // before presenting Quick Look so AppKit does not hand panel control
        // to an earlier link in the responder chain.
        for window in [NSApp.keyWindow, NSApp.mainWindow].compactMap({ $0 }) {
            if window.firstResponder is NSTextView {
                window.makeFirstResponder(nil)
            }
        }

        panel.updateController()
        panel.dataSource = self
        panel.delegate = self
        if resetsDisplayState {
            // Do not inherit the zoom/page state from the previously previewed
            // image. Quick Look then opens this image at its default 100% state.
            panel.displayState = nil
        }
        panel.reloadData()
        panel.currentPreviewItemIndex = initialIndex
        panel.makeKeyAndOrderFront(nil)

        if panel.dataSource !== self || panel.delegate !== self {
            panel.dataSource = self
            panel.delegate = self
            panel.reloadData()
            panel.currentPreviewItemIndex = initialIndex
        }
    }

    func handleAcceptsPreviewPanelControl(_ panel: QLPreviewPanel?) -> Bool {
        isPresenting && !previewItems.isEmpty
    }

    func handleBeginPreviewPanelControl(_ panel: QLPreviewPanel?) {
        guard let panel else { return }
        panel.dataSource = self
        panel.delegate = self
    }

    func handleEndPreviewPanelControl(_ panel: QLPreviewPanel?) {
        guard let panel, !isPresenting else { return }
        if panel.dataSource === self {
            panel.dataSource = nil
        }
        if panel.delegate === self {
            panel.delegate = nil
        }
    }

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated {
            handleAcceptsPreviewPanelControl(panel)
        }
    }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            handleBeginPreviewPanelControl(panel)
        }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            handleEndPreviewPanelControl(panel)
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewItems.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard previewItems.indices.contains(index) else { return nil }
        return previewItems[index]
    }

    func previewPanel(
        _ panel: QLPreviewPanel!,
        sourceFrameOnScreenFor item: (any QLPreviewItem)!
    ) -> NSRect {
        guard let transition = transition(for: item) else { return .zero }
        return transition.liveSourceFrame?()
            ?? transition.fallbackSourceFrameOnScreen
    }

    func previewPanel(
        _ panel: QLPreviewPanel!,
        transitionImageFor item: (any QLPreviewItem)!,
        contentRect: UnsafeMutablePointer<NSRect>!
    ) -> Any! {
        guard let transition = transition(for: item) else { return nil }
        let sourceFrame = transition.liveSourceFrame?()
            ?? transition.fallbackSourceFrameOnScreen
        let transitionImage = (transition.image.copy() as? NSImage) ?? transition.image
        transitionImage.size = sourceFrame.size
        contentRect?.pointee = NSRect(origin: .zero, size: sourceFrame.size)
        return transitionImage
    }

    private func transition(for item: (any QLPreviewItem)?) -> MacImagePreviewTransition? {
        guard let url = item?.previewItemURL else { return nil }
        return transitionsByURL[url.standardizedFileURL]
    }

    nonisolated private static func writeEncodedPreviewImage(
        _ request: MacImagePreviewExportRequest
    ) -> MacImagePreviewExportResult? {
        guard let data = request.encodedData else { return nil }
        do {
            // Embedded chat images are already bounded by the server message
            // limit, so this direct write is tiny and avoids two task hops.
            try data.write(to: request.url)
            return MacImagePreviewExportResult(
                id: request.id,
                originalIndex: request.originalIndex,
                url: request.url
            )
        } catch {
            return nil
        }
    }

    nonisolated private static func exportPreviewImage(
        _ request: MacImagePreviewExportRequest
    ) async -> MacImagePreviewExportResult? {
        await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                guard !Task.isCancelled,
                      let data = request.encodedData ?? previewJPEGData(from: request.image) else { return nil }
                do {
                    try data.write(to: request.url, options: .atomic)
                    return MacImagePreviewExportResult(
                        id: request.id,
                        originalIndex: request.originalIndex,
                        url: request.url
                    )
                } catch {
                    return nil
                }
            }
        }.value
    }

    nonisolated private static func previewFileExtension(for data: Data?) -> String {
        guard let data,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let typeIdentifier = CGImageSourceGetType(source),
              let type = UTType(typeIdentifier as String),
              let pathExtension = type.preferredFilenameExtension else {
            return "jpg"
        }
        return pathExtension
    }

    nonisolated private static func previewJPEGData(from image: NSImage) -> Data? {
        var proposedRect = CGRect(origin: .zero, size: image.size)
        guard let sourceImage = image.cgImage(
            forProposedRect: &proposedRect,
            context: nil,
            hints: nil
        ) else {
            return nil
        }

        let sourceMaxDimension = CGFloat(max(sourceImage.width, sourceImage.height))
        let ratio = min(3072 / max(sourceMaxDimension, 1), 1)
        let width = max(1, Int(floor(CGFloat(sourceImage.width) * ratio)))
        let height = max(1, Int(floor(CGFloat(sourceImage.height) * ratio)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return nil
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(sourceImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let renderedImage = context.makeImage() else { return nil }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let properties = [
            kCGImageDestinationLossyCompressionQuality: CGFloat(0.92)
        ] as CFDictionary
        CGImageDestinationAddImage(destination, renderedImage, properties)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    @objc
    private func previewPanelWillClose(_ notification: Notification) {
        guard let closingPanel = notification.object as? QLPreviewPanel,
              closingPanel === QLPreviewPanel.shared() else { return }

        isPresenting = false
        preparationTask?.cancel()
        preparationTask = nil
        let closingGeneration = UUID()
        previewGeneration = closingGeneration

        // Quick Look asks for the source frame and transition image while its
        // close animation is running. Keep both alive until that native zoom
        // transition has had enough time to finish.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, self.previewGeneration == closingGeneration else { return }
            self.cleanupPreviewDirectory()
        }
    }

    private func cleanupPreviewDirectory() {
        if let previewDirectory {
            try? FileManager.default.removeItem(at: previewDirectory)
        }
        previewDirectory = nil
        previewItems = []
        transitionsByURL = [:]
    }
}

/// macOS 图片预览 overlay：全窗口覆盖，支持触控板/鼠标缩放，双击还原，Esc 关闭
struct MacImagePreviewOverlay: View {
    let item: MessageImagePreviewItem
    let liveSourceFrame: CGRect?
    let onEntryAnimationCompleted: () -> Void
    let onDismissWillStart: () -> Void
    let onDismiss: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    
    @State private var backgroundFade: Double = 0.0
    @State private var transitionScale: CGFloat = 1.0
    @State private var transitionOffset: CGSize = .zero
    @State private var scale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var dragBaseOffset: CGSize = .zero
    @State private var isAnimatingDismiss = false
    @State private var didNotifyEntryAnimationCompleted = false
    
    private var isZoomed: Bool {
        scale > 1.01
    }
    
    private var transitionCompositeScale: CGFloat {
        transitionScale * scale
    }
    
    private var effectiveOffset: CGSize {
        CGSize(
            width: transitionOffset.width + offset.width,
            height: transitionOffset.height + offset.height
        )
    }

    private var currentSourceFrame: CGRect? {
        liveSourceFrame ?? item.sourceFrame
    }
    
    @ViewBuilder
    private var closeButtonLabel: some View {
        let iconTint = colorScheme == .light ? Color.white.opacity(0.86) : Color.white.opacity(0.92)
        let glassTint = colorScheme == .light ? Color.black.opacity(0.10) : Color.white.opacity(0.08)
        
        Image(systemName: "xmark")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(iconTint)
            .frame(width: 38, height: 38)
            .contentShape(Circle())
            .modifier(MacPreviewCloseButtonGlassModifier(glassTint: glassTint))
    }
    
    private func resetToDefault(animated: Bool) {
        let updates = {
            scale = 1.0
            offset = .zero
            dragBaseOffset = .zero
        }
        if animated {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                updates()
            }
        } else {
            updates()
        }
    }
    
    private func clampedBaseOffset(
        _ proposed: CGSize,
        targetRect: CGRect,
        containerSize: CGSize,
        scale: CGFloat
    ) -> CGSize {
        guard scale > 1.01 else { return .zero }
        let scaledWidth = targetRect.width * transitionScale * scale
        let scaledHeight = targetRect.height * transitionScale * scale
        let maxX = max((scaledWidth - containerSize.width) * 0.5, 0)
        let maxY = max((scaledHeight - containerSize.height) * 0.5, 0)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }
    
    private func resistedBaseOffset(
        _ proposed: CGSize,
        targetRect: CGRect,
        containerSize: CGSize,
        scale: CGFloat
    ) -> CGSize {
        let scaledWidth = targetRect.width * transitionScale * scale
        let scaledHeight = targetRect.height * transitionScale * scale
        let maxX = max((scaledWidth - containerSize.width) * 0.5, 0)
        let maxY = max((scaledHeight - containerSize.height) * 0.5, 0)
        
        func rubberBand(_ value: CGFloat, limit: CGFloat) -> CGFloat {
            let absValue = abs(value)
            let sign: CGFloat = value >= 0 ? 1 : -1
            guard absValue > limit else { return value }
            let overflow = absValue - limit
            let resistedOverflow = overflow * 0.30
            return sign * (limit + resistedOverflow)
        }
        
        guard scale > 1.01 else { return .zero }
        return CGSize(
            width: rubberBand(proposed.width, limit: maxX),
            height: rubberBand(proposed.height, limit: maxY)
        )
    }
    
    private func zoomOffsetKeepingAnchor(
        anchor: CGPoint,
        imageCenter: CGPoint,
        currentOffset: CGSize,
        oldScale: CGFloat,
        newScale: CGFloat
    ) -> CGSize {
        guard oldScale > 0.0001 else { return currentOffset }
        let currentCenter = CGPoint(
            x: imageCenter.x + currentOffset.width,
            y: imageCenter.y + currentOffset.height
        )
        let vector = CGPoint(
            x: anchor.x - currentCenter.x,
            y: anchor.y - currentCenter.y
        )
        let ratio = newScale / oldScale
        return CGSize(
            width: currentOffset.width - vector.x * (ratio - 1.0),
            height: currentOffset.height - vector.y * (ratio - 1.0)
        )
    }
    
    private func toggleZoom(at location: CGPoint, targetRect: CGRect, containerSize: CGSize) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
            if isZoomed {
                resetToDefault(animated: false)
            } else {
                let newScale: CGFloat = 2.5
                let imageCenter = CGPoint(x: targetRect.midX, y: targetRect.midY)
                let proposed = zoomOffsetKeepingAnchor(
                    anchor: location,
                    imageCenter: imageCenter,
                    currentOffset: offset,
                    oldScale: scale,
                    newScale: newScale
                )
                let bounded = clampedBaseOffset(
                    proposed,
                    targetRect: targetRect,
                    containerSize: containerSize,
                    scale: newScale
                )
                scale = newScale
                offset = bounded
                dragBaseOffset = bounded
            }
        }
    }
    
    private func fittedRect(in containerSize: CGSize) -> CGRect {
        let availableWidth = max(containerSize.width * 0.92, 1)
        let availableHeight = max(containerSize.height * 0.92, 1)
        let imageSize = item.image.size
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGRect(
                x: (containerSize.width - availableWidth) * 0.5,
                y: (containerSize.height - availableHeight) * 0.5,
                width: availableWidth,
                height: availableHeight
            )
        }
        
        let widthScale = availableWidth / imageSize.width
        let heightScale = availableHeight / imageSize.height
        let fitScale = min(widthScale, heightScale)
        let width = imageSize.width * fitScale
        let height = imageSize.height * fitScale
        let x = (containerSize.width - width) * 0.5
        let y = (containerSize.height - height) * 0.5
        return CGRect(x: x, y: y, width: width, height: height)
    }
    
    private func initialTransition(for targetRect: CGRect, in containerFrame: CGRect) -> (scale: CGFloat, offset: CGSize) {
        guard let source = currentSourceFrame,
              source.width > 0,
              source.height > 0 else {
            return (0.95, .zero)
        }
        let sourceCenterGlobal = CGPoint(x: source.midX, y: source.midY)
        let sourceCenter = CGPoint(
            x: sourceCenterGlobal.x - containerFrame.minX,
            y: sourceCenterGlobal.y - containerFrame.minY
        )
        let targetCenter = CGPoint(x: targetRect.midX, y: targetRect.midY)
        let offset = CGSize(width: sourceCenter.x - targetCenter.x, height: sourceCenter.y - targetCenter.y)
        let scale = min(max(source.width / targetRect.width, 0.1), 1.0)
        return (scale, offset)
    }

    private func updateDismissTargetIfNeeded(targetRect: CGRect, containerFrame: CGRect) {
        guard isAnimatingDismiss, !isZoomed else { return }
        let latest = initialTransition(for: targetRect, in: containerFrame)
        withAnimation(.interactiveSpring(response: 0.18, dampingFraction: 0.96, blendDuration: 0.02)) {
            transitionScale = latest.scale
            transitionOffset = latest.offset
            resetToDefault(animated: false)
        }
    }
    
    private func applyEntryAnimation(targetRect: CGRect, containerFrame: CGRect) {
        let initial = initialTransition(for: targetRect, in: containerFrame)
        backgroundFade = 0
        transitionScale = initial.scale
        transitionOffset = initial.offset
        resetToDefault(animated: false)
        didNotifyEntryAnimationCompleted = false
        
        withAnimation(.easeInOut(duration: 0.20)) {
            backgroundFade = 1.0
        }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
            transitionScale = 1.0
            transitionOffset = .zero
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            guard !isAnimatingDismiss, !didNotifyEntryAnimationCompleted else { return }
            didNotifyEntryAnimationCompleted = true
            onEntryAnimationCompleted()
        }
    }
    
    private func dismissAnimated(targetRect: CGRect, containerFrame: CGRect) {
        guard !isAnimatingDismiss else { return }
        isAnimatingDismiss = true
        onDismissWillStart()
        
        withAnimation(.easeInOut(duration: 0.20)) {
            backgroundFade = 0
        }
        
        if !isZoomed {
            let initial = initialTransition(for: targetRect, in: containerFrame)
            withAnimation(.spring(response: 0.30, dampingFraction: 0.90)) {
                transitionScale = initial.scale
                transitionOffset = initial.offset
                resetToDefault(animated: false)
            }
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) {
            onDismiss()
        }
    }
    
    var body: some View {
        GeometryReader { geo in
            let containerFrame = geo.frame(in: .global)
            let targetRect = fittedRect(in: geo.size)
            let containerSize = geo.size
            
            ZStack {
                // 半透明背景，点击空白区域关闭
                Color.black.opacity(0.88 * backgroundFade)
                    .ignoresSafeArea()
                    .onTapGesture { dismissAnimated(targetRect: targetRect, containerFrame: containerFrame) }
                
                // 可缩放、可拖拽的图片
                Image(platformImage: item.image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: targetRect.width, height: targetRect.height)
                    .position(x: targetRect.midX, y: targetRect.midY)
                    .scaleEffect(transitionCompositeScale)
                    .offset(effectiveOffset)
                    // 鼠标按住拖拽平移（放大后移动图片）
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                guard isZoomed else { return }
                                let proposed = CGSize(
                                    width: dragBaseOffset.width + value.translation.width,
                                    height: dragBaseOffset.height + value.translation.height
                                )
                                offset = resistedBaseOffset(
                                    proposed,
                                    targetRect: targetRect,
                                    containerSize: containerSize,
                                    scale: scale
                                )
                            }
                            .onEnded { _ in
                                let bounded = clampedBaseOffset(
                                    offset,
                                    targetRect: targetRect,
                                    containerSize: containerSize,
                                    scale: scale
                                )
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                    offset = bounded
                                }
                                dragBaseOffset = bounded
                            }
                    )
                    // 双击：放大 2.5x ↔ 还原 1x（鼠标/触控板轻点）
                    .highPriorityGesture(
                        SpatialTapGesture(count: 2, coordinateSpace: .local)
                            .onEnded { value in
                                toggleZoom(at: value.location, targetRect: targetRect, containerSize: containerSize)
                            }
                    )
                    .background(
                        MacTrackpadGestureBridge(
                            onMagnifyDelta: { delta, location in
                                // NSMagnificationGestureRecognizer provides incremental delta.
                                let imageCenter = CGPoint(x: targetRect.midX, y: targetRect.midY)
                                let factor = max(0.2, 1.0 + delta)
                                let proposedScale = min(max(scale * factor, 0.5), 5.0)
                                let proposedOffset = zoomOffsetKeepingAnchor(
                                    anchor: location,
                                    imageCenter: imageCenter,
                                    currentOffset: offset,
                                    oldScale: scale,
                                    newScale: proposedScale
                                )
                                let bounded = resistedBaseOffset(
                                    proposedOffset,
                                    targetRect: targetRect,
                                    containerSize: containerSize,
                                    scale: proposedScale
                                )
                                scale = proposedScale
                                offset = bounded
                                dragBaseOffset = bounded
                            },
                            onMagnifyEnded: {
                                if scale < 1.0 {
                                    resetToDefault(animated: true)
                                } else {
                                    let bounded = clampedBaseOffset(
                                        offset,
                                        targetRect: targetRect,
                                        containerSize: containerSize,
                                        scale: scale
                                    )
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                        offset = bounded
                                    }
                                    dragBaseOffset = bounded
                                }
                            },
                            onPanDelta: { delta in
                                guard isZoomed else { return }
                                let proposed = CGSize(
                                    width: offset.width + delta.width,
                                    height: offset.height + delta.height
                                )
                                let bounded = resistedBaseOffset(
                                    proposed,
                                    targetRect: targetRect,
                                    containerSize: containerSize,
                                    scale: scale
                                )
                                offset = bounded
                                dragBaseOffset = bounded
                            }
                        )
                        .frame(width: 0, height: 0)
                    )
                
                // 右上角关闭按钮
                VStack {
                    HStack {
                        Spacer()
                        Button(action: { dismissAnimated(targetRect: targetRect, containerFrame: containerFrame) }) {
                            closeButtonLabel
                        }
                        .buttonStyle(.plain)
                        .padding(16)
                    }
                    Spacer()
                }
            }
            .onAppear {
                applyEntryAnimation(targetRect: targetRect, containerFrame: containerFrame)
            }
            .onChange(of: liveSourceFrame) { _, _ in
                updateDismissTargetIfNeeded(targetRect: targetRect, containerFrame: containerFrame)
            }
            .onExitCommand { dismissAnimated(targetRect: targetRect, containerFrame: containerFrame) } // Esc 键关闭
        }
        .allowsHitTesting(!isAnimatingDismiss)
    }
}

private struct MacPreviewCloseButtonGlassModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let glassTint: Color
    
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .background(Circle().fill(colorScheme == .dark ? Color.black.opacity(0.15) : Color.white.opacity(0.15)))
                .glassEffect(.clear.interactive().tint(glassTint), in: .circle)
                .shadow(
                    color: colorScheme == .light ? .black.opacity(0.10) : .black.opacity(0.18),
                    radius: colorScheme == .light ? 8 : 6,
                    x: 0,
                    y: 2
                )
        } else {
            content
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle()
                        .fill(colorScheme == .light ? Color.black.opacity(0.05) : Color.white.opacity(0.05))
                )
                .shadow(
                    color: colorScheme == .light ? .black.opacity(0.08) : .black.opacity(0.16),
                    radius: colorScheme == .light ? 6 : 5,
                    x: 0,
                    y: 2
                )
        }
    }
}

private struct MacTrackpadGestureBridge: NSViewRepresentable {
    let onMagnifyDelta: (CGFloat, CGPoint) -> Void
    let onMagnifyEnded: () -> Void
    let onPanDelta: (CGSize) -> Void
    
    @MainActor
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.wantsLayer = false
        return view
    }
    
    @MainActor
    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attachIfNeeded(hostView: nsView)
    }
    
    @MainActor
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }
    
    @MainActor
    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }
    
    @MainActor
    final class Coordinator: NSObject {
        var parent: MacTrackpadGestureBridge
        private weak var attachedContentView: NSView?
        private var scrollMonitor: Any?
        private var magnifyRecognizer: NSMagnificationGestureRecognizer?
        
        init(parent: MacTrackpadGestureBridge) {
            self.parent = parent
        }
        
        func attachIfNeeded(hostView: NSView) {
            guard let window = hostView.window, let contentView = window.contentView else { return }
            guard attachedContentView !== contentView else { return }
            detach()
            let recognizer = NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnify(_:)))
            recognizer.delaysPrimaryMouseButtonEvents = false
            contentView.addGestureRecognizer(recognizer)
            magnifyRecognizer = recognizer
            attachedContentView = contentView
            installScrollMonitor()
        }
        
        func detach() {
            if let attachedContentView, let recognizer = magnifyRecognizer {
                attachedContentView.removeGestureRecognizer(recognizer)
            }
            attachedContentView = nil
            magnifyRecognizer = nil
            if let monitor = scrollMonitor {
                NSEvent.removeMonitor(monitor)
            }
            scrollMonitor = nil
        }
        
        private func installScrollMonitor() {
            guard scrollMonitor == nil else { return }
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self else { return event }
                guard self.attachedContentView?.window?.isKeyWindow == true else { return event }
                guard event.hasPreciseScrollingDeltas else { return event }
                let dx = event.scrollingDeltaX
                let dy = event.scrollingDeltaY
                guard abs(dx) > 0.01 || abs(dy) > 0.01 else { return event }
                self.parent.onPanDelta(CGSize(width: dx, height: dy))
                return nil
            }
        }
        
        @objc
        private func handleMagnify(_ recognizer: NSMagnificationGestureRecognizer) {
            let delta = recognizer.magnification
            if abs(delta) > 0.0001 {
                let contentView = attachedContentView ?? recognizer.view
                let rawLocation = recognizer.location(in: contentView)
                parent.onMagnifyDelta(delta, rawLocation)
                recognizer.magnification = 0
            }
            switch recognizer.state {
            case .ended, .cancelled, .failed:
                parent.onMagnifyEnded()
            default:
                break
            }
        }
    }
}
#endif

// MARK: - 4. 消息列表 (Dynamic Content)
#if os(macOS)
@MainActor
private final class MacChatInteractionTracker: ObservableObject {
    weak var containerView: NSView?
    weak var inputBarView: NSView?
}
private typealias ChatInteractionTracker = MacChatInteractionTracker

private struct MacChatInputBarAnchor: NSViewRepresentable {
    let tracker: MacChatInteractionTracker

    func makeNSView(context: Context) -> PassthroughAnchorNSView {
        let view = PassthroughAnchorNSView(frame: .zero)
        tracker.inputBarView = view
        return view
    }

    func updateNSView(_ nsView: PassthroughAnchorNSView, context: Context) {
        if tracker.inputBarView !== nsView {
            tracker.inputBarView = nsView
        }
    }

    final class PassthroughAnchorNSView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct MacChatBackgroundClickMonitor: NSViewRepresentable {
    let tracker: MacChatInteractionTracker
    let onDismissBackgroundInteraction: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(tracker: tracker, onDismissBackgroundInteraction: onDismissBackgroundInteraction)
    }

    func makeNSView(context: Context) -> PassthroughContainerNSView {
        let view = PassthroughContainerNSView(frame: .zero)
        tracker.containerView = view
        context.coordinator.installMonitorIfNeeded()
        return view
    }

    func updateNSView(_ nsView: PassthroughContainerNSView, context: Context) {
        if tracker.containerView !== nsView {
            tracker.containerView = nsView
        }
        context.coordinator.tracker = tracker
        context.coordinator.onDismissBackgroundInteraction = onDismissBackgroundInteraction
        context.coordinator.installMonitorIfNeeded()
    }

    static func dismantleNSView(_ nsView: PassthroughContainerNSView, coordinator: Coordinator) {
        coordinator.removeMonitor()
    }

    final class PassthroughContainerNSView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator {
        var tracker: MacChatInteractionTracker
        var onDismissBackgroundInteraction: () -> Void
        private var mouseDownMonitor: Any?

        init(tracker: MacChatInteractionTracker, onDismissBackgroundInteraction: @escaping () -> Void) {
            self.tracker = tracker
            self.onDismissBackgroundInteraction = onDismissBackgroundInteraction
        }

        func installMonitorIfNeeded() {
            guard mouseDownMonitor == nil else { return }
            mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.handleLeftMouseDown(event)
                return event
            }
        }

        func removeMonitor() {
            if let mouseDownMonitor {
                NSEvent.removeMonitor(mouseDownMonitor)
                self.mouseDownMonitor = nil
            }
        }

        private func handleLeftMouseDown(_ event: NSEvent) {
            guard let containerView = tracker.containerView,
                  let window = containerView.window,
                  event.window === window else { return }

            let locationInContainer = containerView.convert(event.locationInWindow, from: nil)
            guard containerView.bounds.contains(locationInContainer) else { return }

            if let inputBarView = tracker.inputBarView,
               inputBarView.window === window {
                let locationInInput = inputBarView.convert(event.locationInWindow, from: nil)
                if inputBarView.bounds.contains(locationInInput) {
                    return
                }
            }

            if let hitView = window.contentView?.hitTest(event.locationInWindow),
               Self.isMessageTextOrScrollerView(hitView) {
                return
            }

            if let activeTextView = window.firstResponder as? NSTextView {
                activeTextView.setSelectedRange(NSRange(location: 0, length: 0))
            }
            if window.firstResponder !== window {
                window.makeFirstResponder(nil)
            }
            onDismissBackgroundInteraction()
        }

        private static func isMessageTextOrScrollerView(_ view: NSView) -> Bool {
            var current: NSView? = view
            while let candidate = current {
                if candidate is MessageNSTextView || candidate is NSScroller {
                    return true
                }
                current = candidate.superview
            }
            return false
        }
    }
}
#else
@MainActor
private final class IOSChatInteractionTracker: ObservableObject {
    weak var inputBarView: UIView?
}
private typealias ChatInteractionTracker = IOSChatInteractionTracker

private struct IOSChatInputBarAnchor: UIViewRepresentable {
    let tracker: IOSChatInteractionTracker

    func makeUIView(context: Context) -> PassthroughAnchorUIView {
        let view = PassthroughAnchorUIView(frame: .zero)
        view.isUserInteractionEnabled = false
        tracker.inputBarView = view
        return view
    }

    func updateUIView(_ uiView: PassthroughAnchorUIView, context: Context) {
        if tracker.inputBarView !== uiView {
            tracker.inputBarView = uiView
        }
    }

    final class PassthroughAnchorUIView: UIView {}
}

private struct IOSChatBackgroundTapDismissBridge: UIViewRepresentable {
    let tracker: IOSChatInteractionTracker
    let onDismissBackgroundInteraction: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(tracker: tracker, onDismissBackgroundInteraction: onDismissBackgroundInteraction)
    }

    func makeUIView(context: Context) -> PassthroughContainerUIView {
        let view = PassthroughContainerUIView(frame: .zero)
        view.isUserInteractionEnabled = false
        context.coordinator.hostView = view
        context.coordinator.attachIfNeeded()
        return view
    }

    func updateUIView(_ uiView: PassthroughContainerUIView, context: Context) {
        context.coordinator.hostView = uiView
        context.coordinator.tracker = tracker
        context.coordinator.onDismissBackgroundInteraction = onDismissBackgroundInteraction
        context.coordinator.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: PassthroughContainerUIView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class PassthroughContainerUIView: UIView {}

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var hostView: UIView?
        var tracker: IOSChatInteractionTracker
        var onDismissBackgroundInteraction: () -> Void
        private weak var attachedView: UIView?
        private lazy var tapRecognizer: UITapGestureRecognizer = {
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap))
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            return recognizer
        }()

        init(tracker: IOSChatInteractionTracker, onDismissBackgroundInteraction: @escaping () -> Void) {
            self.tracker = tracker
            self.onDismissBackgroundInteraction = onDismissBackgroundInteraction
        }

        func attachIfNeeded() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let hostView = self.hostView, let target = hostView.superview else { return }
                guard self.attachedView !== target else { return }
                self.detach()
                target.addGestureRecognizer(self.tapRecognizer)
                self.attachedView = target
            }
        }

        func detach() {
            if let attachedView {
                attachedView.removeGestureRecognizer(tapRecognizer)
            }
            attachedView = nil
        }

        @objc private func handleBackgroundTap() {
            onDismissBackgroundInteraction()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let hostView else { return false }
            let locationInHost = touch.location(in: hostView)
            guard hostView.bounds.contains(locationInHost) else { return false }

            if let inputBarView = tracker.inputBarView,
               inputBarView.window === hostView.window {
                let locationInInput = touch.location(in: inputBarView)
                if inputBarView.bounds.contains(locationInInput) {
                    return false
                }
            }

            if let touchedView = touch.view, Self.isInteractiveOrMessageView(touchedView) {
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        private static func isInteractiveOrMessageView(_ view: UIView) -> Bool {
            var current: UIView? = view
            while let candidate = current {
                if candidate is MessageUITextView ||
                    candidate is UITextView ||
                    candidate is UITextField ||
                    candidate is UIControl {
                    return true
                }
                current = candidate.superview
            }
            return false
        }
    }
}
#endif

// 这个视图负责监听数据变化和 UI 刷新
struct MessagesList: View {
    let serverManager: ServerModelManager
    let isSplitLayout: Bool
    let layoutCompensationY: CGFloat
    let hiddenPreviewSourceID: String?
    let tracksThumbnailFrames: Bool
    @Environment(\.colorScheme) private var colorScheme
    
    // 回调函数
    let onPreviewRequest: (MessageImageTapPayload) -> Void
    let onThumbnailFramesChanged: ([String: CGRect]) -> Void
    let onTopAnchorFrameChanged: (CGRect) -> Void
    let onImageSelected: (PlatformImage) async -> Void
    
    @State private var newMessage = ""
    @FocusState private var isTextFieldFocused: Bool
    @StateObject private var interactionTracker = ChatInteractionTracker()
    @State private var isDragTargeted = false
    @State private var cachedRenderBlocks: [RenderBlock] = []
    @State private var pendingAutoScrollWorkItem: DispatchWorkItem?
    @State private var autoScrollGeneration = 0
    @State private var messageContentHeight: CGFloat = 0
    @State private var messageViewportHeight: CGFloat = 0
    @State private var isPinnedToBottom = true
    @State private var hasAppliedInitialLayoutScroll = false
    @State private var lastObservedMessageCount = 0
    private let topID = "topOfMessages"
    private let bottomID = "bottomOfMessages"
    private let scrollCoordinateSpaceName = "MessagesListScrollView"

    private struct SenderIdentity {
        let key: String
        let displayName: String
    }

    private struct SenderMessageRun: Identifiable {
        let id: String
        let type: ChatMessageType
        let displayName: String
        let isSentBySelf: Bool
        let avatar: PlatformImage?
        let messages: [ChatMessage]
    }

    private enum RenderBlockKind {
        case senderRun(SenderMessageRun)
        case notification(ChatMessage)
    }

    private struct RenderBlock: Identifiable {
        let id: String
        let kind: RenderBlockKind
    }
    
    var body: some View {
        ZStack(alignment: .bottom) {
            // 消息列表
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: {
                        #if os(macOS)
                        return CGFloat(10)
                        #else
                        return CGFloat(16)
                        #endif
                    }(), pinnedViews: [.sectionHeaders]) {
                        Color.clear
                            .frame(height: 0)
                            .id(topID)

                        ForEach(cachedRenderBlocks) { block in
                            switch block.kind {
                            case .notification(let message):
                                NotificationMessageView(message: message)
                            case .senderRun(let run):
                                Section {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ForEach(run.messages.indices, id: \.self) { index in
                                            let message = run.messages[index]
                                            switch run.type {
                                            case .userMessage:
                                                MessageBubbleView(
                                                    message: message,
                                                    onImageTap: onPreviewRequest,
                                                    hiddenPreviewSourceID: hiddenPreviewSourceID,
                                                    tracksThumbnailFrames: tracksThumbnailFrames,
                                                    showSenderName: false,
                                                    showTimestamp: shouldShowTimestamp(in: run.messages, index: index)
                                                )
                                                .equatable()
                                            case .privateMessage:
                                                PrivateMessageBubbleView(
                                                    message: message,
                                                    onImageTap: onPreviewRequest,
                                                    hiddenPreviewSourceID: hiddenPreviewSourceID,
                                                    tracksThumbnailFrames: tracksThumbnailFrames,
                                                    showSenderLabel: false,
                                                    showTimestamp: shouldShowTimestamp(in: run.messages, index: index)
                                                )
                                                .equatable()
                                            case .notification:
                                                NotificationMessageView(message: message)
                                                    .equatable()
                                            }
                                        }
                                    }
                                    .padding(.top, -3)
                                } header: {
                                    SenderStickyHeaderView(
                                        title: run.displayName,
                                        isSentBySelf: run.isSentBySelf,
                                        avatar: run.avatar
                                    )
                                }
                            }
                        }
                        Color.clear
                            .frame(height: 1)
                            .padding(.bottom, 4)
                            .background(
                                GeometryReader { geo in
                                    Color.clear.preference(
                                        key: MessageListBottomFramePreferenceKey.self,
                                        value: geo.frame(in: .named(scrollCoordinateSpaceName))
                                    )
                                }
                            )
                            .id(bottomID)
                    }
                    .padding(.top, {
                        #if os(macOS)
                        return isSplitLayout ? CGFloat(20) : CGFloat(16)
                        #else
                        return CGFloat(16)
                        #endif
                    }())
                    .padding(.horizontal, UIConstants.Spacing.paneHorizontalPadding)
                    .offset(y: layoutCompensationY)
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: MessageListContentHeightPreferenceKey.self,
                                value: geo.size.height
                            )
                        }
                    )
                }
                .coordinateSpace(name: scrollCoordinateSpaceName)
                #if os(macOS)
                .modifier(ChannelTopScrollEdgeModifier(
                    alwaysTransparent: isSplitLayout,
                    hasContent: !cachedRenderBlocks.isEmpty
                ))
                // A macOS TabView gives each tab its own framed content area.
                // Keep compact chat rows inside that area instead of drawing
                // over the native tab chrome; split layout keeps its existing
                // edge-to-edge scroll rendering.
                .scrollClipDisabled(isSplitLayout)
                #else
                .modifier(ChannelTopScrollEdgeModifier(
                    alwaysTransparent: isSplitLayout,
                    hasContent: !cachedRenderBlocks.isEmpty
                ))
                .scrollClipDisabled(true)
                #endif
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: MessageListViewportHeightPreferenceKey.self,
                            value: geo.size.height
                        )
                    }
                )
                .safeAreaInset(edge: .bottom) {
                    TextInputBar(
                        text: $newMessage,
                        isFocused: $isTextFieldFocused,
                        interactionTracker: interactionTracker,
                        onSendText: sendTextMessage,
                        onSendImage: { image in
                            isTextFieldFocused = false
                            await onImageSelected(image)
                        }
                    )
                    .background(.clear)
                }
                .scrollDismissesKeyboard(.interactively)
                .onReceive(serverManager.$messages) { messages in
                    let shouldFollowNewMessages = isPinnedToBottom || !messageContentNeedsScrolling || !hasAppliedInitialLayoutScroll
                    let newMessages: ArraySlice<ChatMessage> = messages.count > lastObservedMessageCount
                        ? messages.suffix(messages.count - lastObservedMessageCount)
                        : []
                    let hasNewSelfAuthoredMessage = newMessages.contains { message in
                        message.isSentBySelf && message.type != .notification
                    }

                    rebuildRenderBlocks(from: messages, reason: "messages_changed")
                    lastObservedMessageCount = messages.count

                    if messages.isEmpty {
                        hasAppliedInitialLayoutScroll = false
                        pendingAutoScrollWorkItem?.cancel()
                        pendingAutoScrollWorkItem = nil
                        return
                    }

                    if !hasAppliedInitialLayoutScroll {
                        applyInitialLayoutScrollIfReady(proxy: proxy)
                    } else if shouldFollowNewMessages || hasNewSelfAuthoredMessage {
                        scheduleAutoScrollToBottom(proxy: proxy, requiresPinnedToBottom: !hasNewSelfAuthoredMessage)
                    }
                }
                .onChange(of: isTextFieldFocused) { _, focused in
                    if focused {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
                            scrollToBottom(proxy: proxy)
                        }
                    }
                }
                .onAppear {
                    rebuildRenderBlocks(from: serverManager.messages, reason: "list_appear")
                    lastObservedMessageCount = serverManager.messages.count
                    applyInitialLayoutScrollIfReady(proxy: proxy)
                }
                .onPreferenceChange(MessageListContentHeightPreferenceKey.self) { height in
                    messageContentHeight = height
                    applyInitialLayoutScrollIfReady(proxy: proxy)
                }
                .onPreferenceChange(MessageListViewportHeightPreferenceKey.self) { height in
                    messageViewportHeight = height
                    updatePinnedToBottomState()
                    applyInitialLayoutScrollIfReady(proxy: proxy)
                }
                .onPreferenceChange(MessageListBottomFramePreferenceKey.self) { frame in
                    updatePinnedToBottomState(bottomFrame: frame)
                }
                .onDisappear {
                    pendingAutoScrollWorkItem?.cancel()
                    pendingAutoScrollWorkItem = nil
                }
                #if os(iOS)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    if isPinnedToBottom {
                        scheduleAutoScrollToBottom(proxy: proxy, requiresPinnedToBottom: true)
                    }
                }
                #else
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if isPinnedToBottom {
                        scheduleAutoScrollToBottom(proxy: proxy, requiresPinnedToBottom: true)
                    }
                }
                #endif
            }
        }
        #if os(macOS)
        .background(
            MacChatBackgroundClickMonitor(tracker: interactionTracker) {
                if isTextFieldFocused {
                    isTextFieldFocused = false
                }
            }
        )
        #else
        .background(
            IOSChatBackgroundTapDismissBridge(tracker: interactionTracker) {
                if isTextFieldFocused {
                    isTextFieldFocused = false
                }
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder),
                    to: nil,
                    from: nil,
                    for: nil
                )
            }
        )
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: MessageTopAnchorFramePreferenceKey.self,
                    value: geo.frame(in: .global)
                )
            }
        )
        #endif
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: isTextFieldFocused)
        
        // 拖拽逻辑
        .onDrop(of: [.image], isTargeted: $isDragTargeted) { providers in
            handleDrop(providers: providers)
        }
        .onPreferenceChange(MessageThumbnailFramePreferenceKey.self) { frames in
            guard tracksThumbnailFrames else { return }
            onThumbnailFramesChanged(frames)
        }
        .onChange(of: tracksThumbnailFrames) { _, isTracking in
            if !isTracking {
                onThumbnailFramesChanged([:])
            }
        }
        #if os(iOS)
        .onPreferenceChange(MessageTopAnchorFramePreferenceKey.self) { frame in
            onTopAnchorFrameChanged(frame)
        }
        #endif
    }
    
    // MARK: - Logic Helpers
    private func buildRenderBlocks(from messages: [ChatMessage]) -> [RenderBlock] {
        var blocks: [RenderBlock] = []
        var pendingRunMessages: [ChatMessage] = []
        var pendingRunType: ChatMessageType = .userMessage
        var pendingRunIdentity: SenderIdentity?
        var pendingRunIsSentBySelf = false

        func flushPendingRun() {
            guard let identity = pendingRunIdentity, !pendingRunMessages.isEmpty else { return }
            let runID = "run-\(pendingRunMessages[0].id.uuidString)"
            let senderSession = pendingRunMessages.first?.senderSession
            let run = SenderMessageRun(
                id: runID,
                type: pendingRunType,
                displayName: identity.displayName,
                isSentBySelf: pendingRunIsSentBySelf,
                avatar: serverManager.avatarImage(for: senderSession),
                messages: pendingRunMessages
            )
            blocks.append(RenderBlock(id: runID, kind: .senderRun(run)))
            pendingRunMessages.removeAll(keepingCapacity: true)
            pendingRunIdentity = nil
        }

        for message in messages {
            switch message.type {
            case .notification:
                flushPendingRun()
                let blockID = "notification-\(message.id.uuidString)"
                blocks.append(RenderBlock(id: blockID, kind: .notification(message)))
            case .userMessage, .privateMessage:
                let identity = senderIdentity(for: message)
                if let pending = pendingRunIdentity, pending.key == identity.key {
                    pendingRunMessages.append(message)
                } else {
                    flushPendingRun()
                    pendingRunIdentity = identity
                    pendingRunType = message.type
                    pendingRunIsSentBySelf = message.isSentBySelf
                    pendingRunMessages = [message]
                }
            }
        }

        flushPendingRun()
        return blocks
    }

    private func rebuildRenderBlocks(from messages: [ChatMessage], reason: String) {
        let start = CACurrentMediaTime()
        let blocks = buildRenderBlocks(from: messages)
        cachedRenderBlocks = blocks

        let elapsedMs = (CACurrentMediaTime() - start) * 1000.0
        if elapsedMs >= 1.0 || messages.count >= 80 {
            MumbleLogger.ui.debug(
                "PERF message_render_blocks reason=\(reason) messages=\(messages.count) blocks=\(blocks.count) elapsed_ms=\(String(format: "%.2f", elapsedMs))"
            )
        }
    }

    private var hasMeasuredMessageLayout: Bool {
        messageContentHeight > 0 && messageViewportHeight > 0
    }

    private var messageContentNeedsScrolling: Bool {
        guard hasMeasuredMessageLayout else { return false }
        return messageContentHeight > messageViewportHeight + 1
    }

    private func updatePinnedToBottomState(bottomFrame: CGRect? = nil) {
        guard hasMeasuredMessageLayout, messageContentNeedsScrolling else {
            isPinnedToBottom = true
            return
        }

        if let bottomFrame {
            let threshold: CGFloat = 24
            isPinnedToBottom = bottomFrame.maxY <= messageViewportHeight + threshold
        }
    }

    private func applyInitialLayoutScrollIfReady(proxy: ScrollViewProxy) {
        guard !hasAppliedInitialLayoutScroll else { return }
        guard !serverManager.messages.isEmpty, hasMeasuredMessageLayout else { return }
        hasAppliedInitialLayoutScroll = true
        scheduleAutoScrollToBottom(proxy: proxy, animated: false)
    }

    private func scheduleAutoScrollToBottom(
        proxy: ScrollViewProxy,
        animated: Bool = true,
        requiresPinnedToBottom: Bool = false
    ) {
        pendingAutoScrollWorkItem?.cancel()
        autoScrollGeneration += 1
        let generation = autoScrollGeneration

        func shouldScroll() -> Bool {
            !requiresPinnedToBottom || isPinnedToBottom || !messageContentNeedsScrolling
        }

        let work = DispatchWorkItem {
            guard shouldScroll() else { return }
            scrollToDefaultPosition(proxy: proxy, animated: animated)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                guard autoScrollGeneration == generation else { return }
                guard shouldScroll() else { return }
                scrollToDefaultPosition(proxy: proxy, animated: false)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
                guard autoScrollGeneration == generation else { return }
                guard shouldScroll() else { return }
                scrollToDefaultPosition(proxy: proxy, animated: false)
            }
        }

        pendingAutoScrollWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func senderIdentity(for message: ChatMessage) -> SenderIdentity {
        switch message.type {
        case .userMessage:
            let displayName = message.senderName
            let senderIdentityKey = message.senderSession.map { "session-\($0)" } ?? "name-\(displayName)"
            return SenderIdentity(
                key: "user|\(message.isSentBySelf)|\(senderIdentityKey)",
                displayName: displayName
            )
        case .privateMessage:
            let peerName = message.privatePeerName ?? message.senderName
            let displayName = message.isSentBySelf
                ? String(format: NSLocalizedString("PM to %@", comment: ""), peerName)
                : String(format: NSLocalizedString("PM from %@", comment: ""), peerName)
            let senderIdentityKey = message.senderSession.map { "session-\($0)" } ?? "name-\(peerName)"
            return SenderIdentity(
                key: "private|\(message.isSentBySelf)|\(senderIdentityKey)",
                displayName: displayName
            )
        case .notification:
            return SenderIdentity(
                key: "notification|\(message.id.uuidString)",
                displayName: ""
            )
        }
    }

    private func shouldShowTimestamp(in messages: [ChatMessage], index: Int) -> Bool {
        guard messages.indices.contains(index) else { return false }
        guard index < messages.count - 1 else { return true }
        let current = messages[index].timestamp
        let next = messages[index + 1].timestamp
        return !Calendar.current.isDate(current, equalTo: next, toGranularity: .minute)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.canLoadObject(ofClass: PlatformImage.self) {
                provider.loadObject(ofClass: PlatformImage.self) { image, error in
                    guard let uiImage = image as? PlatformImage else { return }
                    Task { @MainActor in
                        await onImageSelected(uiImage)
                    }
                }
                return true
            }
        }
        return false
    }
    
    private func scrollToDefaultPosition(proxy: ScrollViewProxy, animated: Bool = true) {
        if serverManager.messages.isEmpty { return }
        if hasMeasuredMessageLayout && !messageContentNeedsScrolling {
            proxy.scrollTo(topID, anchor: .top)
            return
        }
        scrollToBottom(proxy: proxy, animated: animated)
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool = true) {
        if serverManager.messages.isEmpty { return }
        if !hasMeasuredMessageLayout { return }
        if animated {
            withAnimation(.spring(response: 0.3, dampingFraction: 1.0)) {
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(bottomID, anchor: .bottom)
        }
    }
    
    private func sendTextMessage() {
        guard !newMessage.isEmpty else { return }
        serverManager.sendTextMessage(newMessage)
        newMessage = ""
    }
}

// MARK: - 辅助视图 (Bubble, Notification, Input, etc.)

private struct NotificationMessageView: View, Equatable {
    let message: ChatMessage
    #if os(macOS)
    private let textSize: CGFloat = 11
    #else
    private let textSize: CGFloat = 13
    #endif
    var body: some View {
        HStack(spacing: 6) {
            Text(message.attributedMessage).fontWeight(.medium)
            Text(message.timestamp, style: .time).font(.caption2).opacity(0.6)
        }
        .font(.system(size: textSize, weight: .medium))
        .foregroundColor(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.systemGray5, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .frame(maxWidth: .infinity, alignment: .center)
    }

    nonisolated static func == (lhs: NotificationMessageView, rhs: NotificationMessageView) -> Bool {
        lhs.message.id == rhs.message.id
    }
}

private struct SenderStickyHeaderView: View {
    let title: String
    let isSentBySelf: Bool
    let avatar: PlatformImage?
    @Environment(\.colorScheme) private var colorScheme
    #if os(macOS)
    private let avatarSize: CGFloat = 20
    private let headerHorizontalPadding: CGFloat = 6
    private let headerVerticalPadding: CGFloat = 6
    private let titleFontSize: CGFloat = 12
    #else
    private let avatarSize: CGFloat = 24
    private let headerHorizontalPadding: CGFloat = 8
    private let headerVerticalPadding: CGFloat = 8
    private let titleFontSize: CGFloat = 13
    #endif

    var body: some View {
        HStack {
            if isSentBySelf {
                Spacer(minLength: 0)
            }

            if #available(iOS 26.0, macOS 26.0, *) {
                headerContent
                    .padding(.horizontal, headerHorizontalPadding)
                    .padding(.vertical, headerVerticalPadding)
                    .fixedSize(horizontal: true, vertical: false)
                    .background(
                        Capsule()
                            .fill(colorScheme == .dark ? Color.clear : Color.white.opacity(0.15))
                    )
                    .glassEffect(
                        .regular,
                        in: .capsule
                    )
                    .shadow(
                        color: colorScheme == .light ? .black.opacity(0.10) : .black.opacity(0.08),
                        radius: colorScheme == .light ? 6 : 3,
                        x: 0, y: 1
                    )
            } else {
                headerContent
                    .padding(.horizontal, headerHorizontalPadding)
                    .padding(.vertical, headerVerticalPadding)
                    .fixedSize(horizontal: true, vertical: false)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .fill(colorScheme == .dark ? Color.black.opacity(0.65) : Color.white.opacity(0.65))
                    )
                    .shadow(
                        color: colorScheme == .light ? .black.opacity(0.08) : .black.opacity(0.06),
                        radius: colorScheme == .light ? 5 : 2,
                        x: 0, y: 1
                    )
            }

            if !isSentBySelf {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 1)
    }

    private var headerContent: some View {
        HStack(spacing: 2) {
            if !isSentBySelf {
                avatarView
            }
            Text(title)
                .font(.system(size: titleFontSize, weight: .semibold))
                .fontWeight(.semibold)
                .modifier(StickyHeaderAdaptiveTextModifier())
                .lineLimit(1)
                .padding(.horizontal, 3)
            if isSentBySelf {
                avatarView
            }
        }
    }

    private var avatarView: some View {
        Group {
            if let avatar {
                Image(platformImage: avatar)
                    .resizable()
                    .scaledToFill()
                    .frame(width: avatarSize, height: avatarSize)
                    .clipShape(Circle())
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: avatarSize))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct MessageImageThumbnailButton: View {
    let sourceID: String
    let image: PlatformImage
    let isHiddenForPreview: Bool
    let tracksFrame: Bool
    let onTap: (MessageImageTapPayload) -> Void

    @State private var thumbnail: PlatformImage?
    #if os(macOS)
    @StateObject private var sourceFrameProvider = MacThumbnailSourceFrameProvider()
    #endif

    private static let cache = NSCache<NSString, PlatformImage>()
    private let maxDisplayDimension: CGFloat = 200
    private let maxRenderedDimension: CGFloat = 420

    private var fittedSize: CGSize {
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGSize(width: 120, height: 90)
        }

        let scale = min(maxDisplayDimension / max(imageSize.width, imageSize.height), 1)
        return CGSize(
            width: max(1, floor(imageSize.width * scale)),
            height: max(1, floor(imageSize.height * scale))
        )
    }

    var body: some View {
        GeometryReader { geo in
            Button(action: {
                onTap(
                    MessageImageTapPayload(
                        sourceID: sourceID,
                        sourceFrame: previewSourceFrame(
                            swiftUIGlobalFrame: geo.frame(in: .global)
                        ),
                        liveSourceFrame: previewLiveSourceFrame
                    )
                )
            }) {
                Image(platformImage: thumbnail ?? image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: fittedSize.width, height: fittedSize.height)
                    .background {
                        if tracksFrame {
                            GeometryReader { frameGeo in
                                Color.clear.preference(
                                    key: MessageThumbnailFramePreferenceKey.self,
                                    value: [sourceID: frameGeo.frame(in: .global)]
                                )
                            }
                        }
                    }
                    #if os(macOS)
                    .background {
                        MacThumbnailSourceFrameReader(provider: sourceFrameProvider)
                    }
                    #endif
                    #if os(macOS)
                    .cornerRadius(10)
                    #else
                    .cornerRadius(12)
                    #endif
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!isHiddenForPreview)
            .opacity(isHiddenForPreview ? 0 : 1)
            #if os(macOS)
            .cornerRadius(10)
            #else
            .cornerRadius(12)
            #endif
        }
        .frame(width: fittedSize.width, height: fittedSize.height)
        .task(id: sourceID) {
            loadThumbnailIfNeeded()
        }
    }

    private func previewSourceFrame(swiftUIGlobalFrame: CGRect) -> CGRect? {
        #if os(macOS)
        // This is already in NSScreen coordinates and is read synchronously at
        // click time, so scrolling and window movement cannot make it stale.
        return sourceFrameProvider.frameOnScreen
        #else
        return swiftUIGlobalFrame
        #endif
    }

    private var previewLiveSourceFrame: MessageImageLiveSourceFrame? {
        #if os(macOS)
        let provider = sourceFrameProvider
        return { [weak provider] in
            provider?.frameOnScreen
        }
        #else
        return nil
        #endif
    }

    private func loadThumbnailIfNeeded() {
        let key = sourceID as NSString
        if let cached = Self.cache.object(forKey: key) {
            thumbnail = cached
            return
        }

        let rendered = WYSIWYGEditorView.Coordinator.resizeImage(
            image: image,
            maxDimension: maxRenderedDimension
        )
        Self.cache.setObject(rendered, forKey: key)
        thumbnail = rendered
    }
}

private struct MessageBubbleContentView: View {
    let message: ChatMessage
    let onImageTap: (MessageImageTapPayload) -> Void
    let hiddenPreviewSourceID: String?
    let tracksThumbnailFrames: Bool

    #if os(macOS)
    private let textOnlyInset = CGSize(width: 14, height: 10)
    private let mixedTextInset = CGSize(width: 10, height: 6)
    private let mixedTextTopPadding: CGFloat = 4
    private let imagePadding: CGFloat = 10
    #else
    private let textOnlyInset = CGSize(width: 16, height: 12)
    private let mixedTextInset = CGSize(width: 12, height: 6)
    private let mixedTextTopPadding: CGFloat = 6
    private let imagePadding: CGFloat = 12
    #endif

    var body: some View {
        let hasText = !message.plainTextMessage.isEmpty
        let hasImages = !message.images.isEmpty

        if hasText && !hasImages {
            MessageBodyTextView(
                text: message.plainTextMessage,
                isSentBySelf: message.isSentBySelf,
                contentInset: textOnlyInset
            )
        } else if !hasText && hasImages {
            imagesStack
                .padding(.horizontal, imagePadding)
                .padding(.vertical, imagePadding)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if hasText {
                    MessageBodyTextView(
                        text: message.plainTextMessage,
                        isSentBySelf: message.isSentBySelf,
                        contentInset: mixedTextInset
                    )
                    .padding(.top, mixedTextTopPadding)
                }
                if hasImages {
                    imagesStack
                        .padding(.horizontal, imagePadding)
                        .padding(.bottom, imagePadding)
                }
            }
        }
    }

    private var imagesStack: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(0..<message.images.count, id: \.self) { index in
                let sourceID = "\(message.id.uuidString)-\(index)"
                let isHiddenForPreview = (hiddenPreviewSourceID == sourceID)
                MessageImageThumbnailButton(
                    sourceID: sourceID,
                    image: message.images[index],
                    isHiddenForPreview: isHiddenForPreview,
                    tracksFrame: tracksThumbnailFrames,
                    onTap: onImageTap
                )
            }
        }
    }
}

private struct MessageBubbleView: View, Equatable {
    let message: ChatMessage
    let onImageTap: (MessageImageTapPayload) -> Void
    let hiddenPreviewSourceID: String?
    let tracksThumbnailFrames: Bool
    let showSenderName: Bool
    let showTimestamp: Bool
    
    #if os(macOS)
    private let selfMinGap: CGFloat = 60
    private let otherMinGap: CGFloat = 80
    #else
    private let selfMinGap: CGFloat = 32
    private let otherMinGap: CGFloat = 40
    #endif
    
    var body: some View {
        HStack {
            if message.isSentBySelf { Spacer(minLength: selfMinGap) }
            VStack(alignment: message.isSentBySelf ? .trailing : .leading, spacing: 4) {
            if showSenderName && !message.isSentBySelf {
                Text(message.senderName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(.leading, 4)
            }
            MessageBubbleContentView(
                message: message,
                onImageTap: onImageTap,
                hiddenPreviewSourceID: hiddenPreviewSourceID,
                tracksThumbnailFrames: tracksThumbnailFrames
            )
            #if os(macOS)
            .background(
                message.isSentBySelf ? Color.accentColor : Color.systemGray3,
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
            .foregroundColor(message.isSentBySelf ? .white : .primary)
            #else
            .background(
                message.isSentBySelf ? Color.accentColor : Color.systemGray3,
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
            .foregroundColor(message.isSentBySelf ? .white : .primary)
            #endif
            
            if showTimestamp {
                Text(message.timestamp, style: .time)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 4)
            }
            if message.deliveryState == .failed {
                MessageDeliveryFailedLabel()
                    .padding(.horizontal, 4)
            }
            }
            if !message.isSentBySelf { Spacer(minLength: otherMinGap) }
        }
    }

    nonisolated static func == (lhs: MessageBubbleView, rhs: MessageBubbleView) -> Bool {
        lhs.message.id == rhs.message.id
            && lhs.message.deliveryState == rhs.message.deliveryState
            && lhs.hiddenPreviewSourceID == rhs.hiddenPreviewSourceID
            && lhs.tracksThumbnailFrames == rhs.tracksThumbnailFrames
            && lhs.showSenderName == rhs.showSenderName
            && lhs.showTimestamp == rhs.showTimestamp
    }
}

// MARK: - Private Message Bubble

private struct PrivateMessageBubbleView: View, Equatable {
    let message: ChatMessage
    let onImageTap: (MessageImageTapPayload) -> Void
    let hiddenPreviewSourceID: String?
    let tracksThumbnailFrames: Bool
    let showSenderLabel: Bool
    let showTimestamp: Bool
    
    #if os(macOS)
    private let selfMinGap: CGFloat = 60
    private let otherMinGap: CGFloat = 80
    #else
    private let selfMinGap: CGFloat = 32
    private let otherMinGap: CGFloat = 40
    #endif
    
    var body: some View {
        HStack {
            if message.isSentBySelf { Spacer(minLength: selfMinGap) }
            VStack(alignment: message.isSentBySelf ? .trailing : .leading, spacing: 4) {
            // 私聊标签
            if showSenderLabel {
                HStack(spacing: 4) {
                    Image(systemName: "envelope.fill")
                        .font(.system(size: 10))
                    if message.isSentBySelf {
                        Text(
                            String(
                                format: NSLocalizedString("PM to %@", comment: ""),
                                message.privatePeerName ?? "?"
                            )
                        )
                            .font(.system(size: 12, weight: .semibold))
                    } else {
                        Text(
                            String(
                                format: NSLocalizedString("PM from %@", comment: ""),
                                message.privatePeerName ?? message.senderName
                            )
                        )
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                .foregroundColor(.purple)
                .padding(.horizontal, 4)
            }
            
            // 消息内容
            MessageBubbleContentView(
                message: message,
                onImageTap: onImageTap,
                hiddenPreviewSourceID: hiddenPreviewSourceID,
                tracksThumbnailFrames: tracksThumbnailFrames
            )
            #if os(macOS)
            .background(
                message.isSentBySelf
                    ? Color.purple.opacity(0.7)
                    : Color.purple.opacity(0.25),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.purple.opacity(0.5), lineWidth: 1)
            )
            .foregroundColor(message.isSentBySelf ? .white : .primary)
            #else
            .background(
                message.isSentBySelf
                    ? Color.purple.opacity(0.7)
                    : Color.purple.opacity(0.25),
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.purple.opacity(0.5), lineWidth: 1)
            )
            .foregroundColor(message.isSentBySelf ? .white : .primary)
            #endif
            
            if showTimestamp {
                Text(message.timestamp, style: .time)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 4)
            }
            if message.deliveryState == .failed {
                MessageDeliveryFailedLabel()
                    .padding(.horizontal, 4)
            }
            }
            if !message.isSentBySelf { Spacer(minLength: otherMinGap) }
        }
    }

    nonisolated static func == (lhs: PrivateMessageBubbleView, rhs: PrivateMessageBubbleView) -> Bool {
        lhs.message.id == rhs.message.id
            && lhs.message.deliveryState == rhs.message.deliveryState
            && lhs.hiddenPreviewSourceID == rhs.hiddenPreviewSourceID
            && lhs.tracksThumbnailFrames == rhs.tracksThumbnailFrames
            && lhs.showSenderLabel == rhs.showSenderLabel
            && lhs.showTimestamp == rhs.showTimestamp
    }
}

private struct MessageDeliveryFailedLabel: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption2)
            Text(NSLocalizedString("Not sent", comment: "Failed outgoing message status"))
                .font(.caption2)
        }
        .foregroundColor(.red)
        .accessibilityLabel(NSLocalizedString("Message was not sent", comment: "Failed outgoing message accessibility label"))
    }
}

private struct TextInputBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var text: String
    @FocusState.Binding var isFocused: Bool
    @ObservedObject var interactionTracker: ChatInteractionTracker
    let onSendText: () -> Void
    let onSendImage: (PlatformImage) async -> Void
    @State private var selectedPhoto: PhotosPickerItem?
    #if os(macOS)
    @State private var isLoadingPastedImage = false
    #endif
    
    var body: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            modernBody
        } else {
            legacyBody
        }
    }

    private var inputControlShadowColor: Color {
        colorScheme == .light ? .black.opacity(0.18) : .black.opacity(0.28)
    }

    private var inputControlShadowRadius: CGFloat {
        colorScheme == .light ? 6 : 4
    }

    private var inputControlShadowYOffset: CGFloat {
        2
    }
    
    // MARK: - iOS 26+ / macOS 26+ (GlassEffect)
    
    @available(iOS 26.0, macOS 26.0, *)
    private var modernBody: some View {
        GlassEffectContainer(spacing: 10.0) {
            HStack(alignment: .bottom, spacing: 10.0) {
                photoPickerView
                    .glassEffect(.regular.interactive(), in: .circle)
                    .shadow(color: inputControlShadowColor, radius: inputControlShadowRadius, x: 0, y: inputControlShadowYOffset)
                
                messageTextField
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 20.0))
                    .shadow(color: inputControlShadowColor, radius: inputControlShadowRadius, x: 0, y: inputControlShadowYOffset)
                
                sendButton
                    .glassEffect(.regular.interactive().tint(sendButtonGlassTint), in: .circle)
                    .shadow(color: inputControlShadowColor, radius: inputControlShadowRadius, x: 0, y: inputControlShadowYOffset)
            }
            .background(
                Group {
                    #if os(macOS)
                    MacChatInputBarAnchor(tracker: interactionTracker)
                    #else
                    IOSChatInputBarAnchor(tracker: interactionTracker)
                    #endif
                }
            )
            .padding(.horizontal, UIConstants.Spacing.paneHorizontalPadding)
            .padding(.vertical, 8)
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private var sendButtonGlassTint: Color {
        if text.isEmpty {
            return colorScheme == .light ? .gray.opacity(0.55) : .gray.opacity(0.7)
        }
        return colorScheme == .light ? .blue.opacity(0.8) : .blue.opacity(0.7)
    }
    
    // MARK: - Fallback (Material)
    
    private var legacyBody: some View {
        HStack(alignment: .bottom, spacing: 10.0) {
            photoPickerView
                .shadow(color: inputControlShadowColor, radius: inputControlShadowRadius, x: 0, y: inputControlShadowYOffset)
            
            messageTextField
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                .overlay(
                    RoundedRectangle(cornerRadius: 20)
                        .fill(colorScheme == .dark ? Color.black.opacity(0.06) : Color.clear)
                )
                .shadow(color: inputControlShadowColor, radius: inputControlShadowRadius, x: 0, y: inputControlShadowYOffset)
            
            sendButton
                .background(
                    Circle()
                        .fill(text.isEmpty ? Color.gray.opacity(0.5) : Color.blue)
                )
                .shadow(color: inputControlShadowColor, radius: inputControlShadowRadius, x: 0, y: inputControlShadowYOffset)
        }
        .background(
            Group {
                #if os(macOS)
                MacChatInputBarAnchor(tracker: interactionTracker)
                #else
                IOSChatInputBarAnchor(tracker: interactionTracker)
                #endif
            }
        )
        .padding(.horizontal, UIConstants.Spacing.paneHorizontalPadding)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
    
    // MARK: - Shared Components
    
    @MainActor
    private var photoPickerView: some View {
        #if os(macOS)
        let showsPasteProgress = isLoadingPastedImage
        #endif
        return PhotosPicker(selection: $selectedPhoto, matching: .images) {
            Group {
                #if os(macOS)
                if showsPasteProgress {
                    Image(systemName: "hourglass")
                        .accessibilityLabel(NSLocalizedString("Sending image", comment: "Image send progress"))
                } else {
                    Image(systemName: "photo.on.rectangle.angled")
                }
                #else
                Image(systemName: "photo.on.rectangle.angled")
                #endif
            }
                #if os(macOS)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.indigo)
                .frame(width: 32, height: 32)
                #else
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.indigo)
                .frame(width: 40, height: 40)
                #endif
        }
        #if os(macOS)
        .frame(width: 32, height: 32)
        .disabled(isLoadingPastedImage)
        #else
        .frame(width: 40, height: 40)
        #endif
        .clipShape(Circle())
        .contentShape(Circle())
        .onChange(of: selectedPhoto) {
            Task {
                if let data = try? await selectedPhoto?.loadTransferable(type: Data.self),
                   let image = PlatformImage(data: data) {
                    await onSendImage(image)
                }
                selectedPhoto = nil
            }
        }
    }
    
    private var messageTextField: some View {
        TextField(
            "",
            text: $text,
            prompt: Text("Type a message...").foregroundColor(.secondary),
            axis: .vertical
        )
            .foregroundStyle(.primary)
            .focused($isFocused)
            #if os(macOS)
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: 32)
            .textFieldStyle(.plain)
            #else
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 40)
            #endif
            #if os(macOS)
            .onSubmit { onSendText() }
            .onKeyPress(.return, phases: .down) { keyPress in
                if keyPress.modifiers.contains(.command) {
                    text += "\n"
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(KeyEquivalent("v"), phases: .down) { keyPress in
                guard keyPress.modifiers.contains(.command) else { return .ignored }
                return handleMacPasteFromPasteboard() ? .handled : .ignored
            }
            .onPasteCommand(of: [.image]) { providers in
                handlePastedImages(providers)
            }
            #else
            .onKeyPress(.return, phases: .down) { keyPress in
                if keyPress.modifiers.contains(.command) {
                    text += "\n"
                    return .handled
                }
                onSendText()
                return .handled
            }
            #endif
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    #if os(macOS)
    private func handleMacPasteFromPasteboard() -> Bool {
        let pb = NSPasteboard.general
        guard !isLoadingPastedImage else { return true }
        guard pb.availableType(from: [.png, .tiff]) != nil ||
                pb.canReadItem(withDataConformingToTypes: [UTType.image.identifier]) else {
            return false
        }

        isFocused = false
        isLoadingPastedImage = true
        Task {
            let data = await Self.readMacPasteboardImageData()
            await finishLoadingPastedImage(data: data)
        }
        return true
    }

    private func finishLoadingPastedImage(data: Data?) async {
        defer { isLoadingPastedImage = false }
        guard let data,
              let preparedData = await Self.prepareMacImageDataForSending(data),
              let image = NSImage(data: preparedData) else { return }
        await onSendImage(image)
    }

    nonisolated private static func readMacPasteboardImageData() async -> Data? {
        await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                let pasteboard = NSPasteboard.general
                if let data = pasteboard.data(forType: .png) {
                    return data
                }
                if let data = pasteboard.data(forType: .tiff) {
                    return data
                }
                guard let image = NSImage(pasteboard: pasteboard) else { return nil }
                return image.tiffRepresentation
            }
        }.value
    }

    nonisolated private static func prepareMacImageDataForSending(_ data: Data) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            autoreleasepool {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
                      let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else {
                    return data
                }

                let maxDimension = max(width, height)
                guard maxDimension > 2048 else { return data }
                let options = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2048,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary
                guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
                    return data
                }

                let output = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(
                    output,
                    UTType.jpeg.identifier as CFString,
                    1,
                    nil
                ) else {
                    return data
                }
                let destinationProperties = [
                    kCGImageDestinationLossyCompressionQuality: CGFloat(0.94)
                ] as CFDictionary
                CGImageDestinationAddImage(destination, thumbnail, destinationProperties)
                guard CGImageDestinationFinalize(destination) else { return data }
                return output as Data
            }
        }.value
    }
    #endif

    private func handlePastedImages(_ providers: [NSItemProvider]) {
        #if os(macOS)
        guard !isLoadingPastedImage else { return }
        isLoadingPastedImage = true
        isFocused = false
        #endif

        for provider in providers {
            // 优先异步读取原始数据，避免 NSImage(pasteboard:) 在按键回调里同步解码。
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    Task { @MainActor in
                        #if os(macOS)
                        await finishLoadingPastedImage(data: data)
                        #else
                        guard let data, let image = PlatformImage(data: data) else { return }
                        isFocused = false
                        await onSendImage(image)
                        #endif
                    }
                }
                return
            }

            if provider.canLoadObject(ofClass: PlatformImage.self) {
                provider.loadObject(ofClass: PlatformImage.self) { object, _ in
                    guard let image = object as? PlatformImage else {
                        #if os(macOS)
                        Task { @MainActor in
                            isLoadingPastedImage = false
                        }
                        #endif
                        return
                    }
                    let imageBox = SendablePlatformImageBox(image)
                    Task { @MainActor in
                        isFocused = false
                        await onSendImage(imageBox.image)
                        #if os(macOS)
                        isLoadingPastedImage = false
                        #endif
                    }
                }
                return
            }
        }

        #if os(macOS)
        isLoadingPastedImage = false
        #endif
    }
    
    private var sendButton: some View {
        Button(action: onSendText) {
            Circle()
                .fill(Color.white.opacity(0.001))
                #if os(macOS)
                .frame(width: 32, height: 32)
                #else
                .frame(width: 40, height: 40)
                #endif
                .overlay(
                    Image(systemName: "arrow.up")
                        #if os(macOS)
                        .font(.system(size: 16, weight: .semibold))
                        #else
                        .font(.system(size: 17, weight: .semibold))
                        #endif
                        .foregroundColor(.white)
                )
        }
        .buttonStyle(.plain)
        .disabled(text.isEmpty)
    }
}

private struct StickyHeaderAdaptiveTextModifier: ViewModifier {
    func body(content: Content) -> some View {
        ZStack {
            content
                .foregroundColor(.primary)
        }
    }
}

extension CGSize {
    static func + (lhs: CGSize, rhs: CGSize) -> CGSize {
        return CGSize(width: lhs.width + rhs.width, height: lhs.height + rhs.height)
    }
}
