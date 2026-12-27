import Foundation
import Combine

func tr(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

extension LiveError {
    var message: String {
        switch self {
        case .screen: return tr("screenError")
        case .camera: return tr("cameraError")
        default: return tr(rawValue)
        }
    }
}

/// The log is scoped to this process. Only diagnostic fields may cross into it.
@MainActor
final class ActivityLog: ObservableObject {
    enum Level { case info, warning, error }

    struct Entry: Identifiable {
        let id = UUID()
        let time: String
        let level: Level
        let text: String
    }

    @Published private(set) var entries: [Entry] = []
    private var eventIDs: [String] = []
    private let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func add(_ text: String, _ level: Level = .info) {
        entries.append(Entry(time: clock.string(from:Date()), level:level, text:text))
        if entries.count > 200 { entries.removeFirst(entries.count - 200) }
    }

    func clear() {
        entries.removeAll()
    }

    func failure(_ stage: String, _ error: Error) {
        let native = error as NSError
        let detail = (error as? LiveError)?.message ?? "\(native.domain) (\(native.code))"
        add(stage + " · " + detail, .error)
    }

    // WebRTC and the sideband can both deliver one error. Never print request bodies, transcript,
    // tool arguments, URLs or free-form error messages that could echo a caller's input.
    func provider(_ event: Object, http: Int? = nil) {
        let inner = event["event"] as? Object ?? event
        let kind = inner["type"] as? String ?? ""
        guard http != nil || ["error","response.failed","response.incomplete","session.delegation.failed"].contains(kind) else { return }
        if let id = event["event_id"] as? String, !id.isEmpty {
            guard !eventIDs.contains(id) else { return }
            eventIDs.append(id)
            if eventIDs.count > 64 { eventIDs.removeFirst() }
        }
        let response = inner["response"] as? Object
        let error = inner["error"] as? Object ?? response?["error"] as? Object ?? response?["incomplete_details"] as? Object
        var parts = [http.map { "HTTP \($0)" } ?? kind]
        for key in ["code","type","param","reason"] {
            guard let value = error?[key] as? String, !value.lowercased().contains("sk-"),
                  value.range(of: #"^[a-zA-Z0-9_.\[\]-]{1,96}$"#,options:.regularExpression) != nil,
                  !parts.contains(value) else { continue }
            parts.append(value)
        }
        let message = (error?["message"] as? String ?? "").lowercased()
        if message.contains("model") && (message.contains("not found") || message.contains("access") || message.contains("does not exist")) {
            parts.append(tr("account"))
        } else if message.contains("not supported") || message.contains("unsupported") {
            parts.append(tr("logUnsupported"))
        } else if message.contains("rate limit") || message.contains("quota") {
            parts.append(tr("limited"))
        } else if message.contains("api key") {
            parts.append(tr("invalidKey"))
        } else if parts.count == 1 {
            parts.append(tr("response"))
        }
        add(parts.joined(separator:" · "), .error)
    }
}
