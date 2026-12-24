import Foundation

struct PiecePlan {
    let start: Int
    let length: Int
    let width: Int
    var indices: ClosedRange<Int> { (start / width)...((start + length - 1) / width) }
    func bytes(in index: Int, count: Int) -> Range<Int> {
        let base = index * width
        return max(0, start - base)..<min(count, start + length - base)
    }
}
