import CoreGraphics

@main
enum DividerLayoutChecks {
    static func main() {
        let display = CGRect(x: -1512, y: 33, width: 1512, height: 949)
        for count in [2, 3] {
            let original = WindowLayout.columns(in: display, count: count)
            for i in 0..<(count - 1) {
                for delta: CGFloat in [-160, 160] {
                    var live = original
                    var order: [Int] = []
                    let left = live[i], right = live[i + 1]
                    let result = WindowLayout.resizeDivider(left: left, right: right, to: left.maxX + delta) { side, requested in
                        order.append(side)
                        var actual = requested
                        // The shrinking native app clamps after 70 points, without advertising AXMinSize.
                        let minimum = original[i + side].width - 70
                        if requested.width < minimum {
                            actual.size.width = minimum
                            if side == 1 { actual.origin.x = right.maxX - minimum }
                        }
                        live[i + side] = actual
                        return actual
                    }
                    guard case let .moved(edge) = result else { fatalError("Resize did not complete") }
                    precondition(order == (delta > 0 ? [1, 0] : [0, 1]))
                    precondition(edge == left.maxX + (delta > 0 ? 70 : -70))
                    precondition(live.first!.minX == display.minX && live.last!.maxX == display.maxX)
                    for j in live.indices {
                        if j != i && j != i + 1 { precondition(live[j] == original[j]) }
                        if j > 0 { precondition(live[j - 1].maxX == live[j].minX) }
                    }
                }
            }
        }

        let pair = WindowLayout.columns(in: display, count: 2)
        var live = pair
        let failed = WindowLayout.resizeDivider(left: pair[0], right: pair[1], to: pair[0].maxX + 120) { i, requested in
            if i == 0 && requested.width > pair[0].width { return nil }
            live[i] = requested
            return requested
        }
        guard case .failed(restored: true) = failed else { fatalError("Rollback did not complete") }
        precondition(live == pair)
        let limited = WindowLayout.resizeDivider(left: pair[0], right: pair[1], to: pair[0].maxX + 90) { i, _ in
            precondition(i == 1)
            return pair[i]
        }
        guard case .limited = limited else { fatalError("App already at minimum width") }
        let range = WindowLayout.dividerRange(left: pair[0], right: pair[1])
        precondition(range.lowerBound == display.minX + 100 && range.upperBound == display.maxX - 100)
        for overlap: CGFloat in [0,30] {
            let left = CGRect(x: -1500,y: 30,width: 600,height: 900)
            let right = CGRect(x: left.maxX - overlap,y: 30,width: 450,height: 900)
            var positions = [left,right]
            let swapped = WindowLayout.swapFrames(left,right) { i, target in positions[i] = target; return target }
            precondition(swapped == .swapped && positions[1].minX == left.minX && positions[0].maxX == right.maxX)
            precondition(positions.map(\.size) == [left.size, right.size])
            precondition(positions[1].maxX - positions[0].minX == overlap)
            for rejected in 0...1 {
                positions = [left,right]
                let failed = WindowLayout.swapFrames(left,right) { i, target in
                    if i == rejected && target != [left,right][i] {
                        positions[i] = target.insetBy(dx: -15, dy: 0)
                    } else { positions[i] = target }
                    return positions[i]
                }
                precondition(failed == .failed(restored:true) && positions == [left,right])
            }
        }
        let widths = [CGFloat(900), 510, 510]
        let start = [CGFloat(0), 900, 1410]
        let panes = zip(start, widths).map { CGRect(x: $0, y: 30, width: $1, height: 1050) }
        for i in 0..<2 {
            for source in [i, i + 1] {
                let neighbor = source == i ? i + 1 : i
                let participants = [source, neighbor]
                var live = panes
                func swap() -> WindowLayout.SwapResult {
                    WindowLayout.swapFrames(live[source], live[neighbor]) { slot, next in
                        let id = participants[slot]
                        guard next.size == panes[id].size else { return nil }
                        live[id] = next
                        return next
                    }
                }
                precondition(swap() == .swapped)
                let sorted = live.sorted { $0.minX < $1.minX }
                precondition(live[i+1].minX == panes[i].minX && live[i].maxX == panes[i+1].maxX)
                precondition(sorted.first!.minX == 0 && sorted.last!.maxX == 1920)
                precondition(zip(sorted, sorted.dropFirst()).allSatisfy { $0.maxX == $1.minX })
                precondition(swap() == .swapped && live == panes)
            }
        }
        print("Divider checks passed for two/three panes, minima, adjacency, stationary neighbors, and rollback")
    }
}
