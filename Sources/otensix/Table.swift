// SPDX-License-Identifier: Apache-2.0

func printTable(_ headers: [String], rows: [[String]]) {
    let widths = headers.indices.map { column in
        max(headers[column].count, rows.map { $0[column].count }.max() ?? 0)
    }
    for row in [headers] + rows {
        print(row.enumerated().map { column, value in
            column == widths.count - 1 ? value
                : value + String(repeating: " ", count: widths[column] - value.count + 2)
        }.joined())
    }
}
