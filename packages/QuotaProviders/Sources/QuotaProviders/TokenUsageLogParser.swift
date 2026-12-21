import Foundation
import CoreFoundation
import CryptoKit
import QuotaCore

/// Ephemeral keyed 128-bit digest used inside in-memory token usage aggregation
/// and per-file caches so raw paths, session IDs, and message/response IDs never
/// survive in cached state.
struct TokenUsageOpaqueDigest: Hashable, Sendable {
    let hi: UInt64
    let lo: UInt64

    static func make(_ string: String, using key: SymmetricKey) -> Self {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(string.utf8), using: key)
        return mac.withUnsafeBytes { raw in
            let hi = raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
            let lo = raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
            return Self(hi: hi, lo: lo)
        }
    }
}

/// Compact pricing tier identity limited strictly to public directory-priced
/// model names. Unknown or custom model strings map to `nil` immediately at
/// parse time and never survive in memory.
enum TokenUsagePricingModel: UInt8, Equatable, Sendable {
    case gpt6Astra, gpt61Sol, gpt6Luna, gpt6Sol, gpt56Sol, gpt56Terra
    case claudeOpus46, claudeOpus47, claudeOpus48, claudeOpus5, claudeOpus55
    case claudeSonnet46, claudeSonnet5, claudeSonnet55, claudeHaiku45

    init?(agent: TokenUsageAgent, model: String?) {
        guard let model else { return nil }
        switch (agent, model) {
        case (.codex, "gpt-6-astra"): self = .gpt6Astra
        case (.codex, "gpt-6.1-sol"): self = .gpt61Sol
        case (.codex, "gpt-6-luna"): self = .gpt6Luna
        case (.codex, "gpt-6-sol"): self = .gpt6Sol
        case (.codex, "gpt-5.6-sol"): self = .gpt56Sol
        case (.codex, "gpt-5.6-terra"): self = .gpt56Terra
        case (.claudeCode, "claude-opus-4-6"): self = .claudeOpus46
        case (.claudeCode, "claude-opus-4-7"): self = .claudeOpus47
        case (.claudeCode, "claude-opus-4-8"): self = .claudeOpus48
        case (.claudeCode, "claude-opus-5"): self = .claudeOpus5
        case (.claudeCode, "claude-opus-5-5"): self = .claudeOpus55
        case (.claudeCode, "claude-sonnet-4-6"): self = .claudeSonnet46
        case (.claudeCode, "claude-sonnet-5"): self = .claudeSonnet5
        case (.claudeCode, "claude-sonnet-5-5"): self = .claudeSonnet55
        case (.claudeCode, "claude-haiku-4-5"): self = .claudeHaiku45
        default: return nil
        }
    }

    var canonicalName: String {
        switch self {
        case .gpt6Astra: "gpt-6-astra"
        case .gpt61Sol: "gpt-6.1-sol"
        case .gpt6Luna: "gpt-6-luna"
        case .gpt6Sol: "gpt-6-sol"
        case .gpt56Sol: "gpt-5.6-sol"
        case .gpt56Terra: "gpt-5.6-terra"
        case .claudeOpus46: "claude-opus-4-6"
        case .claudeOpus47: "claude-opus-4-7"
        case .claudeOpus48: "claude-opus-4-8"
        case .claudeOpus5: "claude-opus-5"
        case .claudeOpus55: "claude-opus-5-5"
        case .claudeSonnet46: "claude-sonnet-4-6"
        case .claudeSonnet5: "claude-sonnet-5"
        case .claudeSonnet55: "claude-sonnet-5-5"
        case .claudeHaiku45: "claude-haiku-4-5"
        }
    }
}

/// Zero-allocation RFC 8259 JSON object validator and top-level record filter.
/// Skips allocating Foundation object trees for irrelevant transcript lines
/// (such as response_item/attachment payloads) while preserving strict syntax
/// validation so malformed rows still mark partial coverage.
enum FastJSONLineInspector {
    enum Verdict: Equatable {
        case malformed
        case skip
        case parseFull
    }

    private enum RootType {
        case unset, relevant, eventMsg, other, ambiguous
    }

    private enum PayloadHint {
        case unset, relevant, other, ambiguous
    }

