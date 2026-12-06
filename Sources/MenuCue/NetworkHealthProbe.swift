import CoreGraphics
import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration

enum WiFiChannelBand: String, Equatable, Codable, Sendable {
  case ghz2_4 = "2.4GHz"
  case ghz5 = "5GHz"
  case ghz6 = "6GHz"
  case unknown = "Unknown"
}

struct GatewayPingReading: Equatable, Sendable {
  let minMs: Double
  let avgMs: Double
  let maxMs: Double
  let packetLossPercent: Double
}

struct WiFiEnvironmentReading: Equatable, Sendable {
  let interfaceName: String
  let channelNumber: Int?
  let band: WiFiChannelBand
  let channelWidthMHz: Int?
  let rssi: Int?
  let transmitRateMbps: Double?
  let airDropMode: String?
  let awdlActive: Bool

  /// macOS AWDL / AirDrop operates on 5 GHz channel 149 (region-dependent, 149 in CN/US).
  /// Running a 5 GHz Wi-Fi AP on a non-149 channel while AirDrop is set to "Everyone" or
  /// AWDL is active forces periodic off-channel radio switching (~512 ms freezes).
  var isAWDLChannelConflict: Bool {
    guard band == .ghz5, let channel = channelNumber, channel != 149 else { return false }
    return isAirDropEveryone || awdlActive
  }

  /// True specifically when the user left AirDrop on "Everyone" on a non-149 5 GHz channel.
  /// Used for the gentle "you might have forgotten to switch AirDrop back" alert.
  var isAirDropEveryoneConflict: Bool {
    guard band == .ghz5, let channel = channelNumber, channel != 149 else { return false }
    return isAirDropEveryone
  }

  var isAirDropEveryone: Bool {
    airDropMode?.caseInsensitiveCompare("Everyone") == .orderedSame
  }

  var channelSummary: String {
    guard let channelNumber else { return "—" }
    if let width = channelWidthMHz, width > 0 {
      return "\(channelNumber) (\(band.rawValue), \(width)MHz)"
    }
    return "\(channelNumber) (\(band.rawValue))"
  }
}

struct ProxyHealthReading: Equatable, Sendable {
  let endpoint: String?
  let activeNode: String?
  let reachable: Bool
  let latencyMs: Double?
  let downloadSpeedBytesPerSecond: Double?
}

struct NetworkHealthSnapshot: Equatable, Sendable {
  var sampledAt: Date = Date()
  var primaryInterface: String?
  var gatewayIP: String?
  var gatewayPing: GatewayPingReading?
  var wifi: WiFiEnvironmentReading?
  var proxy: ProxyHealthReading?

  var isAWDLChannelConflict: Bool { wifi?.isAWDLChannelConflict ?? false }
  var isAirDropEveryoneConflict: Bool { wifi?.isAirDropEveryoneConflict ?? false }

  var gatewayDiagnosticHint: String {
    if let wifi, wifi.isAWDLChannelConflict {
      let modeText = wifi.airDropMode ?? "Active"
      return L10n.format(
        "Wi-Fi channel %@ conflicts with AWDL(149)/AirDrop (%@); switch AirDrop back to Contacts Only or pin 5GHz channel 149.",
        wifi.channelSummary,
        modeText
      )
    }
    if let gw = gatewayIP, let ping = gatewayPing {
      return L10n.format(
        "Gateway %@ RTT avg %.0fms / max %.0fms, loss %.0f%%.",
        gw,
        ping.avgMs,
        ping.maxMs,
        ping.packetLossPercent
      )
    }
    return L10n.string("Check Wi-Fi channel, AirDrop, or router link quality.")
  }

  var proxyDiagnosticHint: String {
    if let node = proxy?.activeNode, !node.isEmpty {
      if let speed = proxy?.downloadSpeedBytesPerSecond {
        return L10n.format(
          "Active node %@ · measured %@.",
          node,
          SystemMetricsFormatter.rate(speed)
        )
      }
      return L10n.format("Active node %@.", node)
    }
    if let endpoint = proxy?.endpoint {
      return L10n.format("Proxy %@.", endpoint)
    }
    return L10n.string("Direct internet path.")
  }
}

