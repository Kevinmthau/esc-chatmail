import SwiftUI
import XCTest
@testable import esc_chatmail
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Synthetic, mixed-height rows and a real scroll view; no mailbox or message data.
/// SwiftUI must actually suppress an offset action for this test to establish the regression.
@available(iOS 26.0, macOS 26.0, *)
@MainActor
final class ChatTranscriptOffsetShifterHostedTests: XCTestCase {
    func testTrackedOffset_whenSwiftUIRefusesTheOpeningUpdatesThirdOffset_matchesTheScrollView() async throws {
        let model = OffsetOpeningModel()
        #if os(macOS)
        let host = MacOffscreenHost(window: try makeTestHostWindow(), size: CGSize(width: 600, height: 800),
                                    rootView: OffsetOpeningTranscript(model: model))
        defer { host.close() }
        host.settle(for: 0.5)
        model.publishRows()
        try await Task.sleep(nanoseconds: 500_000_000)
        host.hostingView.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(host.first(NSScrollView.self))
        let actual = scroll.contentView.bounds.origin.y + scroll.contentView.contentInsets.top
        #else
        let host = try mountInTestWindow(OffsetOpeningTranscript(model: model))
        try await Task.sleep(nanoseconds: 500_000_000)
        model.publishRows()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        func findScroll(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            return view.subviews.lazy.compactMap { findScroll($0) }.first
        }
        let scroll = try XCTUnwrap(findScroll(host.view))
        let actual = scroll.contentOffset.y + scroll.adjustedContentInset.top
        #endif
        let suppressed = Set(model.transforms).subtracting(model.actions)
        print("Offset opening: transforms=\(model.transforms), actions=\(model.actions), writes=\(model.tracking.writes), actual=\(actual)")
        #if os(iOS)
        guard !suppressed.isEmpty else { throw XCTSkip("This iOS runtime did not suppress an offset action") }
        #else
        XCTAssertFalse(suppressed.isEmpty, "The opening must reproduce a suppressed offset action")
        #endif

        // A later action can correct the final offset. Look for each distinct
        // geometry change in the shifter's writes, in order, including the
        // intermediate values for which SwiftUI skipped the action.
        var writes = model.tracking.writes[...]
        for offset in model.transforms {
            guard let index = writes.firstIndex(of: offset) else {
                return XCTFail("Tracking missed offset \(offset). Suppressed offsets: \(suppressed.sorted())")
            }
            writes = writes.suffix(from: writes.index(after: index))
        }
        XCTAssertEqual(model.tracking.contentOffsetY, actual, accuracy: 1)
    }
}

private final class RecordingOffsetTracking: ChatTranscriptOffsetShifter.Tracking {
    var writes: [CGFloat] = []
    override var contentOffsetY: CGFloat {
        didSet { writes.append(contentOffsetY) }
    }
}

@available(iOS 26.0, macOS 26.0, *)
@MainActor
private final class OffsetOpeningModel: ObservableObject {
    @Published var rows: [Int] = []
    @Published var check = 0
    @Published var revealed = false
    let tracking = RecordingOffsetTracking()
    var transforms: [CGFloat] = []
    var actions: [CGFloat] = []
    var proxy: ScrollViewProxy?
    var realized = Set<Int>()
    enum Phase { case waiting, awaiting, checking, confirming, validating, ready }
    var phase: Phase = .waiting
    var lastVisible = false
    var lastNewest = false