    static func inspect(_ data: Data, agent: TokenUsageAgent) -> Verdict {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return .malformed }
            var cursor = Cursor(base: base, count: raw.count, agent: agent)
            return cursor.inspectRoot()
        }
    }

    private struct Cursor {
        let base: UnsafePointer<UInt8>
        let count: Int
        let agent: TokenUsageAgent
        var index = 0
        var rootType: RootType = .unset
        var payloadHint: PayloadHint = .unset
        var hasMessageUsage = false

        private mutating func skipWhitespace() {
            while index < count {
                switch base[index] {
                case 0x20, 0x09, 0x0A, 0x0D: index += 1
                default: return
                }
            }
        }

        mutating func inspectRoot() -> Verdict {
            skipWhitespace()
            guard index < count, base[index] == 0x7B else { return .malformed } // '{'
            index += 1
            skipWhitespace()
            if index < count, base[index] == 0x7D { // '}'
                index += 1
                skipWhitespace()
                return index == count ? .skip : .malformed
            }
            while true {
                guard let key = parseStringSpan() else { return .malformed }
                if key.hasEscape {
                    // Rare escaped root key (e.g. \u0074ype): fall back safely.
                    rootType = .ambiguous
                }
                skipWhitespace()
                guard index < count, base[index] == 0x3A else { return .malformed } // ':'
                index += 1
                skipWhitespace()

                if !key.hasEscape && equalsASCII(key, "type") {
                    if rootType != .unset {
                        rootType = .ambiguous
                        if let early = validateValue(depth: 1) { return early }
                    } else if index < count, base[index] == 0x22 {
                        guard let value = parseStringSpan() else { return .malformed }
                        if value.hasEscape {
                            rootType = .ambiguous
                        } else {
                            switch agent {
                            case .claudeCode:
                                rootType = equalsASCII(value, "assistant") ? .relevant : .other
                            case .codex:
                                if equalsASCII(value, "session_meta")
                                    || equalsASCII(value, "turn_context")
                                    || equalsASCII(value, "token_usage_record") {
                                    // Relevant Codex record: hand off immediately to full parser.
                                    return .parseFull
                                } else if equalsASCII(value, "event_msg") {
                                    rootType = .eventMsg
                                    if payloadHint == .relevant || payloadHint == .ambiguous {
                                        return .parseFull
                                    }
                                } else {
                                    rootType = .other
                                }
                            }
                        }
                    } else {
                        rootType = .other
                        if let early = validateValue(depth: 1) { return early }
                    }
                } else if agent == .codex, !key.hasEscape, equalsASCII(key, "payload") {
                    if let early = inspectCodexPayload() { return early }
                } else if agent == .claudeCode, !key.hasEscape, equalsASCII(key, "message") {
                    if let early = inspectClaudeMessage() { return early }
                } else {
                    if let early = validateValue(depth: 1) { return early }
                }

                skipWhitespace()
                guard index < count else { return .malformed }
                let ch = base[index]
                if ch == 0x2C { // ','
                    index += 1
                    skipWhitespace()
                    continue
                }
                if ch == 0x7D { // '}'
                    index += 1
                    skipWhitespace()
                    guard index == count else { return .malformed }
                    switch agent {
                    case .claudeCode:
                        if rootType == .ambiguous { return .parseFull }
                        if rootType == .relevant && (hasMessageUsage || payloadHint == .ambiguous) { return .parseFull }
                        return .skip
                    case .codex:
                        if rootType == .ambiguous || rootType == .relevant { return .parseFull }
                        if rootType == .eventMsg && (payloadHint == .relevant || payloadHint == .ambiguous) { return .parseFull }
                        return .skip
                    }
                }
                return .malformed
            }
        }

        private mutating func inspectCodexPayload() -> Verdict? {
            guard index < count, base[index] == 0x7B else { return validateValue(depth: 1) }
            index += 1
            skipWhitespace()
            if index < count, base[index] == 0x7D {
                index += 1
                return nil
            }
            while true {
                guard let key = parseStringSpan() else { return .malformed }
                if key.hasEscape { payloadHint = .ambiguous }
                skipWhitespace()
                guard index < count, base[index] == 0x3A else { return .malformed }
                index += 1
                skipWhitespace()

                if !key.hasEscape && equalsASCII(key, "type") {
                    if payloadHint != .unset {
                        payloadHint = .ambiguous
                        if let early = validateValue(depth: 2) { return early }
                    } else if index < count, base[index] == 0x22 {
                        guard let value = parseStringSpan() else { return .malformed }
                        if value.hasEscape {
                            payloadHint = .ambiguous
                        } else if equalsASCII(value, "token_count") {
                            payloadHint = .relevant
                            if rootType == .eventMsg || rootType == .ambiguous { return .parseFull }
                        } else {
                            payloadHint = .other
                        }
                    } else {
                        payloadHint = .other
                        if let early = validateValue(depth: 2) { return early }
                    }
                } else {
                    if let early = validateValue(depth: 2) { return early }
                }

                skipWhitespace()
                guard index < count else { return .malformed }
                let ch = base[index]
                if ch == 0x2C {
                    index += 1
                    skipWhitespace()
                    continue
                }
                if ch == 0x7D {
                    index += 1
                    return nil
                }
                return .malformed
            }
        }

        private mutating func inspectClaudeMessage() -> Verdict? {
            guard index < count, base[index] == 0x7B else { return validateValue(depth: 1) }
            index += 1
            skipWhitespace()
            if index < count, base[index] == 0x7D {
                index += 1
                return nil
            }
            while true {
                guard let key = parseStringSpan() else { return .malformed }
                if key.hasEscape {
                    payloadHint = .ambiguous
                } else if equalsASCII(key, "usage") {
                    hasMessageUsage = true
                    if rootType == .relevant || rootType == .ambiguous { return .parseFull }
                }
                skipWhitespace()
                guard index < count, base[index] == 0x3A else { return .malformed }
                index += 1
                skipWhitespace()
                if let early = validateValue(depth: 2) { return early }
                skipWhitespace()
                guard index < count else { return .malformed }
                let ch = base[index]
                if ch == 0x2C {
                    index += 1
                    skipWhitespace()
                    continue
                }
                if ch == 0x7D {
                    index += 1
                    return nil
                }
                return .malformed
            }
        }

        private struct StringSpan {
            let start: Int
            let end: Int
            let hasEscape: Bool
        }

        private func equalsASCII(_ span: StringSpan, _ literal: StaticString) -> Bool {
            let length = span.end - span.start
            guard length == literal.utf8CodeUnitCount else { return false }
            let target = literal.utf8Start
            for offset in 0..<length {
                if base[span.start + offset] != target[offset] { return false }
            }
            return true
        }

        private mutating func validateValue(depth: Int) -> Verdict? {
            guard depth <= 256 else { return .parseFull }
            guard index < count else { return .malformed }
            switch base[index] {
            case 0x22: // '"'
                return parseStringSpan() == nil ? .malformed : nil
            case 0x7B: // '{'
                return validateObject(depth: depth + 1)
            case 0x5B: // '['
                return validateArray(depth: depth + 1)
            case 0x74: // 't' -> true
                guard index + 4 <= count,
                      base[index + 1] == 0x72, base[index + 2] == 0x75, base[index + 3] == 0x65 else { return .malformed }
                index += 4
                return nil
            case 0x66: // 'f' -> false
                guard index + 5 <= count,
                      base[index + 1] == 0x61, base[index + 2] == 0x6C, base[index + 3] == 0x73, base[index + 4] == 0x65 else { return .malformed }
                index += 5
                return nil
            case 0x6E: // 'n' -> null
                guard index + 4 <= count,
                      base[index + 1] == 0x75, base[index + 2] == 0x6C, base[index + 3] == 0x6C else { return .malformed }
                index += 4
                return nil
            case 0x2D, 0x30...0x39: // '-' or digit
                return validateNumber() ? nil : .malformed
            default:
                return .malformed
            }
        }

        private mutating func validateObject(depth: Int) -> Verdict? {
            guard depth <= 256 else { return .parseFull }
            index += 1 // '{'
            skipWhitespace()
            if index < count, base[index] == 0x7D {
                index += 1
                return nil
            }
            while true {
                guard parseStringSpan() != nil else { return .malformed }
                skipWhitespace()
                guard index < count, base[index] == 0x3A else { return .malformed }
                index += 1
                skipWhitespace()
                if let early = validateValue(depth: depth) { return early }
                skipWhitespace()
                guard index < count else { return .malformed }
                let ch = base[index]
                if ch == 0x2C {
                    index += 1
                    skipWhitespace()
                    continue
                }
                if ch == 0x7D {
                    index += 1
                    return nil
                }
                return .malformed
            }
        }

        private mutating func validateArray(depth: Int) -> Verdict? {
            guard depth <= 256 else { return .parseFull }
            index += 1 // '['
            skipWhitespace()
            if index < count, base[index] == 0x5D {
                index += 1
                return nil
            }
            while true {
                if let early = validateValue(depth: depth) { return early }
                skipWhitespace()
                guard index < count else { return .malformed }
                let ch = base[index]
                if ch == 0x2C {
                    index += 1
                    skipWhitespace()
                    continue
                }
                if ch == 0x5D {
                    index += 1
                    return nil
                }
                return .malformed
            }
        }

        private mutating func parseStringSpan() -> StringSpan? {
            guard index < count, base[index] == 0x22 else { return nil }
            index += 1
            let start = index
            var hasEscape = false
            while index < count {
                let byte = base[index]
                if byte == 0x22 { // '"'
                    let end = index
                    index += 1
                    return StringSpan(start: start, end: end, hasEscape: hasEscape)
                }
                if byte == 0x5C { // '\'
                    hasEscape = true
                    index += 1
                    guard index < count else { return nil }
                    switch base[index] {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        index += 1
                    case 0x75: // \uXXXX
                        guard index + 4 < count,
                              isHex(base[index + 1]), isHex(base[index + 2]),
                              isHex(base[index + 3]), isHex(base[index + 4]) else { return nil }
                        index += 5
                    default:
                        return nil
                    }
                } else if byte < 0x20 {
                    return nil
                } else if byte < 0x80 {
                    index += 1
                } else {
                    // Strict UTF-8 sequence validation to match JSONSerialization.
                    if (0xC2...0xDF).contains(byte) {
                        guard index + 1 < count, (base[index + 1] & 0xC0) == 0x80 else { return nil }
                        index += 2
                    } else if (0xE0...0xEF).contains(byte) {
                        guard index + 2 < count else { return nil }
                        let b1 = base[index + 1], b2 = base[index + 2]
                        guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return nil }
                        if byte == 0xE0 && b1 < 0xA0 { return nil }
                        if byte == 0xED && b1 >= 0xA0 { return nil } // UTF-16 surrogates
                        index += 3
                    } else if (0xF0...0xF4).contains(byte) {
                        guard index + 3 < count else { return nil }
                        let b1 = base[index + 1], b2 = base[index + 2], b3 = base[index + 3]
                        guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return nil }
                        if byte == 0xF0 && b1 < 0x90 { return nil }
                        if byte == 0xF4 && b1 > 0x8F { return nil }
                        index += 4
                    } else {
                        return nil
                    }
                }
            }
            return nil
        }

        private func isHex(_ byte: UInt8) -> Bool {
            (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
        }

        private mutating func validateNumber() -> Bool {
            if index < count, base[index] == 0x2D { index += 1 }
            guard index < count else { return false }
            let first = base[index]
            if first == 0x30 {
                index += 1
            } else if (0x31...0x39).contains(first) {
                index += 1
                while index < count, (0x30...0x39).contains(base[index]) { index += 1 }
            } else {
                return false
            }
            if index < count, base[index] == 0x2E { // '.'
                index += 1
                guard index < count, (0x30...0x39).contains(base[index]) else { return false }
                while index < count, (0x30...0x39).contains(base[index]) { index += 1 }
            }
            if index < count, base[index] == 0x65 || base[index] == 0x45 { // 'e' / 'E'
                index += 1
                if index < count, base[index] == 0x2B || base[index] == 0x2D { index += 1 }
                guard index < count, (0x30...0x39).contains(base[index]) else { return false }
                while index < count, (0x30...0x39).contains(base[index]) { index += 1 }
            }
            return true
        }
    }
}

