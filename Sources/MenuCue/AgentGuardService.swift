import AppKit
import Darwin
import Foundation
import IOKit.pwr_mgt

enum AgentRunState: String, Codable, Equatable, Sendable {
  case running
  case waitingInput = "waiting_input"
  case completed
  case failed
  case idle
}

struct AgentGuardSettings: Codable, Equatable, Sendable {
  var isEnabled: Bool
  var preventSleepWhileRunning: Bool
  var notifyOnCompletion: Bool
  var minimumRunSecondsForAlert: Int
  var monitoredProcessNames: [String]

  static let defaultMonitoredProcesses: [String] = [
    "claude",
    "codex",
    "opencode",
    "aider",
    "cursor-agent",
    "gemini",
    "swift-build",
    "xcodebuild",
    "cargo",
  ]

  static let `default` = AgentGuardSettings(
    isEnabled: true,
    preventSleepWhileRunning: true,
    notifyOnCompletion: true,
    minimumRunSecondsForAlert: 20,
    monitoredProcessNames: defaultMonitoredProcesses
  )

  init(
    isEnabled: Bool = true,
    preventSleepWhileRunning: Bool = true,
    notifyOnCompletion: Bool = true,
    minimumRunSecondsForAlert: Int = 20,
    monitoredProcessNames: [String] = defaultMonitoredProcesses
  ) {
    self.isEnabled = isEnabled
    self.preventSleepWhileRunning = preventSleepWhileRunning
    self.notifyOnCompletion = notifyOnCompletion
    self.minimumRunSecondsForAlert = minimumRunSecondsForAlert
    self.monitoredProcessNames = monitoredProcessNames
  }

  private enum CodingKeys: String, CodingKey {
    case isEnabled
    case preventSleepWhileRunning
    case notifyOnCompletion
    case minimumRunSecondsForAlert
    case monitoredProcessNames
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    preventSleepWhileRunning =
      try container.decodeIfPresent(Bool.self, forKey: .preventSleepWhileRunning) ?? true
    notifyOnCompletion =
      try container.decodeIfPresent(Bool.self, forKey: .notifyOnCompletion) ?? true
    minimumRunSecondsForAlert =
      try container.decodeIfPresent(Int.self, forKey: .minimumRunSecondsForAlert) ?? 20
    monitoredProcessNames =
      try container.decodeIfPresent([String].self, forKey: .monitoredProcessNames)
      ?? Self.defaultMonitoredProcesses
  }

  var normalized: AgentGuardSettings {
    var seen = Set<String>()
    var cleaned: [String] = []
    for raw in monitoredProcessNames {
      let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard !token.isEmpty, seen.insert(token).inserted else { continue }
      cleaned.append(token)
    }
    if cleaned.isEmpty {
      cleaned = Self.defaultMonitoredProcesses
    }
    return AgentGuardSettings(
      isEnabled: isEnabled,
      preventSleepWhileRunning: preventSleepWhileRunning,
      notifyOnCompletion: notifyOnCompletion,
      minimumRunSecondsForAlert: min(600, max(5, minimumRunSecondsForAlert)),
      monitoredProcessNames: cleaned
    )
  }
}

/// Optional JSON payload written by Claude Code / Codex / shell hooks to `~/.menucue/agent-status.json`.
struct AgentHookPayload: Codable, Equatable, Sendable {
  let agent: String
  let state: AgentRunState
  var task: String?
  var quotaRemainingPercent: Int?
  var resetAt: String?
  var updatedAt: Date?

  static func decode(from data: Data) -> AgentHookPayload? {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    if let payload = try? decoder.decode(AgentHookPayload.self, from: data) {
      return payload
    }
    let fallback = JSONDecoder()
    return try? fallback.decode(AgentHookPayload.self, from: data)
  }
}

struct DetectedAgentProcess: Equatable, Sendable {
  let pid: Int32
  let executableName: String
}

struct TrackedAgentSession: Identifiable, Equatable, Sendable {
  let id: String
  let name: String
  let pid: Int32?
  let startedAt: Date
  let state: AgentRunState
  let taskSummary: String?
  let quotaRemainingPercent: Int?
}

struct AgentGuardEvent: Equatable, Sendable {
  let id: String
  let agentName: String
  let state: AgentRunState
  let durationSeconds: TimeInterval?
  let taskSummary: String?
  let occurredAt: Date
}

