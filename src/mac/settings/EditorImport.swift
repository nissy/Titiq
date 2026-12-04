// Copyright 2026 Mozcot contributors.
// SPDX-License-Identifier: BSD-3-Clause
import Foundation

struct EditorInputError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum EditorImport {
    case table, personalPreset, englishDictionary

    func read(_ url: URL) throws -> Data {
        let maxBytes: Int
        switch self {
        case .table: maxBytes = 100 * 1024 - 1
        case .personalPreset: maxBytes = 64 * 1024
        case .englishDictionary: maxBytes = 2 * 1024 * 1024
        }
        let file = url.resolvingSymlinksInPath()
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw EditorInputError("通常のファイルを選択してください。")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: maxBytes + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= maxBytes else {
                throw EditorInputError("読み込めるファイルは \(maxBytes) バイトまでです。")
            }
        }
        return data
    }

    func readTable(_ url: URL) throws -> String {
        let data = try read(url)
        guard !data.contains(0), let text = decodeTableBytes(data) else {
            throw EditorInputError("NUL文字を含まないUTF-8のテーブルを選択してください。")
        }
        return text
    }
}