/// Native, offline JSONL normalization. Only numeric usage and ephemeral dedupe keys survive a line.
/// This does not invoke an agent, read auth files, make a provider request, or infer usage from quotas.
public struct TokenUsageLogAccumulator {
    struct CountsKey: Hashable, Sendable {
        let nonCachedInput: Int64
        let cacheRead: Int64
        let cacheWrite: Int64
        let output: Int64

        init(_ counts: TokenUsageCounts) {
            nonCachedInput = counts.nonCachedInput
            cacheRead = counts.cacheRead
            cacheWrite = counts.cacheWrite
            output = counts.output
        }
    }

    struct Event: Sendable {
        let date: Date
        let tokens: TokenUsageCounts
        var model: TokenUsagePricingModel? = nil
        var requestInput: Int64? = nil
        var cacheWriteOneHour: Int64? = nil
        var cacheTTLConflict = false
        // At most eight known distributions per message. Exceeding the bound
        // makes its price unknown; no earlier constraint is silently discarded.
        var knownCacheTTLs: [Int64: Int64] = [:]
        var requestTokens: TokenUsageCounts? = nil
    }

    struct Request: Sendable {
        let event: Event
        let cumulative: TokenUsageCounts
    }

    /// Privacy-preserving per-file parsed summary for incremental in-memory reuse.
    /// Stores only keyed opaque digests, numeric token counts, timestamps,
    /// fixed diagnostic codes, and compact directory-pricing enum tags.
    struct ParsedFileContribution: Sendable {
        let events: [TokenUsageOpaqueDigest: Event]
        let codexCounters: [TokenUsageOpaqueDigest: [CountsKey: Event]]
        let codexRequests: [TokenUsageOpaqueDigest: [TokenUsageOpaqueDigest: Request]]
        let codexConflictedRequests: [TokenUsageOpaqueDigest: Set<TokenUsageOpaqueDigest>]
        let incomplete: Bool
        let recognizedEvents: Int
        let reasons: [String: Int]