/// Pure, deterministic state tracker for active AI agent / build processes and hook updates.
struct AgentGuardTracker {
  private struct ActiveProcessRecord {
    let pid: Int32
    let name: String
    let startedAt: Date
  }

  private var activeProcesses: [Int32: ActiveProcessRecord] = [:]
  private var lastHookSignature: String?
  private var lastHookStartedAt: Date?

  mutating func reset() {
    activeProcesses.removeAll()
    lastHookSignature = nil
    lastHookStartedAt = nil
  }

  mutating func step(
    processes: [DetectedAgentProcess],
    hookPayload: AgentHookPayload?,
    hookFileModificationDate: Date?,
    now: Date,
    minimumRunSeconds: TimeInterval
  ) -> (sessions: [TrackedAgentSession], events: [AgentGuardEvent], shouldKeepAwake: Bool) {
    var emittedEvents: [AgentGuardEvent] = []
    let seenPIDs = Set(processes.map(\.pid))

    // 1. Register newly observed processes.
    for proc in processes {
      if activeProcesses[proc.pid] == nil {
        activeProcesses[proc.pid] = ActiveProcessRecord(
          pid: proc.pid,
          name: Self.displayName(for: proc.executableName),
          startedAt: now
        )
      }
    }

    // 2. Detect finished processes that ran long enough to matter.
    let vanishedPIDs = activeProcesses.keys.filter { !seenPIDs.contains($0) }
    for pid in vanishedPIDs {
      guard let record = activeProcesses.removeValue(forKey: pid) else { continue }
      let elapsed = max(0, now.timeIntervalSince(record.startedAt))
      if elapsed >= minimumRunSeconds {
        emittedEvents.append(
          AgentGuardEvent(
            id: "agent-proc-\(pid)-\(Int64(now.timeIntervalSince1970))",
            agentName: record.name,
            state: .completed,
            durationSeconds: elapsed,
            taskSummary: nil,
            occurredAt: now
          )
        )
      }
    }

    // 3. Merge optional hook status file (fresh within 30 minutes).
    var sessions: [TrackedAgentSession] = activeProcesses.values
      .sorted { $0.startedAt < $1.startedAt }
      .map { record in
        TrackedAgentSession(
          id: "proc:\(record.pid)",
          name: record.name,
          pid: record.pid,
          startedAt: record.startedAt,
          state: .running,
          taskSummary: nil,
          quotaRemainingPercent: nil
        )
      }

    if let hook = hookPayload {
      let freshnessAnchor = hook.updatedAt ?? hookFileModificationDate ?? now
      let age = abs(now.timeIntervalSince(freshnessAnchor))
      if age <= 1_800 {
        let display = Self.displayName(for: hook.agent)
        let signature =
          "\(hook.agent)|\(hook.state.rawValue)|\(hook.task ?? "")|\(Int64(freshnessAnchor.timeIntervalSince1970))"

        switch hook.state {
        case .running:
          if lastHookStartedAt == nil {
            lastHookStartedAt = freshnessAnchor
          }
          sessions.insert(
            TrackedAgentSession(
              id: "hook:\(hook.agent.lowercased())",
              name: display,
              pid: nil,
              startedAt: lastHookStartedAt ?? freshnessAnchor,
              state: .running,
              taskSummary: hook.task,
              quotaRemainingPercent: hook.quotaRemainingPercent
            ),
            at: 0
          )
        case .waitingInput, .completed, .failed:
          if lastHookSignature != signature {
            let duration = lastHookStartedAt.map { max(0, now.timeIntervalSince($0)) }
            emittedEvents.append(
              AgentGuardEvent(
                id: "agent-hook-\(signature)",
                agentName: display,
                state: hook.state,
                durationSeconds: duration,
                taskSummary: hook.task,
                occurredAt: now
              )
            )
            lastHookSignature = signature
          }
          if hook.state != .running {
            lastHookStartedAt = nil
          }
          if hook.state == .waitingInput {
            sessions.insert(
              TrackedAgentSession(
                id: "hook:\(hook.agent.lowercased())",
                name: display,
                pid: nil,
                startedAt: freshnessAnchor,
                state: .waitingInput,
                taskSummary: hook.task,
                quotaRemainingPercent: hook.quotaRemainingPercent
              ),
              at: 0
            )
          }
        case .idle:
          lastHookStartedAt = nil
        }
      }
    }

    let shouldKeepAwake = sessions.contains { $0.state == .running }
    return (sessions, emittedEvents, shouldKeepAwake)
  }