/// Low-overhead native macOS network health & diagnostics probe.
///
/// Uses `SCDynamicStore`, `CoreWLAN`, `CFPreferences`, `getifaddrs`, and `URLSession`
/// directly in-process (sub-millisecond) and only invokes `/sbin/ping` for ICMP gateway
/// jitter measurement off the main thread.
enum NetworkHealthProbe {

  struct DefaultRoute: Equatable, Sendable {
    let interface: String
    let router: String?
  }

  struct SystemHTTPProxy: Equatable, Sendable {
    let host: String
    let port: Int

    var endpointString: String { "\(host):\(port)" }
  }

  // MARK: - Native zero-subprocess readers

  static func isScreenLocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    if let locked = session["CGSSessionScreenIsLocked"] as? Bool { return locked }
    if let number = session["CGSSessionScreenIsLocked"] as? NSNumber { return number.boolValue }
    return false
  }

  /// Reads macOS's authoritative default IPv4 interface and gateway from `configd`.
  static func defaultIPv4Route() -> DefaultRoute? {
    guard let store = SCDynamicStoreCreate(nil, "com.tagzxia.app.menucue.net" as CFString, nil, nil),
      let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString)
        as? [String: Any],
      let interface = dict["PrimaryInterface"] as? String,
      !interface.isEmpty
    else { return nil }
    let router = dict["Router"] as? String
    return DefaultRoute(interface: interface, router: router?.isEmpty == false ? router : nil)
  }

  /// Reads true 64-bit per-interface byte counters via `NET_RT_IFLIST2` (`if_data64`),
  /// avoiding the 4.29 GiB 32-bit wrap-around in `getifaddrs`'s `if_data`.
  static func interfaceByteCounters64() -> [String: (input: UInt64, output: UInt64)] {
    var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
    var length: size_t = 0
    guard sysctl(&mib, u_int(mib.count), nil, &length, nil, 0) == 0, length > 0 else {
      return [:]
    }
    var buffer = [UInt8](repeating: 0, count: length)
    guard sysctl(&mib, u_int(mib.count), &buffer, &length, nil, 0) == 0 else {
      return [:]
    }

    var result: [String: (input: UInt64, output: UInt64)] = [:]
    let hdr2Size = MemoryLayout<if_msghdr2>.size
    let sdlHeaderSize = MemoryLayout<sockaddr_dl>.size
    let sdlDataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8

    buffer.withUnsafeBytes { raw in
      var offset = 0
      while offset + MemoryLayout<if_msghdr>.size <= length {
        let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
        let msgLen = Int(header.ifm_msglen)
        guard msgLen > 0, offset + msgLen <= length else { break }

        if Int32(header.ifm_type) == RTM_IFINFO2, offset + hdr2Size <= offset + msgLen {
          let header2 = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
          let sdlOffset = offset + hdr2Size
          if sdlOffset + sdlHeaderSize <= offset + msgLen {
            let sdl = raw.loadUnaligned(fromByteOffset: sdlOffset, as: sockaddr_dl.self)
            let nameLen = Int(sdl.sdl_nlen)
            let nameStart = sdlOffset + sdlDataOffset
            if nameLen > 0, nameStart + nameLen <= offset + msgLen {
              let name = String(decoding: buffer[nameStart..<(nameStart + nameLen)], as: UTF8.self)
              result[name] = (
                input: header2.ifm_data.ifi_ibytes,
                output: header2.ifm_data.ifi_obytes
              )
            }
          }
        }
        offset += msgLen
      }
    }
    return result
  }

  /// Computes a byte-rate delta that also tolerates a 32-bit counter wrap if a fallback
  /// path ever supplies 32-bit `if_data` values.
  static func wrapSafeByteDelta(from previous: UInt64, to current: UInt64) -> UInt64? {
    if current >= previous {
      return current - previous
    }
    let uint32Ceiling = UInt64(UInt32.max)
    // Only treat as a 32-bit wrap when both values fit in UInt32 and the jump is plausible
    // (previous was near the ceiling or wrapped once).
    if previous <= uint32Ceiling && current <= uint32Ceiling {
      let wrapped = (uint32Ceiling + 1 - previous) + current
      // Guard against a fresh interface reset where `previous` was small and `current` is tiny.
      return wrapped <= 2_000_000_000 ? wrapped : nil
    }
    return nil
  }

  static func systemHTTPProxy() -> SystemHTTPProxy? {
    guard let store = SCDynamicStoreCreate(nil, "com.tagzxia.app.menucue.proxy" as CFString, nil, nil),
      let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/Proxies" as CFString)
        as? [String: Any]
    else { return nil }

    let httpEnabled = (dict["HTTPEnable"] as? NSNumber)?.intValue == 1
    if httpEnabled,
      let host = dict["HTTPProxy"] as? String, !host.isEmpty,
      let port = (dict["HTTPPort"] as? NSNumber)?.intValue, port > 0
    {
      return SystemHTTPProxy(host: host, port: port)
    }
    let httpsEnabled = (dict["HTTPSEnable"] as? NSNumber)?.intValue == 1
    if httpsEnabled,
      let host = dict["HTTPSProxy"] as? String, !host.isEmpty,
      let port = (dict["HTTPSPort"] as? NSNumber)?.intValue, port > 0
    {
      return SystemHTTPProxy(host: host, port: port)
    }
    return nil
  }

  static func readWiFiEnvironment() -> WiFiEnvironmentReading? {
    guard let iface = CWWiFiClient.shared().interface(),
      let name = iface.interfaceName
    else { return nil }

    let channel = iface.wlanChannel()
    let band: WiFiChannelBand
    switch channel?.channelBand {
    case .band2GHz: band = .ghz2_4
    case .band5GHz: band = .ghz5
    case .band6GHz: band = .ghz6
    default: band = .unknown
    }

    let widthMHz: Int?
    switch channel?.channelWidth {
    case .width20MHz: widthMHz = 20
    case .width40MHz: widthMHz = 40
    case .width80MHz: widthMHz = 80
    case .width160MHz: widthMHz = 160
    default: widthMHz = nil
    }

    let rssi = iface.rssiValue()
    let txRate = iface.transmitRate()
    let airDrop = CFPreferencesCopyAppValue(
      "DiscoverableMode" as CFString,
      "com.apple.sharingd" as CFString
    ) as? String

    return WiFiEnvironmentReading(
      interfaceName: name,
      channelNumber: channel?.channelNumber,
      band: band,
      channelWidthMHz: widthMHz,
      rssi: rssi != 0 ? rssi : nil,
      transmitRateMbps: txRate > 0 ? txRate : nil,
      airDropMode: airDrop,
      awdlActive: isInterfaceRunning("awdl0")
    )
  }

  static func isInterfaceRunning(_ targetName: String) -> Bool {
    var addresses: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&addresses) == 0, let first = addresses else { return false }
    defer { freeifaddrs(addresses) }

    let activeMask = UInt32(IFF_UP | IFF_RUNNING)
    for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
      let item = pointer.pointee
      guard let name = item.ifa_name.map({ String(cString: $0) }), name == targetName else {
        continue
      }
      if (item.ifa_flags & activeMask) == activeMask {
        return true
      }
    }
    return false
  }

  // MARK: - Active network quality probes (background only)

  static func pingGateway(_ gateway: String, count: Int = 5) -> GatewayPingReading? {
    guard !gateway.isEmpty,
      gateway.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" })
    else { return nil }

    var runner = FixedCommandRunner()
    runner.timeout = 5
    // 5 packets @ 0.2s = ~0.8s wall clock, short enough to be invisible yet spans macOS's
    // 512 ms AWDL off-channel window so jitter spikes cannot hide between samples.
    guard
      let output = try? runner.run(
        "/sbin/ping",
        arguments: ["-c", String(max(1, count)), "-i", "0.2", "-W", "1000", gateway]
      )
    else {
      // `ping` returns exit status 2 on 100% packet loss; check stderr/stdout fallback via
      // dedicated runner that accepts exit code 2.
      return pingGatewayAllowingTotalLoss(gateway, count: count)
    }
    return parsePingOutput(output.standardOutput)
  }

  private static func pingGatewayAllowingTotalLoss(
    _ gateway: String,
    count: Int
  ) -> GatewayPingReading? {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/sbin/ping")
    process.arguments = ["-c", String(max(1, count)), "-i", "0.2", "-W", "1000", gateway]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      return nil
    }
    let deadline = DispatchTime.now() + 5
    while process.isRunning && DispatchTime.now() < deadline {
      Thread.sleep(forTimeInterval: 0.03)
    }
    if process.isRunning {
      process.terminate()
    }
    process.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let text = String(decoding: data, as: UTF8.self)
    return parsePingOutput(text)
  }

  static func parsePingOutput(_ output: String) -> GatewayPingReading? {
    var lossPercent: Double?
    if let range = output.range(of: #"([0-9]+(?:\.[0-9]+)?)% packet loss"#, options: .regularExpression) {
      let token = output[range].replacingOccurrences(of: "% packet loss", with: "")
      lossPercent = Double(token)
    }

    var minMs: Double?
    var avgMs: Double?
    var maxMs: Double?
    if let range = output.range(
      of: #"=\s*([0-9]+(?:\.[0-9]+)?)/([0-9]+(?:\.[0-9]+)?)/([0-9]+(?:\.[0-9]+)/[0-9]+(?:\.[0-9]+)?)"#,
      options: .regularExpression
    ) {
      let rhs = output[range].dropFirst().trimmingCharacters(in: .whitespaces)
      let parts = rhs.split(separator: "/")
      if parts.count >= 3,
        let mn = Double(parts[0]),
        let av = Double(parts[1]),
        let mx = Double(parts[2])
      {
        minMs = mn
        avgMs = av
        maxMs = mx
      }
    }

    guard let loss = lossPercent else { return nil }
    return GatewayPingReading(
      minMs: minMs ?? 1_000,
      avgMs: avgMs ?? 1_000,
      maxMs: maxMs ?? 1_000,
      packetLossPercent: loss
    )
  }

  static func probeProxyAndSpeed(includeSpeedTest: Bool) async -> ProxyHealthReading {
    let proxy = systemHTTPProxy()
    let activeNode = await fetchClashActiveNode()

    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 4
    config.timeoutIntervalForResource = 5
    config.waitsForConnectivity = false
    if let proxy {
      config.connectionProxyDictionary = [
        kCFNetworkProxiesHTTPEnable as String: 1,
        kCFNetworkProxiesHTTPProxy as String: proxy.host,
        kCFNetworkProxiesHTTPPort as String: proxy.port,
        kCFNetworkProxiesHTTPSEnable as String: 1,
        kCFNetworkProxiesHTTPSProxy as String: proxy.host,
        kCFNetworkProxiesHTTPSPort as String: proxy.port,
      ]
    }
    let session = URLSession(configuration: config)
    defer { session.finishTasksAndInvalidate() }

    var reachable = false
    var latencyMs: Double?
    if let url = URL(string: "https://www.gstatic.com/generate_204") {
      let start = CFAbsoluteTimeGetCurrent()
      var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 4)
      request.httpMethod = "HEAD"
      if let (_, response) = try? await session.data(for: request),
        let http = response as? HTTPURLResponse,
        (200...299).contains(http.statusCode)
      {
        reachable = true
        latencyMs = (CFAbsoluteTimeGetCurrent() - start) * 1_000
      }
    }

    var speedBps: Double?
    let shouldMeasureSpeed = includeSpeedTest || (reachable && (latencyMs ?? 0) >= 600)
    if reachable && shouldMeasureSpeed,
      let speedURL = URL(string: "https://speed.cloudflare.com/__down?bytes=524288")
    {
      let start = CFAbsoluteTimeGetCurrent()
      let request = URLRequest(
        url: speedURL,
        cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
        timeoutInterval: 8
      )
      if let (data, response) = try? await session.data(for: request),
        let http = response as? HTTPURLResponse,
        http.statusCode == 200,
        !data.isEmpty
      {
        let elapsed = max(0.01, CFAbsoluteTimeGetCurrent() - start)
        speedBps = Double(data.count) / elapsed
      }
    }

    return ProxyHealthReading(
      endpoint: proxy?.endpointString,
      activeNode: activeNode,
      reachable: reachable,
      latencyMs: latencyMs,
      downloadSpeedBytesPerSecond: speedBps
    )
  }

  /// Reads the active node name from a local Mihomo / Clash Party controller when running.
  /// Returns `nil` silently if no local controller is listening.
  private static func fetchClashActiveNode() async -> String? {
    guard let url = URL(string: "http://127.0.0.1:9097/proxies") else { return nil }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 1.5
    config.timeoutIntervalForResource = 2
    config.connectionProxyDictionary = [:]
    let session = URLSession(configuration: config)
    defer { session.finishTasksAndInvalidate() }

    guard let (data, response) = try? await session.data(from: url),
      let http = response as? HTTPURLResponse,
      http.statusCode == 200,
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let proxies = json["proxies"] as? [String: [String: Any]]
    else { return nil }

    let primaryGroupKeys = ["🚀 节点选择", "PROXY", "Proxy", "Select"]
    for key in primaryGroupKeys {
      if let now = proxies[key]?["now"] as? String, !now.isEmpty {
        if let nested = proxies[now]?["now"] as? String, !nested.isEmpty {
          return "\(now) → \(nested)"
        }
        return now
      }
    }
    return nil
  }

  static func sample(includeSpeedTest: Bool = false) async -> NetworkHealthSnapshot {
    let route = defaultIPv4Route()
    let wifi = readWiFiEnvironment()

    let gatewayPing: GatewayPingReading?
    if let router = route?.router {
      gatewayPing = await Task.detached(priority: .utility) {
        pingGateway(router)
      }.value
    } else {
      gatewayPing = nil
    }

    let proxy: ProxyHealthReading?
    if route != nil {
      proxy = await probeProxyAndSpeed(includeSpeedTest: includeSpeedTest)
    } else {
      proxy = nil
    }

    return NetworkHealthSnapshot(
      sampledAt: Date(),
      primaryInterface: route?.interface,
      gatewayIP: route?.router,
      gatewayPing: gatewayPing,
      wifi: wifi,
      proxy: proxy
    )
  }
}

