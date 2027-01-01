import Foundation

/// Decodes the latest HSI JSON once per window: ``Synheart/currentHSIPayload``
/// may be read many times between windows, and each read would otherwise parse
/// the whole payload again.
final class HSIPayloadCache {
    private let lock = NSLock()
    private var raw: String?
    private var decoded: [String: Any]?

    /// The decoded object for `json`, from the cache when `json` is the one
    /// decoded last. `nil` for `nil`, for malformed JSON, and for JSON that is
    /// not an object.
    func payload(for json: String?) -> [String: Any]? {
        guard let json else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let raw, raw == json { return decoded }
        let value = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        raw = json
        decoded = value
        return value
    }
}
