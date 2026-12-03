import OTEngine

public struct ChatMessage: Sendable, Equatable, Codable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public struct WorkerHello: Sendable, Equatable {
    public let proto: Int
    public let tensixRunner: String
    public let ttnn: String
    public let device: DeviceInfo?
}

enum RequestType: String, Codable, Sendable {
    case hello, load, generate, cancel, encode, render, unload, exit
}

struct WorkerRequest: Codable, Sendable {
    var type: RequestType
    var proto: Int?
    var dir: String?
    var maxSeq: Int?
    var trace: Bool?
    var traceMB: Int?
    var deviceID: Int?
    var kernels: Bool?
    var id: String?
    var tokens: [UInt32]?
    var maxNew: Int?
    var stopIDs: [UInt32]?
    var text: String?
    var messages: [ChatMessage]?
    var think: Bool?

    private enum CodingKeys: String, CodingKey {
        case type, proto, dir, maxSeq = "max_seq", trace, traceMB = "trace_mb", deviceID = "device_id", kernels
        case id, tokens, maxNew = "max_new", stopIDs = "stop_ids", text, messages, think
    }
}

enum ReplyType: String, Codable, Sendable {
    case hello, loaded, token, done, error, encoded, rendered, unloaded
}

struct WorkerReply: Codable, Sendable {
    let type: ReplyType
    let proto: Int?
    let tensixRunner: String?
    let ttnn: String?
    let device: DeviceInfo?
    let family: String?
    let maxSeq: Int?
    let seconds: Double?
    let id: String?
    let token: UInt32?
    let reason: DoneInfo.Reason?
    let nPrompt: Int?
    let nNew: Int?
    let prefillS: Double?
    let decodeS: Double?
    let cpuS: Double?
    let kind: String?
    let msg: String?
    let ids: [UInt32]?
    let text: String?

    private enum CodingKeys: String, CodingKey {
        case type, proto, tensixRunner = "tensix_runner", ttnn, device, family, maxSeq = "max_seq", seconds
        case id, token = "t", reason, nPrompt = "n_prompt", nNew = "n_new", prefillS = "prefill_s"
        case decodeS = "decode_s", cpuS = "cpu_s", kind, msg, ids, text
    }
}