/// Shared UI-facing holder for the latest network health reading so Status/Dashboard views
/// and `AlertMonitoringService` share a single source of truth without double-probing.
final class NetworkHealthService: ObservableObject, @unchecked Sendable {
  @Published private(set) var latest: NetworkHealthSnapshot?
  @Published private(set) var isRefreshing = false
  @Published private(set) var isTestingSpeed = false

  private let sampler: @Sendable (Bool) async -> NetworkHealthSnapshot
  private let stalenessInterval: TimeInterval

  init(
    stalenessInterval: TimeInterval = 45,
    sampler: @escaping @Sendable (Bool) async -> NetworkHealthSnapshot = {
      await NetworkHealthProbe.sample(includeSpeedTest: $0)
    }
  ) {
    self.stalenessInterval = stalenessInterval
    self.sampler = sampler
  }

  func publish(_ snapshot: NetworkHealthSnapshot) {
    let apply = {
      var merged = snapshot
      // Keep the most recent measured download speed if this light tick didn't re-run the
      // 512 KB speed probe and the reading is still fresh (< 30 min).
      if merged.proxy?.downloadSpeedBytesPerSecond == nil,
        let previous = self.latest,
        let prevSpeed = previous.proxy?.downloadSpeedBytesPerSecond,
        snapshot.sampledAt.timeIntervalSince(previous.sampledAt) < 1_800,
        var proxy = merged.proxy
      {
        proxy = ProxyHealthReading(
          endpoint: proxy.endpoint,
          activeNode: proxy.activeNode,
          reachable: proxy.reachable,
          latencyMs: proxy.latencyMs,
          downloadSpeedBytesPerSecond: prevSpeed
        )
        merged.proxy = proxy
      }
      self.latest = merged
    }
    if Thread.isMainThread {
      apply()
    } else {
      DispatchQueue.main.async(execute: apply)
    }
  }

  func refreshIfStale() {
    if let latest, Date().timeIntervalSince(latest.sampledAt) < stalenessInterval {
      return
    }
    refresh(includeSpeedTest: false)
  }

  func refresh(includeSpeedTest: Bool = false) {
    guard !isRefreshing else { return }
    isRefreshing = true
    if includeSpeedTest { isTestingSpeed = true }
    let runSampler = sampler
    Task.detached(priority: .utility) { [weak self] in
      let snapshot = await runSampler(includeSpeedTest)
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.publish(snapshot)
        self.isRefreshing = false
        self.isTestingSpeed = false
      }
    }
  }
}