  static func displayName(for raw: String) -> String {
    switch raw.lowercased() {
    case "claude": return "Claude Code"
    case "codex": return "Codex"
    case "opencode": return "OpenCode"
    case "aider": return "Aider"
    case "cursor-agent": return "Cursor Agent"
    case "gemini": return "Gemini CLI"
    case "swift-build": return "Swift Build"
    case "xcodebuild": return "Xcode Build"
    case "cargo": return "Cargo Build"
    default: return raw
    }
  }
}

/// Zero-fork in-process Darwin process scanner (`proc_listallpids` + `proc_pidpath`).
enum DarwinAgentProcessScanner {
  static func scan(matchingProcessNames names: Set<String>) -> [DetectedAgentProcess] {
    guard !names.isEmpty else { return [] }
    let byteCapacity = proc_listallpids(nil, 0)
    guard byteCapacity > 0 else { return [] }
    let pidCount = Int(byteCapacity) / MemoryLayout<pid_t>.stride + 32
    var pids = [pid_t](repeating: 0, count: pidCount)
    let actualBytes = pids.withUnsafeMutableBufferPointer { buffer in
      proc_listallpids(buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.stride))
    }
    guard actualBytes > 0 else { return [] }
    let count = Int(actualBytes) / MemoryLayout<pid_t>.stride

    let selfPID = getpid()
    var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    var results: [DetectedAgentProcess] = []
    results.reserveCapacity(8)

    for index in 0..<count {
      let pid = pids[index]
      guard pid > 1, pid != selfPID else { continue }
      let len = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
      guard len > 0 else { continue }
      let fullPath = String(cString: pathBuffer)
      let baseName = URL(fileURLWithPath: fullPath).lastPathComponent.lowercased()
      if names.contains(baseName) {
        results.append(DetectedAgentProcess(pid: pid, executableName: baseName))
      }
    }
    return results
  }
}

/// Native AI Agent & long-build guard service.
///
/// - Zero subprocess spawning (`proc_listallpids` + `proc_pidpath` in-process, < 1 ms).
/// - Low-frequency 12-second timer with 3-second tolerance; pauses completely when disabled or asleep.
/// - Holds `IOPMAssertion` (`PreventUserIdleSystemSleep`) while an AI agent or build is running,
///   and releases it automatically as soon as the task completes.
/// - Dispatches completion / waiting-for-input alerts through MenuCue's multi-channel outbox
///   (System, Bark, Feishu, Telegram, Webhook) AND fires a subtle Notch Cue.
final class AgentGuardService: ObservableObject {
  @Published private(set) var activeSessions: [TrackedAgentSession] = []
  @Published private(set) var isKeepingAwake = false
  @Published private(set) var recentEvents: [AgentGuardEvent] = []
  @Published private(set) var lastQuotaPercent: Int?