        var storedEventCount: Int {
            events.count
                + codexCounters.values.reduce(0) { $0 + $1.count }
                + codexRequests.values.reduce(0) { $0 + $1.count }
        }
    }

    private struct CodexFile {
        var session: String?
        var sessionDigest: TokenUsageOpaqueDigest?
        var forked = false
        var requestSession: String?
        var turnModels: [String: TokenUsagePricingModel] = [:]
        var activeContextModel: TokenUsagePricingModel?
    }

    public let agent: TokenUsageAgent
    private let keySalt: SymmetricKey
    private var events: [TokenUsageOpaqueDigest: Event] = [:]
    private var codexCounters: [TokenUsageOpaqueDigest: [CountsKey: Event]] = [:]
    private var distinctCodexCounters = 0
    private var codexRequests: [TokenUsageOpaqueDigest: [TokenUsageOpaqueDigest: Request]] = [:]
    // Bounded by distinct request IDs. A conflicted identity never becomes
    // trusted again when another replay happens to match its first payload.
    private var codexConflictedRequests: [TokenUsageOpaqueDigest: Set<TokenUsageOpaqueDigest>] = [:]
    private var distinctRequests = 0
    private var codex = CodexFile()
    public private(set) var incomplete = false
    public private(set) var recognizedEvents = 0
    public private(set) var reasons: [String: Int] = [:]

    public init(agent: TokenUsageAgent) {
        self.agent = agent
        self.keySalt = SymmetricKey(size: .bits256)
    }

    init(agent: TokenUsageAgent, keySalt: SymmetricKey) {
        self.agent = agent
        self.keySalt = keySalt
    }

    public mutating func beginFile() { codex = CodexFile() }
    public mutating func markIncomplete(_ reason: String = "read_failure") {
        incomplete = true; reasons[reason, default: 0] += 1
        // An unreadable/skipped row may have changed the active model. Keep
        // numeric counters, but never carry legacy fallback pricing across a gap.
        if agent == .codex { codex.activeContextModel = nil }
    }