    func publishRows() {
        transforms.removeAll()
        actions.removeAll()
        tracking.writes.removeAll()
        phase = .awaiting
        rows = Array(0..<40)
        check += 1
    }
    func rowAppeared(_ row: Int) {
        realized.insert(row)
        if row == rows.last { check += 1 }
    }
    func report(_ geometry: OffsetOpeningGeometry) {
        guard let proxy else { return }
        lastVisible = geometry.visible
        lastNewest = geometry.newest
        switch phase {
        case .waiting, .ready, .checking: return
        case .confirming:
            if !geometry.visible { probe(proxy) }
        case .awaiting, .validating:
            if geometry.visible && geometry.newest {
                if phase == .validating {
                    phase = .ready
                    revealed = true
                } else {
                    phase = .confirming
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        guard phase == .confirming else { return }
                        if lastVisible && lastNewest {
                            phase = .validating
                            check += 1
                        } else { probe(proxy) }
                    }
                }
            } else { probe(proxy) }
        }
    }
    private func probe(_ proxy: ScrollViewProxy) {
        phase = .checking
        proxy.scrollTo("bottom", anchor: .bottom)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard phase == .checking else { return }
            phase = .awaiting
            check += 1
        }
    }
}

private struct OffsetOpeningAnchors {
    var bottom: Anchor<CGRect>?
    var content: Anchor<CGRect>?
}
private struct OffsetOpeningAnchorKey: PreferenceKey {
    static let defaultValue = OffsetOpeningAnchors()
    static func reduce(value: inout OffsetOpeningAnchors, nextValue: () -> OffsetOpeningAnchors) {
        let next = nextValue()
        value.bottom = next.bottom ?? value.bottom
        value.content = next.content ?? value.content
    }
}
private struct OffsetOpeningGeometry: Equatable {
    var bottom: CGRect
    var content: CGRect
    var viewport: CGSize
    var newest: Bool
    var visible: Bool {
        !bottom.isNull && !bottom.isEmpty && CGRect(origin: .zero, size: viewport).intersects(bottom)
    }
}

@available(iOS 26.0, macOS 26.0, *)
private struct OffsetOpeningTranscript: View {
    @ObservedObject var model: OffsetOpeningModel
    var body: some View {
        ScrollViewReader { proxy in
            GeometryReader { viewport in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(model.rows, id: \.self) { row in
                            Text("Synthetic row \(row)")
                                .frame(maxWidth: .infinity)
                                .frame(height: [44, 60, 90, 160, 44, 120, 200, 70][row % 8])
                                .id(row)
                                .onAppear { model.rowAppeared(row) }
                                .onDisappear { model.realized.remove(row) }
                        }
                        Color.clear.frame(height: 60)
                        Color.clear.frame(height: 1).id("bottom")
                            .anchorPreference(key: OffsetOpeningAnchorKey.self, value: .bounds) {
                                OffsetOpeningAnchors(bottom: $0)
                            }
                    }
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .frame(minHeight: viewport.size.height, alignment: .top)
                    .transformAnchorPreference(key: OffsetOpeningAnchorKey.self, value: .bounds) { pref, bounds in
                        pref.content = bounds
                    }
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(model.revealed ? .top : .bottom, for: .sizeChanges)
                .defaultScrollAnchor(.top, for: .alignment)
                .modifier(ChatTranscriptOffsetShifter(request: nil, tracking: model.tracking,
                    onUserScrollInteractionBegan: {}, onUserScrollInteractionEnded: {},
                    onProgrammaticScrollPhaseChange: { _ in }))
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    let value = geometry.contentOffset.y + geometry.contentInsets.top
                    if model.transforms.last != value { model.transforms.append(value) }
                    return value
                } action: { _, value in
                    model.actions.append(value)
                }
                .overlayPreferenceValue(OffsetOpeningAnchorKey.self) { anchors in
                    GeometryReader { geometry in
                        let value = OffsetOpeningGeometry(
                            bottom: anchors.bottom.map { geometry[$0] } ?? .null,
                            content: anchors.content.map { geometry[$0] } ?? .null,
                            viewport: geometry.size,
                            newest: model.rows.last.map { model.realized.contains($0) } ?? false
                        )
                        Color.clear
                            .onAppear { model.report(value) }
                            .onChange(of: value) { _, value in model.report(value) }
                            .onChange(of: model.check) { _, _ in model.report(value) }
                    }.allowsHitTesting(false)
                }
                .onAppear { model.proxy = proxy }
            }
        }
    }
}