  static let statusFileURL: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".menucue", isDirectory: true)
    .appendingPathComponent("agent-status.json")

  static let claudeHookSnippet: String = """
  mkdir -p ~/.menucue && printf '{"agent":"claude","state":"waiting_input","task":"Waiting for review","updatedAt":"%s"}\\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > ~/.menucue/agent-status.json
  """

  private let queue = DispatchQueue(label: "com.tagzxia.app.menucue.agent-guard", qos: .utility)
  private let pollInterval: TimeInterval = 12
  private var settings: AgentGuardSettings = .default
  private var tracker = AgentGuardTracker()
  private var timer: Timer?
  private var assertionID: IOPMAssertionID = 0
  private var hasAssertion = false
  private var isSystemAsleep = false
  private var sleepObserver: NSObjectProtocol?
  private var wakeObserver: NSObjectProtocol?
  private var onEvent: ((AgentGuardEvent) -> Void)?

  init() {
    let center = NSWorkspace.shared.notificationCenter
    sleepObserver = center.addObserver(
      forName: NSWorkspace.willSleepNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.isSystemAsleep = true
    }
    wakeObserver = center.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.isSystemAsleep = false
      self?.pollOnce()
    }
  }

  deinit {
    stop()
    let center = NSWorkspace.shared.notificationCenter
    if let sleepObserver { center.removeObserver(sleepObserver) }
    if let wakeObserver { center.removeObserver(wakeObserver) }
  }

  func configure(
    settings: AgentGuardSettings,
    onEvent: @escaping (AgentGuardEvent) -> Void
  ) {
    self.onEvent = onEvent
    apply(settings: settings)
  }

  func apply(settings newSettings: AgentGuardSettings) {
    let normalized = newSettings.normalized
    self.settings = normalized
    if normalized.isEnabled {
      startTimerIfNeeded()
      pollOnce()
    } else {
      stopTimer()
      tracker.reset()
      releaseKeepAwakeAssertion()
      activeSessions = []
    }
  }

  func pollOnce() {
    guard settings.isEnabled, !isSystemAsleep else { return }
    let currentSettings = settings
    let matchNames = Set(currentSettings.monitoredProcessNames)
    let statusURL = Self.statusFileURL

    queue.async { [weak self] in
      let processes = DarwinAgentProcessScanner.scan(matchingProcessNames: matchNames)
      var hookPayload: AgentHookPayload?
      var hookModDate: Date?
      if let attrs = try? FileManager.default.attributesOfItem(atPath: statusURL.path),
         let modDate = attrs[.modificationDate] as? Date,
         let data = try? Data(contentsOf: statusURL)
      {
        hookPayload = AgentHookPayload.decode(from: data)
        hookModDate = modDate
      }

      let now = Date()
      DispatchQueue.main.async {
        guard let self, self.settings.isEnabled else { return }
        let outcome = self.tracker.step(
          processes: processes,
          hookPayload: hookPayload,
          hookFileModificationDate: hookModDate,
          now: now,
          minimumRunSeconds: TimeInterval(currentSettings.minimumRunSecondsForAlert)
        )
        if self.activeSessions != outcome.sessions {
          self.activeSessions = outcome.sessions
        }
        if let quota = hookPayload?.quotaRemainingPercent {
          self.lastQuotaPercent = quota
        }
        if currentSettings.preventSleepWhileRunning && outcome.shouldKeepAwake {
          self.acquireKeepAwakeAssertion()
        } else {
          self.releaseKeepAwakeAssertion()
        }
        if !outcome.events.isEmpty {
          self.recentEvents = Array((outcome.events + self.recentEvents).prefix(10))
          if currentSettings.notifyOnCompletion {
            for event in outcome.events {
              self.onEvent?(event)
            }
          }
        }
      }
    }
  }

  func stop() {
    stopTimer()
    releaseKeepAwakeAssertion()
  }

  static func formatDuration(_ seconds: TimeInterval) -> String {
    let total = max(1, Int(seconds.rounded()))
    if total < 60 { return "\(total)s" }
    let minutes = total / 60
    let rem = total % 60
    if minutes < 60 {
      return rem > 0 ? "\(minutes)m \(rem)s" : "\(minutes)m"
    }
    let hours = minutes / 60
    let remMin = minutes % 60
    return remMin > 0 ? "\(hours)h \(remMin)m" : "\(hours)h"
  }

  private func startTimerIfNeeded() {
    guard timer == nil else { return }
    let t = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
      self?.pollOnce()
    }
    t.tolerance = 3.0
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }

  private func stopTimer() {
    timer?.invalidate()
    timer = nil
  }

  private func acquireKeepAwakeAssertion() {
    guard !hasAssertion else { return }
    var id: IOPMAssertionID = 0
    let result = IOPMAssertionCreateWithName(
      kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
      IOPMAssertionLevel(kIOPMAssertionLevelOn),
      "MenuCue AI Agent Guard" as CFString,
      &id
    )
    if result == kIOReturnSuccess {
      assertionID = id
      hasAssertion = true
      isKeepingAwake = true
    }
  }

  private func releaseKeepAwakeAssertion() {
    guard hasAssertion else {
      isKeepingAwake = false
      return
    }
    IOPMAssertionRelease(assertionID)
    assertionID = 0
    hasAssertion = false
    isKeepingAwake = false
  }
}
