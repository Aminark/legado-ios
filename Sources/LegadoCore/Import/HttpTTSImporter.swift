import Foundation

public enum HttpTTSImporter {
    public static func decode(_ data: Data) throws -> [HttpTTS] {
        guard let text = documentText(data) else { throw Failure.encoding }
        let json = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard let first = json.first else { throw Failure.empty }

        let decoder = JSONDecoder()
        let utf8 = Data(json.utf8)
        let engines: [HttpTTS]
        do {
            switch first {
            case "{": engines = [try decoder.decode(HttpTTS.self, from: utf8)]
            case "[": engines = try decoder.decode([HttpTTS].self, from: utf8)
            default: throw Failure.invalidJSON
            }
        } catch {
            throw Failure.invalidJSON
        }
        guard !engines.isEmpty else { throw Failure.empty }

        var available: [HttpTTS] = []
        for (index, engine) in engines.enumerated() where !engine.isRetiredNextEngine {
            guard !engine.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !engine.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Failure.missingFields(index + 1)
            }
            available.append(engine)
        }
        guard !available.isEmpty else { throw Failure.retired }
        return available
    }

    private static func documentText(_ data: Data) -> String? {
        if let encoding = HTTPTextDecoder.bomEncoding(data) {
            return String(data: HTTPTextDecoder.removingBOM(data), encoding: encoding)
        }
        // A JSON delimiter or leading ASCII whitespace reveals the byte order
        // of unmarked UTF-16/32 before a UTF-8 or GB18030 decode is attempted.
        if data.starts(with: [0, 0]) { return String(data: data, encoding: .utf32BigEndian) }
        if data.dropFirst().starts(with: [0, 0, 0]) { return String(data: data, encoding: .utf32LittleEndian) }
        if data.first == 0 { return String(data: data, encoding: .utf16BigEndian) }
        if data.dropFirst().first == 0 { return String(data: data, encoding: .utf16LittleEndian) }
        return String(data: data, encoding: .utf8)
            ?? HTTPTextDecoder.encoding(named: "GB18030").flatMap { String(data: data, encoding: $0) }
    }

    enum Failure: LocalizedError, Equatable {
        case encoding, empty, invalidJSON, missingFields(Int), retired

        var errorDescription: String? {
            switch self {
            case .encoding: "无法读取朗读引擎文件的文字编码，请使用 UTF-8、UTF-16 或 GB18030。"
            case .empty: "朗读引擎 JSON 为空，请选择包含引擎的文件。"
            case .invalidJSON: "无法解析朗读引擎 JSON，请选择包含引擎对象或引擎数组的文件。"
            case .missingFields(let index): "第 \(index) 个朗读引擎缺少名称（name）或请求地址（url）。"
            case .retired: "Next 引擎已停用。"
            }
        }
    }
}
