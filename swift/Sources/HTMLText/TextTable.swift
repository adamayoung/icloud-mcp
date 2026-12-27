/// Lays out a table of text in columns, three spaces apart.
struct TextTable {
    struct Cell {
        let text: Units
        let columns: Int
        let rows: Int
    }

    var rows: [[Cell]] = []

    private static let columnGap = 3

    func render(budget: inout LayoutBudget) -> Units {
        guard let grid = Grid(rows: rows, budget: &budget) else { return unaligned }
        var lines: [Units] = []
        func ensureLine(_ index: Int) {
            while lines.count <= index { lines.append([]) }
        }

        var drawn = Set<Int>()
        var columnStarts = Offsets()
        for column in 0..<grid.columnCount {
            var row = 0
            while row < grid.rowsToVisit(inColumn: column) {
                guard let index = grid.cell(row: row, column: column) else {
                    if let line = grid.rowStarts[row] { ensureLine(line) }
                    row += 1
                    continue
                }
                let cell = grid.cells[index]
                if drawn.insert(index).inserted {
                    let start = columnStarts.reading(column)
                    let top = grid.rowStarts[row] ?? 0
                    var width = 0
                    for (offset, text) in cell.lines.enumerated() {
                        ensureLine(top + offset)
                        let padding = max(0, start - lines[top + offset].count)
                        guard budget.spend(padding) else { return unaligned }
                        lines[top + offset] += Units(repeating: .space, count: padding) + text
                        width = max(width, text.count)
                    }
                    columnStarts.raise(at: column, by: cell.columns, to: width + Self.columnGap)
                }
                row += cell.rows
            }
        }
        return Units(lines.joined(separator: [.newline]))
    }

    /// Every row on its own line with its cells side by side, for a table made to be too big to
    /// align.
    private var unaligned: Units {
        let gap = Units(repeating: .space, count: Self.columnGap)
        return Units(rows.map { Units($0.map(\.text).joined(separator: gap)) }.joined(separator: [.newline]))
    }
}

/// Which cell covers each place in the table, with column and row spans filled in.
private struct Grid {
    struct PlacedCell {
        let lines: [ArraySlice<UInt16>]
        let columns: Int
        let rows: Int
    }

    private(set) var cells: [PlacedCell] = []
    private(set) var columnCount = 0
    /// The line each row starts on.
    private(set) var rowStarts = Offsets()
    private var places: [[Int?]]
    /// One past the last row that has a cell, for each column.
    private var columnHeights: [Int] = []

    /// Nil when the table is too big for the budget.
    init?(rows: [[TextTable.Cell]], budget: inout LayoutBudget) {
        places = Array(repeating: [], count: rows.count)
        for (row, rowCells) in rows.enumerated() {
            var column = 0
            for cell in rowCells {
                while column < places[row].count, places[row][column] != nil { column += 1 }
                let height = min(cell.rows, rows.count - row)
                guard budget.spend(height * cell.columns) else { return nil }
                let lines = cell.text.split(separator: .newline, omittingEmptySubsequences: false)
                cells.append(PlacedCell(lines: lines, columns: cell.columns, rows: height))
                let end = column + cell.columns
                for covered in row..<(row + height) {
                    let missing = end - places[covered].count
                    if missing > 0 {
                        guard budget.spend(missing) else { return nil }
                        places[covered] += Array(repeating: nil, count: missing)
                    }
                    for place in column..<end { places[covered][place] = cells.count - 1 }
                }
                if columnHeights.count < end {
                    columnHeights += Array(repeating: 0, count: end - columnHeights.count)
                }
                for place in column..<end { columnHeights[place] = max(columnHeights[place], row + height) }
                column = end
                rowStarts.raise(at: row, by: height, to: lines.count)
            }
            columnCount = max(columnCount, places[row].count)
        }
        guard budget.spend(rows.count.multipliedReportingOverflow(by: columnCount).partialValue) else {
            return nil
        }
    }

    func cell(row: Int, column: Int) -> Int? {
        column < places[row].count ? places[row][column] : nil
    }

    /// html-to-text also looks at as many rows as the row with this column's number has cells.
    /// That only decides whether empty rows at the bottom leave a blank line.
    func rowsToVisit(inColumn column: Int) -> Int {
        let sameNumberedRow = column < places.count ? places[column].count : 0
        return min(places.count, max(columnHeights[column], sameNumberedRow))
    }
}

/// Where each row or column starts. One that nothing has set starts one after the one before it.
private struct Offsets {
    private var values = [0]

    subscript(index: Int) -> Int? { index < values.count ? values[index] : nil }

    mutating func reading(_ index: Int) -> Int {
        while values.count <= index { values.append(values[values.count - 1] + 1) }
        return values[index]
    }

    mutating func raise(at base: Int, by span: Int, to size: Int) {
        let start = reading(base)
        values[base + span] = max(reading(base + span), start + size)
    }
}

/// Limits how much bigger than its HTML the layout of one document may get. A few hundred bytes of
/// column spans or nested lists could otherwise ask for gigabytes of spaces.
struct LayoutBudget {
    private var remaining = 8_000_000

    /// Takes `amount` from the budget, or returns false when there isn't enough left.
    mutating func spend(_ amount: Int) -> Bool {
        guard amount >= 0, amount <= remaining else { return false }
        remaining -= amount
        return true
    }

    /// Puts `indent` after every newline in `text`, or leaves it alone once the budget is spent.
    mutating func indenting(_ text: ArraySlice<UInt16>, with indent: Units) -> Units {
        let newlines = text.reduce(0) { $1 == .newline ? $0 + 1 : $0 }
        guard newlines > 0, spend(newlines * indent.count) else { return Units(text) }
        var result = Units()
        result.reserveCapacity(text.count + newlines * indent.count)
        for unit in text {
            result.append(unit)
            if unit == .newline { result += indent }
        }
        return result
    }
}
