import CoreGraphics

struct EmailPreviewCardHeightAccountGeneration: Equatable {
    fileprivate let value: UInt64
}

@MainActor
final class EmailPreviewCardHeightMemo {
    static let shared = EmailPreviewCardHeightMemo()
    struct Key: Hashable {
        let messageID: String
        let transcriptWidth: CGFloat
    }
    private var heights: [Key: CGFloat] = [:]
    private var order: [Key] = []
    private var acceptsAccountWork = true
    private var accountGeneration: UInt64 = 0
    private let limit = 1_024

    func captureAccountGeneration() -> EmailPreviewCardHeightAccountGeneration? {
        acceptsAccountWork ? .init(value: accountGeneration) : nil
    }
    func isAccountGenerationCurrent(_ generation: EmailPreviewCardHeightAccountGeneration) -> Bool {
        acceptsAccountWork && generation.value == accountGeneration
    }
    func height(for key: Key) -> CGFloat? {
        acceptsAccountWork ? heights[key] : nil
    }
    func record(_ height: CGFloat, for key: Key, generation: EmailPreviewCardHeightAccountGeneration) {
        guard isAccountGenerationCurrent(generation), height.isFinite, height > 0 else { return }
        order.removeAll { $0 == key }
        order.append(key)
        heights[key] = height
        if order.count > limit {
            heights.removeValue(forKey: order.removeFirst())
        }
    }
    func closeAccountWorkAndClear() {
        acceptsAccountWork = false
        accountGeneration &+= 1
        heights.removeAll()
        order.removeAll()
    }
    func reopenAccountWork() {
        accountGeneration &+= 1
        acceptsAccountWork = true
    }
}
