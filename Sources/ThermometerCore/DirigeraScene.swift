// ABOUTME: The two safety scenes Termometri keeps on the DIRIGERA hub, so the heater turns off even when the Mac cannot
// ABOUTME: Builds the JSON the hub accepted on 2026-12-09, recognizes those scenes in its replies, plans what to create and delete
import Foundation

/// A scene the hub runs on its own. `maxDuration` turns the outlet off a fixed time after any switch-on, however
/// it was switched on; `dailyOff` turns it off every day at a fixed time, in the hub's local time.
public struct DirigeraSafetyScene: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case maxDuration(seconds: Int)
        /// Minutes after midnight.
        case dailyOff(minute: Int)
    }

    /// Scenes whose name starts like this and that still have a safety scene's shape are Termometri's: it may delete
    /// them, and never touches any other.
    public static let namePrefix = "Termometri: "
    static let everyDay = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]

    public let outletID: String
    public let kind: Kind

    private init(outletID: String, kind: Kind) {
        self.outletID = outletID
        self.kind = kind
    }

    public static func maxDuration(outletID: String, seconds: TimeInterval) -> DirigeraSafetyScene {
        DirigeraSafetyScene(outletID: outletID, kind: .maxDuration(seconds: max(1, Int(seconds.rounded(.up)))))
    }

    /// 24:00 is midnight.
    public static func dailyOff(outletID: String, minute: Int) -> DirigeraSafetyScene {
        let day = 24 * 60
        return DirigeraSafetyScene(outletID: outletID, kind: .dailyOff(minute: (minute % day + day) % day))
    }

    /// The name the scene gets on the hub, shown in the IKEA app.
    public var name: String {
        switch kind {
        case .maxDuration(let seconds): return "\(Self.namePrefix)spegne dopo \((seconds + 59) / 60) min"
        case .dailyOff(let minute): return "\(Self.namePrefix)spegne alle \(Self.clock(minute))"
        }
    }

    /// The body of POST /v1/scenes.
    func body() throws -> Data {
        let icon: String
        let trigger: [String: Any]
        let switchOn: Bool
        switch kind {
        case .maxDuration(let seconds):
            // Started by the outlet turning on, whoever turned it on. The action keeps it on; at the end of the
            // duration the hub turns it off, and an outlet already off stays off.
            icon = "scenes_clean_sparkles"
            trigger = ["type": "event",
                       "trigger": ["days": Self.everyDay, "deviceId": outletID, "filter": ["attribute": ["isOn": true]]],
                       "endTriggerEvent": ["type": "duration", "trigger": ["duration": seconds]]]
            switchOn = true
        case .dailyOff(let minute):
            icon = "scenes_moon"
            trigger = ["type": "time", "trigger": ["days": Self.everyDay, "time": Self.clock(minute)]]
            switchOn = false
        }
        let scene: [String: Any] = [
            "info": ["name": name, "icon": icon],
            "type": "customScene",
            "triggers": [trigger],
            "actions": [["id": outletID, "type": "device", "enabled": true, "attributes": ["isOn": switchOn]]]
        ]
        return try JSONSerialization.data(withJSONObject: scene, options: [.sortedKeys])
    }

    /// The safety scene a hub reply describes, or nil for any other scene: one the user made, one changed in the
    /// IKEA app, or one in a format this version does not know. The `app` trigger the hub adds to every scene is ignored.
    public static func parse(_ data: Data) -> DirigeraSafetyScene? {
        (try? JSONDecoder().decode(RawScene.self, from: data)).flatMap(DirigeraSafetyScene.init(raw:))
    }

    fileprivate init?(raw scene: RawScene) {
        let triggers = scene.triggers.filter { $0.type != "app" }
        guard triggers.count == 1, scene.actions.count == 1, let trigger = triggers.first, let action = scene.actions.first,
              trigger.disabled != true, action.type == "device", action.enabled != false,
              let days = trigger.trigger?.days, Set(days) == Set(Self.everyDay),
              let isOn = action.attributes?.isOn else { return nil }
        switch trigger.type {
        case "event":
            guard isOn, trigger.trigger?.deviceId == action.id, trigger.trigger?.filter?.attribute?.isOn == true,
                  let end = trigger.endTriggerEvent, end.type == "duration",
                  let seconds = end.trigger?.duration, seconds > 0 else { return nil }
            self.init(outletID: action.id, kind: .maxDuration(seconds: seconds))
        case "time":
            guard !isOn, trigger.endTriggerEvent == nil,
                  let time = trigger.trigger?.time, let minute = Self.minute(of: time) else { return nil }
            self.init(outletID: action.id, kind: .dailyOff(minute: minute))
        default:
            return nil
        }
    }

    /// What to create and what to delete so that, among Termometri's scenes, the hub keeps exactly one per wanted
    /// scene. Duplicates and old settings go; the user's own scenes stay, and so does a scene of Termometri changed in
    /// the IKEA app into something that is no longer a safety scene. Create before deleting.
    /// With `outlets`, only scenes for those outlets count as Termometri's.
    public static func changes(current: [DirigeraScene], wanted: [DirigeraSafetyScene], outlets: Set<String>? = nil)
        -> (create: [DirigeraSafetyScene], delete: [String]) {
        var ours = current.filter { scene in
            guard scene.name.hasPrefix(namePrefix), let safety = scene.safety else { return false }
            return outlets.map { $0.contains(safety.outletID) } ?? true
        }
        var create: [DirigeraSafetyScene] = []
        for scene in wanted {
            if let index = ours.firstIndex(where: { $0.safety == scene }) {
                ours.remove(at: index)
            } else {
                create.append(scene)
            }
        }
        return (create, ours.map(\.id))
    }

    private static func clock(_ minute: Int) -> String {
        String(format: "%02d:%02d", minute / 60, minute % 60)
    }

    /// "HH:mm" only, the form Termometri sends.
    private static func minute(of time: String) -> Int? {
        let parts = time.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.count == 2 && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let hour = Int(parts[0]), let minute = Int(parts[1]), hour < 24, minute < 60 else { return nil }
        return hour * 60 + minute
    }
}