    public mutating func consume(_ line: Data) {
        guard !line.isEmpty else { return }
        guard line.count <= 2_097_152 else { markIncomplete("malformed_rows"); return }
        switch FastJSONLineInspector.inspect(line, agent: agent) {
        case .malformed:
            markIncomplete("malformed_rows")
            return
        case .skip:
            return
        case .parseFull:
            break
        }
        autoreleasepool {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                markIncomplete("malformed_rows")
                return
            }
            switch agent {
            case .claudeCode: claude(object)
            case .codex: consumeCodex(object)
            }
        }
    }

    func exportContribution() -> ParsedFileContribution {
        var cleanRequests = codexRequests
        for (session, conflicted) in codexConflictedRequests {
            for response in conflicted {
                cleanRequests[session]?.removeValue(forKey: response)
            }
            if cleanRequests[session]?.isEmpty == true {
                cleanRequests.removeValue(forKey: session)
            }
        }
        return ParsedFileContribution(
            events: events,
            codexCounters: codexCounters,
            codexRequests: cleanRequests,
            codexConflictedRequests: codexConflictedRequests,
            incomplete: incomplete,
            recognizedEvents: recognizedEvents,
            reasons: reasons
        )
    }

    mutating func merge(_ contribution: ParsedFileContribution) {
        recognizedEvents += contribution.recognizedEvents
        if contribution.incomplete { incomplete = true }
        for (reason, count) in contribution.reasons {
            reasons[reason, default: 0] += count
        }

        for (key, incoming) in contribution.events {
            if let old = events[key] {
                events[key] = Self.mergeClaudeEvent(old, incoming)
            } else {
                guard events.count < 200_000 else { markIncomplete("event_limit"); continue }
                events[key] = incoming
            }
        }

        for (session, counters) in contribution.codexCounters {
            for (countsKey, incoming) in counters {
                if let existing = codexCounters[session]?[countsKey] {
                    let sameRequest = existing.requestTokens == incoming.requestTokens
                    codexCounters[session]?[countsKey] = Event(
                        date: min(existing.date, incoming.date),
                        tokens: existing.tokens,
                        model: existing.model == incoming.model ? existing.model : nil,
                        requestInput: sameRequest ? existing.requestInput : nil,
                        requestTokens: sameRequest ? existing.requestTokens : nil
                    )
                } else {
                    guard distinctCodexCounters < 200_000 else { markIncomplete("event_limit"); continue }
                    codexCounters[session, default: [:]][countsKey] = incoming
                    distinctCodexCounters += 1
                }
            }
        }

        for (session, conflicted) in contribution.codexConflictedRequests {
            codexConflictedRequests[session, default: []].formUnion(conflicted)
            for response in conflicted {
                codexRequests[session]?.removeValue(forKey: response)
            }
        }

        for (session, requests) in contribution.codexRequests {
            for (response, incoming) in requests {
                if codexConflictedRequests[session]?.contains(response) == true {
                    markIncomplete("conflicting_request_rows")
                    continue
                }
                if let old = codexRequests[session]?[response] {
                    guard old.event.tokens == incoming.event.tokens, old.cumulative == incoming.cumulative else {
                        codexConflictedRequests[session, default: []].insert(response)
                        markIncomplete("conflicting_request_rows")
                        continue
                    }
                    codexRequests[session]?[response] = Request(
                        event: Event(
                            date: min(old.event.date, incoming.event.date),
                            tokens: old.event.tokens,
                            model: old.event.model == incoming.event.model ? old.event.model : nil,
                            requestInput: old.event.requestInput
                        ),
                        cumulative: old.cumulative
                    )
                } else {
                    guard distinctRequests < 200_000 else { markIncomplete("event_limit"); continue }
                    codexRequests[session, default: [:]][response] = incoming
                    distinctRequests += 1
                }
            }
        }
    }

    private static func mergeClaudeEvent(_ old: Event, _ incoming: Event) -> Event {
        var ttlConflict = old.cacheTTLConflict || incoming.cacheTTLConflict
        var known = old.knownCacheTTLs
        for (write, hour) in incoming.knownCacheTTLs {
            for (previousWrite, previousHour) in known {
                if write >= previousWrite {
                    ttlConflict = ttlConflict || hour < previousHour || write - hour < previousWrite - previousHour
                } else {
                    ttlConflict = ttlConflict || previousHour < hour || previousWrite - previousHour < write - hour
                }
            }
            if known[write] == nil {
                if known.count >= 8 { ttlConflict = true }
                else { known[write] = hour }
            }
        }
        let aggregateWrite = max(old.tokens.cacheWrite, incoming.tokens.cacheWrite)
        let hour = known[aggregateWrite]
        return Event(
            date: min(old.date, incoming.date),
            tokens: TokenUsageCounts(
                nonCachedInput: max(old.tokens.nonCachedInput, incoming.tokens.nonCachedInput),
                cacheRead: max(old.tokens.cacheRead, incoming.tokens.cacheRead),
                cacheWrite: aggregateWrite,
                output: max(old.tokens.output, incoming.tokens.output)
            ),
            model: old.model == incoming.model ? old.model : nil,
            cacheWriteOneHour: ttlConflict ? nil : hour,
            cacheTTLConflict: ttlConflict,
            knownCacheTTLs: known
        )
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite, value.doubleValue.rounded() == value.doubleValue,
              value.doubleValue >= 0, value.doubleValue <= 2_251_799_813_685_247 else { return nil }
        return value.int64Value
    }
    private static func optionalInteger(_ object: [String: Any], _ key: String) -> Int64? {
        object[key] == nil ? 0 : integer(object[key])
    }
    private mutating func insert(_ key: String, date: Date, counts: TokenUsageCounts, mergeStreaming: Bool = false,
                                 model: TokenUsagePricingModel? = nil, cacheWriteOneHour: Int64? = nil) {
        guard counts.isValid, key.utf8.count <= 1024 else { markIncomplete("invalid_usage_rows"); return }
        recognizedEvents += 1
        let digest = TokenUsageOpaqueDigest.make(key, using: keySalt)
        let incoming = Event(
            date: date,
            tokens: counts,
            model: model,
            cacheWriteOneHour: cacheWriteOneHour,
            knownCacheTTLs: cacheWriteOneHour.map { [counts.cacheWrite: $0] } ?? [:]
        )
        if let old = events[digest] {
            if mergeStreaming {
                // Claude logs streaming snapshots of the same message. Keep final counters,
                // with original attribution; never add partial and final representations.
                events[digest] = Self.mergeClaudeEvent(old, incoming)
            }
            return
        }
        guard events.count < 200_000 else { markIncomplete("event_limit"); return }
        events[digest] = incoming
    }
    private mutating func claude(_ object: [String: Any]) {
        guard object["type"] as? String == "assistant", let message = object["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any] else { return }
        guard let id = message["id"] as? String, !id.isEmpty,
              let timestamp = object["timestamp"] as? String, let date = QuotaRules.date(timestamp),
              let input = Self.integer(usage["input_tokens"]), let output = Self.integer(usage["output_tokens"]),
              let read = Self.optionalInteger(usage, "cache_read_input_tokens"),
              let write = Self.optionalInteger(usage, "cache_creation_input_tokens") else { markIncomplete("invalid_usage_rows"); return }
        // Anthropic input_tokens EXCLUDES both cache categories. Anthropic message IDs
        // identify the response even when requestId is absent in a streaming row.
        var hour: Int64? = write == 0 ? 0 : nil
        if let creation = usage["cache_creation"] as? [String: Any],
           let five = Self.optionalInteger(creation, "ephemeral_5m_input_tokens"),
           let one = Self.optionalInteger(creation, "ephemeral_1h_input_tokens"), five + one == write { hour = one }
        insert("claude/" + id, date: date,
               counts: TokenUsageCounts(nonCachedInput: input, cacheRead: read, cacheWrite: write, output: output),
               mergeStreaming: true, model: Self.pricingModel(agent: .claudeCode, value: message["model"]), cacheWriteOneHour: hour)
    }
    private static func pricingModel(agent: TokenUsageAgent, value: Any?) -> TokenUsagePricingModel? {
        guard let value = value as? String,
              value.range(of: "^[a-z0-9][a-z0-9._-]{0,99}$", options: .regularExpression) != nil else { return nil }
        return TokenUsagePricingModel(agent: agent, model: value)
    }
    private static func identity(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= 160 else { return nil }
        return value
    }
    private static func codexUsage(_ raw: [String: Any]) -> TokenUsageCounts? {
        guard let input = integer(raw["input_tokens"]), let output = integer(raw["output_tokens"]),
              let read = optionalInteger(raw, "cached_input_tokens"),
              let write = optionalInteger(raw, "cache_write_input_tokens"), read + write <= input,
              let total = optionalInteger(raw, "total_tokens"), raw["total_tokens"] == nil || total == input + output,
              let reasoning = optionalInteger(raw, "reasoning_output_tokens"), reasoning <= output else { return nil }
        // Input INCLUDES cached reads/writes; reasoning is a subset of output.
        return TokenUsageCounts(nonCachedInput: input - read - write, cacheRead: read, cacheWrite: write, output: output)
    }
    private mutating func consumeCodex(_ object: [String: Any]) {
        let isContext = object["type"] as? String == "turn_context"
        if isContext { codex.activeContextModel = nil }
        guard let payload = object["payload"] as? [String: Any] else {
            if isContext { markIncomplete("invalid_usage_rows") }
            return
        }
        if object["type"] as? String == "session_meta" {
            guard let id = payload["id"] as? String, !id.isEmpty, id.utf8.count <= 160 else { markIncomplete("invalid_usage_rows"); return }
            // Codex may persist copied ancestor metadata inside a fork. The first
            // session_meta is canonical; later rows must never replace its identity.
            guard codex.session == nil else { return }
            codex.session = id
            codex.sessionDigest = TokenUsageOpaqueDigest.make(id, using: keySalt)
            codex.requestSession = Self.identity(payload["session_id"]) ?? id
            let source = payload["source"] as? [String: Any]
            codex.forked = ["forked_from_id", "forkedFromId", "parent_session_id", "parentSessionId"].contains { payload[$0] is String }
                || source?["subagent"] != nil
                || payload["source"] as? String == "subagent" || payload["history_base_thread_id"] != nil
                || payload["subagent_history_start_ordinal"] != nil || payload["history_base"] != nil || payload["historyBase"] != nil
            return
        }
        if object["type"] as? String == "turn_context" {
            // Legacy token_count lacks a turn ID. Bind only to the preceding
            // context in this file; an absent/invalid context clears the model.
            let parsedModel = Self.pricingModel(agent: .codex, value: payload["model"] ?? payload["model_name"])
            codex.activeContextModel = parsedModel
            if let turn = Self.identity(payload["turn_id"]), payload["model"] != nil || payload["model_name"] != nil {
                if codex.turnModels.count < 10_000 || codex.turnModels[turn] != nil {
                    codex.turnModels[turn] = parsedModel
                }
                else { markIncomplete("event_limit") }
            }
            return
        }
        if object["type"] as? String == "token_usage_record" {
            guard let session = codex.session, let sessionDigest = codex.sessionDigest,
                  let thread = Self.identity(payload["thread_id"]), thread == session,
                  payload["session_id"] == nil || Self.identity(payload["session_id"]) == codex.requestSession else {
                markIncomplete("unowned_request_rows"); return
            }
            guard let response = Self.identity(payload["response_id"]),
                  let timestamp = object["timestamp"] as? String, let date = QuotaRules.date(timestamp),
                  let usage = (payload["usage"] as? [String: Any]).flatMap(Self.codexUsage),
                  let total = (payload["thread_token_usage"] as? [String: Any]).flatMap(Self.codexUsage),
                  total.nonCachedInput >= usage.nonCachedInput, total.cacheRead >= usage.cacheRead,
                  total.cacheWrite >= usage.cacheWrite, total.output >= usage.output else {
                markIncomplete("invalid_usage_rows"); return
            }
            let model = payload["model"] != nil || payload["model_name"] != nil
                ? Self.pricingModel(agent: .codex, value: payload["model"] ?? payload["model_name"])
                : Self.identity(payload["turn_id"]).flatMap { codex.turnModels[$0] }
            let event = Event(date: date, tokens: usage, model: model,
                              requestInput: usage.nonCachedInput + usage.cacheRead + usage.cacheWrite)
            recognizedEvents += 1
            let responseDigest = TokenUsageOpaqueDigest.make(response, using: keySalt)
            if codexConflictedRequests[sessionDigest]?.contains(responseDigest) == true {
                markIncomplete("conflicting_request_rows"); return
            }
            if let old = codexRequests[sessionDigest]?[responseDigest] {
                guard old.event.tokens == usage, old.cumulative == total else {
                    codexConflictedRequests[sessionDigest, default: []].insert(responseDigest)
                    markIncomplete("conflicting_request_rows"); return
                }
                // Replayed/restamped responses retain their original date. Conflicting
                // model evidence remains unpriced instead of borrowing a known model.
                codexRequests[sessionDigest]?[responseDigest] = Request(event: Event(date: min(old.event.date, date), tokens: usage,
                    model: old.event.model == model ? model : nil, requestInput: event.requestInput), cumulative: total)
            } else {
                guard distinctRequests < 200_000 else { markIncomplete("event_limit"); return }
                codexRequests[sessionDigest, default: [:]][responseDigest] = Request(event: event, cumulative: total)
                distinctRequests += 1
            }
            return
        }
        guard object["type"] as? String == "event_msg", payload["type"] as? String == "token_count" else { return }
        // Forked rollouts can re-stamp inherited events with the child's time.
        // Without stable response IDs the inherited/native boundary is ambiguous.
        // Owned request-ledger rows above remain usable; ambiguous legacy fork
        // and subagent rows cannot prove where inherited history ends.
        guard !codex.forked else { markIncomplete("ambiguous_fork_rows"); return }
        // Null info is an ordinary rate-limit-only notification, not a zero usage record.
        guard let info = payload["info"] as? [String: Any] else { return }
        guard let sessionDigest = codex.sessionDigest, let timestamp = object["timestamp"] as? String,
              let date = QuotaRules.date(timestamp), let raw = info["total_token_usage"] as? [String: Any],
              raw["total_tokens"] != nil, let total = Self.codexUsage(raw) else { markIncomplete("invalid_usage_rows"); return }
        // Codex input includes cached input; reasoning is already inside output.
        // Cache writes are validated as another subset of inclusive input.
        recognizedEvents += 1
        let countsKey = CountsKey(total)
        let last = (info["last_token_usage"] as? [String: Any]).flatMap(Self.codexUsage)
        let model = info["model"] != nil || info["model_name"] != nil
            ? Self.pricingModel(agent: .codex, value: info["model"] ?? info["model_name"])
            : (payload["turn_id"] != nil
                ? Self.identity(payload["turn_id"]).flatMap { codex.turnModels[$0] }
                : codex.activeContextModel)
        if let existing = codexCounters[sessionDigest]?[countsKey] {
            // A replay may re-stamp a copied event. Keep its earliest original
            // attribution and never treat the emission timestamp as request identity.
            let sameRequest = existing.requestTokens == last
            let merged = Event(date: min(existing.date, date), tokens: total,
                model: existing.model == model ? model : nil,
                requestInput: sameRequest ? existing.requestInput : nil,
                requestTokens: sameRequest ? existing.requestTokens : nil)
            codexCounters[sessionDigest]?[countsKey] = merged
        } else {
            guard distinctCodexCounters < 200_000 else { markIncomplete("event_limit"); return }
            codexCounters[sessionDigest, default: [:]][countsKey] = Event(date: date, tokens: total, model: model,
                requestInput: last.map { $0.nonCachedInput + $0.cacheRead + $0.cacheWrite }, requestTokens: last)
            distinctCodexCounters += 1
        }
    }
    public func result(timeZone: TimeZone, since: Date, through: Date) -> (buckets: [TokenUsageBucket], latest: Date?, incomplete: Bool, costs: [TokenUsageCostBucket], reasons: [String: Int]) {
        var totals: [String: TokenUsageCounts] = [:]
        var partial = incomplete
        var diagnostics = reasons
        func gap(_ reason: String) { partial = true; diagnostics[reason, default: 0] += 1 }
        var latest: Date?
        var normalized = Array(events.values)
        for (session, counters) in codexCounters {
            if !(codexConflictedRequests[session]?.isEmpty ?? true) {
                // Conflicting cumulative boundaries cannot safely identify a
                // legacy prefix/mirror. Exclude this session's legacy counters
                // rather than reintroducing a tombstoned request through them.
                for event in counters.values where event.tokens.total > 0 { gap("unreconciled_legacy_rows") }
                continue
            }
            let requests = Array(codexRequests[session]?.values ?? Dictionary<TokenUsageOpaqueDigest, Request>().values)
            let firstLedger = requests.min { $0.event.date < $1.event.date }
            let firstRequest = firstLedger?.event.date
            let mirrors = Set(requests.map { CountsKey($0.cumulative) })
            var highWater = TokenUsageCounts.zero
            for event in counters.values.sorted(by: { ($0.date, $0.tokens.total) < ($1.date, $1.tokens.total) }) {
                let total = event.tokens
                guard total.nonCachedInput >= highWater.nonCachedInput, total.cacheRead >= highWater.cacheRead,
                      total.cacheWrite >= highWater.cacheWrite, total.output >= highWater.output else {
                    // Rewind/reset/replay makes attribution ambiguous. Keep the
                    // monotonic high-water mark rather than counting old work again.
                    gap("counter_rewinds"); continue
                }
                let delta = TokenUsageCounts(nonCachedInput: total.nonCachedInput - highWater.nonCachedInput,
                    cacheRead: total.cacheRead - highWater.cacheRead, cacheWrite: total.cacheWrite - highWater.cacheWrite,
                    output: total.output - highWater.output)
                highWater = total
                if mirrors.contains(CountsKey(total)) { continue }
                if let firstRequest, event.date >= firstRequest {
                    // Without a response identity after ledger adoption, a legacy
                    // delta may already be covered by a ledger row. Keep it unknown.
                    if delta.total > 0 { gap("unreconciled_legacy_rows") }; continue
                }
                if let firstLedger {
                    let accumulated = firstLedger.cumulative, request = firstLedger.event.tokens
                    // A legacy prefix must fit the request ledger's inherited
                    // baseline in every component. Otherwise its counter scope
                    // differs and adding it would invent/double-count work.
                    guard total.nonCachedInput <= accumulated.nonCachedInput - request.nonCachedInput,
                          total.cacheRead <= accumulated.cacheRead - request.cacheRead,
                          total.cacheWrite <= accumulated.cacheWrite - request.cacheWrite,
                          total.output <= accumulated.output - request.output else {
                        if delta.total > 0 { gap("unreconciled_legacy_rows") }; continue
                    }
                }
                normalized.append(Event(date: event.date, tokens: delta, model: event.model,
                    requestInput: event.requestTokens == delta ? event.requestInput : nil))
            }
        }
        for (session, requests) in codexRequests {
            normalized += requests.filter { codexConflictedRequests[session]?.contains($0.key) != true }.values.map(\.event)
        }
        var costs: [String: (usd: Double, priced: Int64, unknown: Int64)] = [:]
        // One thread-local formatter per result, not one formatter allocation
        // for every historical request in a multi-gigabyte cold scan.
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = TokenUsageCalendar.calendar(in: timeZone)
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = timeZone; dayFormatter.dateFormat = "yyyy-MM-dd"
        for event in normalized {
            guard event.date <= through else { gap("future_usage_rows"); continue }
            latest = max(latest ?? event.date, event.date)
            guard event.date >= since else { continue }
            let day = dayFormatter.string(from: event.date)
            guard let sum = (totals[day] ?? .zero).adding(event.tokens) else { gap("aggregate_overflow"); continue }
            totals[day] = sum
            let price = TokenUsagePricing.standardUSD(agent: agent, model: event.model?.canonicalName, counts: event.tokens,
                requestInput: event.requestInput, cacheWriteOneHour: event.cacheWriteOneHour)
            var cost = costs[day] ?? (0, 0, 0)
            if let price { cost.usd += price; cost.priced += event.tokens.total }
            else { cost.unknown += event.tokens.total }
            costs[day] = cost
        }
        return (totals.keys.sorted().map { TokenUsageBucket(day: $0, agent: agent, tokens: totals[$0]!) }, latest, partial,
                costs.keys.sorted().map { let cost = costs[$0]!; return TokenUsageCostBucket(day: $0, agent: agent,
                    standardUSD: cost.priced > 0 ? cost.usd : nil, pricedTokens: cost.priced, unpricedTokens: cost.unknown) }, diagnostics)
    }
}
