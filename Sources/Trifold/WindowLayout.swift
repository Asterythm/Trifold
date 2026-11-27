import CoreGraphics

enum WindowLayout {
    static func columns(in bounds: CGRect, count: Int, seam: CGFloat = 0) -> [CGRect] {
        guard count > 0, !bounds.isEmpty, !bounds.isInfinite else { return [] }
        let count = min(count, 3)
        guard count > 1 else { return [bounds] }

        let maxGap = max(0, floor((bounds.width - CGFloat(count)) / CGFloat(count - 1)))
        let gap = min(max(0, seam.rounded()), maxGap)
        let usableWidth = bounds.width - CGFloat(count - 1) * gap
        let width = usableWidth / CGFloat(count)
        var start = bounds.minX
        return (1...count).map { index in
            // Round cumulative edges so residual points are shared across columns.
            let offset = width * CGFloat(index)
            let edge = bounds.minX + (width >= 1 ? offset.rounded() : offset) + CGFloat(index - 1) * gap
            let end = index == count ? bounds.maxX : edge
            let column = CGRect(x: start, y: bounds.minY, width: end - start, height: bounds.height)
            start = end + gap
            return column
        }
    }

    enum DividerResult {
        case unchanged, limited, moved(CGFloat), failed(restored: Bool)
    }

    static func dividerIndex(focusedColumn: Int, count: Int, delta: CGFloat) -> Int? {
        guard (2...3).contains(count), (0..<count).contains(focusedColumn),
              delta.isFinite, delta != 0 else { return nil }
        return delta < 0 ? max(0, focusedColumn - 1) : min(focusedColumn, count - 2)
    }

    static func dividerRange(left: CGRect, right: CGRect) -> ClosedRange<CGFloat> {
        // Already-narrow panes must still be able to grow.
        let lower = left.minX + min(100, left.width)
        let upper = right.maxX - min(100, right.width)
        return lower...max(lower, upper)
    }

    /// The shrinking app may enforce an unreported minimum width. Read what it
    /// accepted before deciding where the growing app's edge belongs.
    static func resizeDivider(left: CGRect, right: CGRect, to x: CGFloat,
                              place: (Int, CGRect) -> CGRect?) -> DividerResult {
        guard x.isFinite, left.width > 0, right.width > 0,
              abs(left.maxX - right.minX) < 2 else { return .unchanged }
        let range = dividerRange(left: left, right: right)
        let requested = min(max(range.lowerBound, x.rounded()), range.upperBound)
        guard abs(requested - left.maxX) >= 2 else { return .unchanged }
        let shrinking = requested > left.maxX ? 1 : 0
        let growing = 1 - shrinking
        let original = [left, right]

        func target(_ index: Int, edge: CGFloat) -> CGRect {
            var frame = original[index]
            frame.origin.x = index == 0 ? left.minX : edge
            frame.size.width = index == 0 ? edge - left.minX : right.maxX - edge
            return frame
        }
        func rollback() -> DividerResult {
            var complete = true
            for i in [growing, shrinking] {
                let result = place(i, original[i])
                if result.map({ matches($0, original[i]) }) != true { complete = false }
            }
            return .failed(restored: complete)
        }

        guard let actual = place(shrinking, target(shrinking, edge: requested)),
              actual.width > 0, actual.width <= original[shrinking].width + 1
        else { return rollback() }
        let edge = shrinking == 0 ? left.minX + actual.width : right.maxX - actual.width
        guard matches(actual, target(shrinking, edge: edge)) else { return rollback() }
        if abs(edge - left.maxX) < 2 { return .limited }
        let neighbor = target(growing, edge: edge)
        guard let result = place(growing, neighbor), matches(result, neighbor) else { return rollback() }
        return .moved(edge)
    }

    enum SwapResult: Equatable { case swapped, failed(restored: Bool) }

    static func swapFrames(_ first: CGRect, _ second: CGRect, place: (Int, CGRect) -> CGRect?) -> SwapResult {
        let frames = [first, second]
        let span = first.union(second)
        for side in frames.indices {
            // Mirror each pane's horizontal position inside the combined span.
            // The width belongs to the app, including any user-adjusted minimum.
            var target = frames[side]
            target.origin.x = span.minX + (span.maxX - target.maxX)
            guard let actual = place(side, target), matches(actual, target) else {
                var restored = true
                for index in (0...side).reversed() {
                    if place(index, frames[index]).map({ matches($0, frames[index]) }) != true { restored = false }
                }
                return .failed(restored: restored)
            }
        }
        return .swapped
    }

    private static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 2 && abs(a.minY - b.minY) < 2 &&
        abs(a.width - b.width) < 2 && abs(a.height - b.height) < 2
    }
}
