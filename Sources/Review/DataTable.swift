import Foundation

struct DataTable: Sendable {
    let columns: [String]
    let rows: [[String]]

    init(_ text: String, tsv: Bool = false) throws {
        let bytes = Array(text.utf8)
        let separator: UInt8 = tsv ? 9 : 44
        var i = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        var all = [[String]]()
        var row = [String]()
        var field = [UInt8]()
        var quoted = false
        var ended = false
        var width = 0
        var count = 0
        while i < bytes.count {
            let b = bytes[i]
            i += 1
            if quoted {
                if b == 34 {
                    if i < bytes.count && bytes[i] == 34 {
                        field.append(b)
                        i += 1
                    } else {
                        quoted = false
                        ended = true
                    }
                } else {
                    field.append(b)
                }
                continue
            }
            if b == 34 && field.isEmpty && !ended {
                quoted = true
                continue
            }
            if b != separator && b != 13 && b != 10 {
                guard !ended else { throw ErhuError.server(String(localized: "Invalid quoted field")) }
                field.append(b)
                continue
            }
            row.append(String(decoding: field, as: UTF8.self))
            field.removeAll(keepingCapacity: true)
            ended = false
            count += 1
            guard row.count <= 512 && count <= 1_500_000 else {
                throw ErhuError.server(String(localized: "Table too large. Open Source to view the file."))
            }
            if b == separator { continue }
            if b == 13 && i < bytes.count && bytes[i] == 10 { i += 1 }
            width = max(width, row.count)
            all.append(row)
            row = []
            if all.count.isMultiple(of: 512) { try Task.checkCancellation() }
        }
        guard !quoted else { throw ErhuError.server(String(localized: "Invalid quoted field")) }
        if ended || !field.isEmpty || !row.isEmpty {
            row.append(String(decoding: field, as: UTF8.self))
            width = max(width, row.count)
            all.append(row)
        }
        guard width <= 512, count + (row.isEmpty ? 0 : 1) <= 1_500_000 else {
            throw ErhuError.server(String(localized: "Table too large. Open Source to view the file."))
        }
        let header = all.first ?? []
        columns = (0..<width).map { header.indices.contains($0) && !header[$0].isEmpty ? header[$0] : "#\($0 + 1)" }
        rows = Array(all.dropFirst())
    }

    func value(_ row: Int, _ column: Int) -> String {
        guard rows.indices.contains(row), rows[row].indices.contains(column) else { return "" }
        return rows[row][column]
    }

    static func number(_ text: String) -> Double? {
        let text = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
        guard let result = Double(text.hasSuffix("%") ? String(text.dropLast()) : text), result.isFinite else {
            return nil
        }
        return result
    }

    struct Options: Equatable, Sendable {
        var filter = "", sort: Int?, descending = false
        var selected = [Int]()
    }

    struct Series: Sendable, Identifiable {
        struct Point: Identifiable, Sendable {
            let id: Int
            let number: Double
        }
        let id: String
        let average: Double
        let low: Double
        let high: Double
        let points: [Point]
    }

    struct ViewData: Sendable {
        var order = [Int]()
        var series = [Series]()
        var differences = [Int: Set<Int>]()
    }

    func view(_ options: Options, comparing other: DataTable?) throws -> ViewData {
        var result = ViewData()
        var order =
            options.filter.isEmpty
            ? Array(rows.indices)
            : rows.indices.filter { i in
                rows[i].contains { $0.localizedCaseInsensitiveContains(options.filter) }
            }
        try Task.checkCancellation()
        if let col = options.sort {
            let values = rows.indices.map { Self.number(value($0, col)) }
            order.sort { a, b in
                let i = options.descending ? b : a
                let j = options.descending ? a : b
                if let x = values[i], let y = values[j] { return x < y }
                if values[i] != nil || values[j] != nil { return values[i] != nil }
                return value(i, col).localizedStandardCompare(value(j, col)) == .orderedAscending
            }
        }
        result.order = order
        if let other {
            var lookup = [String: Int]()
            for i in other.rows.indices { lookup[other.value(i, 0)] = i }
            let columnsByName = columns.map { other.columns.firstIndex(of: $0) }
            for i in order {
                guard let j = lookup[value(i, 0)] else {
                    result.differences[i] = [0]
                    continue
                }
                for c in rows[i].indices where columnsByName[c].map({ other.value(j, $0) }) != value(i, c) {
                    result.differences[i, default: []].insert(c)
                }
            }
        }
        for c in options.selected where columns.indices.contains(c) {
            try Task.checkCancellation()
            var points = [Series.Point]()
            var low = Double.infinity
            var high = -Double.infinity
            var total = 0.0
            var count = 0
            let step = max(1, order.count / 1000)
            for (n, i) in order.enumerated() {
                guard let number = Self.number(value(i, c)) else { continue }
                low = min(low, number)
                high = max(high, number)
                total += number
                if count == 0 || n.isMultiple(of: step) || n == order.count - 1 {
                    points.append(.init(id: n + 1, number: number))
                }
                count += 1
            }
            if count > 0 {
                let name = columns.firstIndex(of: columns[c]) == c ? columns[c] : "\(columns[c]) (#\(c+1))"
                result.series.append(
                    Series(id: name, average: total / Double(count), low: low, high: high, points: points))
            }
        }
        return result
    }
}