/// A scene as GET /v1/scenes lists it.
public struct DirigeraScene: Equatable, Sendable {
    public let id: String
    public let name: String
    /// Set when the scene has the shape of a safety scene, whatever its name.
    public let safety: DirigeraSafetyScene?

    private struct Listed: Decodable {
        private struct Info: Decodable {
            let name: String?
        }
        private enum Keys: String, CodingKey {
            case id, info
        }
        let scene: DirigeraScene

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            let id = try container.decode(String.self, forKey: .id)
            let name = (try? container.decode(Info.self, forKey: .info))?.name ?? ""
            // A scene in a shape this version does not know is listed anyway, as a scene that is not a safety one.
            let safety = (try? RawScene(from: decoder)).flatMap(DirigeraSafetyScene.init(raw:))
            scene = DirigeraScene(id: id, name: name, safety: safety)
        }
    }

    public static func decodeList(_ data: Data) throws -> [DirigeraScene] {
        do {
            return try JSONDecoder().decode([Listed].self, from: data).map(\.scene)
        } catch {
            throw DirigeraError.malformedResponse
        }
    }
}

/// The parts of a scene that tell a safety scene apart. Anything else in the hub's reply is ignored.
private struct RawScene: Decodable {
    struct Condition: Decodable {
        struct Filter: Decodable {
            struct Attribute: Decodable {
                let isOn: Bool?
            }
            let attribute: Attribute?
        }
        let days: [String]?
        let deviceId: String?
        let filter: Filter?
        let time: String?
        let duration: Int?
    }
    struct End: Decodable {
        let type: String
        let trigger: Condition?
    }
    struct Trigger: Decodable {
        let type: String
        let disabled: Bool?
        let trigger: Condition?
        let endTriggerEvent: End?
    }
    struct Action: Decodable {
        struct Attributes: Decodable {
            let isOn: Bool?
        }
        let id: String
        let type: String
        let enabled: Bool?
        let attributes: Attributes?
    }
    let triggers: [Trigger]
    let actions: [Action]
}
