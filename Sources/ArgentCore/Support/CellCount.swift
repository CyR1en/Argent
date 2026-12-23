/// How many values a plane or a picture with these sides holds. Nil where a side is not above zero, or where no `Int` holds the
/// count, so that a size from outside can be compared with a buffer before anything is multiplied by it.
package func cellCount(_ sides: Int...) -> Int? {
    var count = 1
    for side in sides {
        guard side > 0 else { return nil }
        let (next, overflowed) = count.multipliedReportingOverflow(by: side)
        guard !overflowed else { return nil }
        count = next
    }
    return count
}
