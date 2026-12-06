import Foundation
import XCTest

@testable import MenuCue

final class NetworkHealthAndOptimizationTests: XCTestCase {
  func testPingOutputParserHandlesNormalPacketLossAndTotalLoss() throws {
    let normal = """
      PING 192.168.1.1 (192.168.1.1): 56 data bytes
      64 bytes from 192.168.1.1: icmp_seq=0 ttl=64 time=2.401 ms
      --- 192.168.1.1 ping statistics ---
      5 packets transmitted, 5 packets received, 0.0% packet loss
      round-trip min/avg/max/stddev = 2.100/12.900/64.700/21.500 ms
      """
    let parsed = try XCTUnwrap(NetworkHealthProbe.parsePingOutput(normal))
    XCTAssertEqual(parsed.minMs, 2.1, accuracy: 0.01)
    XCTAssertEqual(parsed.avgMs, 12.9, accuracy: 0.01)
    XCTAssertEqual(parsed.maxMs, 64.7, accuracy: 0.01)
    XCTAssertEqual(parsed.packetLossPercent, 0.0, accuracy: 0.01)

    let totalLoss = """
      --- 192.168.1.1 ping statistics ---
      5 packets transmitted, 0 packets received, 100.0% packet loss
      """
    let lossParsed = try XCTUnwrap(NetworkHealthProbe.parsePingOutput(totalLoss))
    XCTAssertEqual(lossParsed.packetLossPercent, 100.0, accuracy: 0.01)
    XCTAssertEqual(lossParsed.maxMs, 1_000, accuracy: 0.01)
  }

  func testWiFiAWDLConflictOnlyFlagsNon149FiveGigahertzWithAirDropOrAWDL() {
    let conflictEveryone = WiFiEnvironmentReading(
      interfaceName: "en0", channelNumber: 36, band: .ghz5, channelWidthMHz: 80,
      rssi: -40, transmitRateMbps: 866, airDropMode: "Everyone", awdlActive: true
    )
    XCTAssertTrue(conflictEveryone.isAWDLChannelConflict)
    XCTAssertTrue(conflictEveryone.isAirDropEveryoneConflict)

    let clean149 = WiFiEnvironmentReading(
      interfaceName: "en0", channelNumber: 149, band: .ghz5, channelWidthMHz: 80,
      rssi: -40, transmitRateMbps: 866, airDropMode: "Everyone", awdlActive: true
    )
    XCTAssertFalse(clean149.isAWDLChannelConflict)
    XCTAssertFalse(clean149.isAirDropEveryoneConflict)

    let clean24 = WiFiEnvironmentReading(
      interfaceName: "en0", channelNumber: 6, band: .ghz2_4, channelWidthMHz: 20,
      rssi: -40, transmitRateMbps: 144, airDropMode: "Everyone", awdlActive: true
    )
    XCTAssertFalse(clean24.isAWDLChannelConflict)
    XCTAssertFalse(clean24.isAirDropEveryoneConflict)

    let contactsOnlyIdle = WiFiEnvironmentReading(
      interfaceName: "en0", channelNumber: 36, band: .ghz5, channelWidthMHz: 80,
      rssi: -40, transmitRateMbps: 866, airDropMode: "Contacts Only", awdlActive: false
    )
    XCTAssertFalse(contactsOnlyIdle.isAWDLChannelConflict)
    XCTAssertFalse(contactsOnlyIdle.isAirDropEveryoneConflict)
  }

  func testWrapSafeByteDeltaHandlesNormalIncrement32BitWrapAndReset() {
    XCTAssertEqual(NetworkHealthProbe.wrapSafeByteDelta(from: 1_000, to: 2_500), 1_500)

    // 32-bit wrap across 4 GiB ceiling (UInt32.max = 4_294_967_295)
    let beforeWrap = UInt64(UInt32.max) - 10_000
    let afterWrap: UInt64 = 5_000
    XCTAssertEqual(
      NetworkHealthProbe.wrapSafeByteDelta(from: beforeWrap, to: afterWrap),
      15_001
    )

    // True 64-bit counters well above 4 GiB keep working directly
    let largeBefore: UInt64 = 322_000_000_000
    let largeAfter: UInt64 = 322_000_500_000
    XCTAssertEqual(
      NetworkHealthProbe.wrapSafeByteDelta(from: largeBefore, to: largeAfter),
      500_000
    )

    // Full 64-bit counter reset rejects backwards jump
    XCTAssertNil(NetworkHealthProbe.wrapSafeByteDelta(from: 322_000_000_000, to: 1_000))
  }

  func testInterfaceRankingIsDeterministicAndExcludesVMInterfaces() {
    XCTAssertLessThan(SystemMetricsProbe.interfaceRank("en0"), SystemMetricsProbe.interfaceRank("en1"))
    XCTAssertLessThan(SystemMetricsProbe.interfaceRank("en1"), SystemMetricsProbe.interfaceRank("en10"))
    XCTAssertLessThan(SystemMetricsProbe.interfaceRank("en10"), SystemMetricsProbe.interfaceRank("bond0"))

    let upFlags = UInt32(IFF_UP)
    XCTAssertTrue(SystemMetricsProbe.isCountableInterface("en0", flags: upFlags))
    XCTAssertFalse(SystemMetricsProbe.isCountableInterface("vmenet0", flags: upFlags))
    XCTAssertFalse(SystemMetricsProbe.isCountableInterface("awdl0", flags: upFlags))
    XCTAssertFalse(SystemMetricsProbe.isCountableInterface("utun4", flags: upFlags))
  }

  func testIOKitSmartBatteryDictionaryParserMatchesLegacySemantics() throws {
    let props: [String: Any] = [
      "InstantAmperage": NSNumber(value: -1_500),
      "Voltage": NSNumber(value: 12_000),
      "BatteryData": ["NominalChargeCapacity": NSNumber(value: 6_000)],
      "AdapterDetails": ["Watts": NSNumber(value: 140)],
      "PowerTelemetryData": [
        "SystemPowerIn": NSNumber(value: 34_000),
        "SystemLoad": NSNumber(value: 28_500),
      ],
    ]

    let flow = try XCTUnwrap(SystemPowerDiagnosticsProbe.parseBatteryFlow(from: props))
    XCTAssertEqual(flow.watts, -18.0, accuracy: 0.01)
    XCTAssertEqual(flow.percentPerHour, -25.0, accuracy: 0.01)

    let telemetry = try XCTUnwrap(SystemPowerDiagnosticsProbe.parsePowerTelemetry(from: props))
    XCTAssertEqual(telemetry.adapterRatedWatts, 140)
    XCTAssertEqual(telemetry.systemInWatts ?? 0, 34.0, accuracy: 0.01)
    XCTAssertEqual(telemetry.systemLoadWatts ?? 0, 28.5, accuracy: 0.01)
  }

  func testStatusBarTimerCadenceCoarsensWhenSecondsAndCarouselAreOff() {
    var iconFormat = MenuBarFormatSettings.compatibilityDefault
    iconFormat.statusItemContent = .icon
    XCTAssertEqual(StatusBarTimerCadence.interval(format: iconFormat, clockCount: 3), 60)

    var noSeconds = MenuBarFormatSettings.compatibilityDefault
    noSeconds.mode = .structured
    noSeconds.showsSeconds = false
    XCTAssertEqual(StatusBarTimerCadence.interval(format: noSeconds, clockCount: 1), 60)
    XCTAssertEqual(StatusBarTimerCadence.interval(format: noSeconds, clockCount: 2), 1)

    var advancedNoSeconds = MenuBarFormatSettings.compatibilityDefault
    advancedNoSeconds.mode = .advanced
    advancedNoSeconds.advancedTimePattern = "HH:mm"
    XCTAssertEqual(StatusBarTimerCadence.interval(format: advancedNoSeconds, clockCount: 1), 60)

    var withSeconds = MenuBarFormatSettings.compatibilityDefault
    withSeconds.showsSeconds = true
    XCTAssertEqual(StatusBarTimerCadence.interval(format: withSeconds, clockCount: 1), 1)
  }

  func testSettingsStoreUpgradesLegacyBuiltInInstallWithNetworkHealthRulesOnce() throws {
    let suite = "NetworkHealthMigrationTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    var legacySettings = NotificationSettings()
    legacySettings.updateChannel(.system) { $0.isEnabled = true }
    legacySettings.updateChannel(.bark) { $0.isEnabled = true }
    legacySettings.rules = [
      AlertRule(
        id: UUID(uuidString: "1A7160A7-58B7-4F3A-B21C-8E5E730E71F1")!,
        name: "CPU usage",
        metricID: "cpu.total.busy",
        condition: .numeric(operator: .above, threshold: 0.9),
        channels: [.system, .bark]
      )
    ]
    defaults.set(try JSONEncoder().encode(legacySettings), forKey: "notificationSettings.v1")

    let store = SettingsStore(defaults: defaults)
    let migrated = store.load().notificationSettings
    XCTAssertEqual(migrated.rules.count, 1 + DefaultAlertRules.networkHealthRules().count)
    let added = migrated.rules.first { $0.metricID == "network.wifi.awdlConflict" }
    XCTAssertEqual(added?.channels, [.system, .bark])

    // If the user later deletes a migrated rule, reopening must not re-add it.
    var edited = store.load()
    edited.notificationSettings.rules.removeAll { $0.metricID == "network.wifi.awdlConflict" }
    store.save(edited)
    let reloaded = store.load().notificationSettings
    XCTAssertFalse(reloaded.rules.contains { $0.metricID == "network.wifi.awdlConflict" })
  }

  func testNetworkHealthProviderSkipsActiveProbesWhenScreenIsLocked() async {
    var sampled = 0
    let deps = AlertMetricProviderDependencies(
      networkHealth: { _ in
        sampled += 1
        return NetworkHealthSnapshot()
      },
      isScreenLocked: { true }
    )
    let provider = SystemAlertMetricProvider(kind: .networkHealth, dependencies: deps)
    let obs = await provider.sample(
      requests: [AlertMetricRequest(metricID: "network.gateway.latency")],
      at: Date()
    )
    XCTAssertEqual(sampled, 0)
    XCTAssertEqual(obs.count, 1)
    XCTAssertFalse(obs[0].isAvailable)
  }

  func testNetworkHealthProviderPublishesGatewayAndAWDLObservations() async {
    let fixedSnapshot = NetworkHealthSnapshot(
      sampledAt: Date(),
      primaryInterface: "en0",
      gatewayIP: "192.168.1.1",
      gatewayPing: GatewayPingReading(minMs: 2, avgMs: 25, maxMs: 95, packetLossPercent: 20),
      wifi: WiFiEnvironmentReading(
        interfaceName: "en0", channelNumber: 36, band: .ghz5, channelWidthMHz: 80,
        rssi: -38, transmitRateMbps: 866, airDropMode: "Everyone", awdlActive: true
      ),
      proxy: ProxyHealthReading(
        endpoint: "127.0.0.1:7897",
        activeNode: "DMIT-VLESS-Reality-TCP443",
        reachable: true,
        latencyMs: 210,
        downloadSpeedBytesPerSecond: 180_000
      )
    )
    let deps = AlertMetricProviderDependencies(
      networkHealth: { _ in fixedSnapshot },
      isScreenLocked: { false }
    )
    let provider = SystemAlertMetricProvider(kind: .networkHealth, dependencies: deps)
    let requests: Set<AlertMetricRequest> = [
      AlertMetricRequest(metricID: "network.gateway.latency"),
      AlertMetricRequest(metricID: "network.gateway.loss"),
      AlertMetricRequest(metricID: "network.wifi.awdlConflict"),
      AlertMetricRequest(metricID: "network.proxy.latency"),
      AlertMetricRequest(metricID: "network.proxy.reachable"),
      AlertMetricRequest(metricID: "network.probe.downloadSpeed"),
    ]
    let obs = await provider.sample(requests: requests, at: Date())
    let byID = Dictionary(uniqueKeysWithValues: obs.map { ($0.metricID.rawValue, $0) })

    XCTAssertEqual(byID["network.gateway.latency"]?.value, .number(95))
    XCTAssertEqual(byID["network.gateway.loss"]?.value, .number(20))
    XCTAssertEqual(byID["network.wifi.awdlConflict"]?.value, .boolean(true))
    XCTAssertEqual(byID["network.proxy.latency"]?.value, .number(210))
    XCTAssertEqual(byID["network.proxy.reachable"]?.value, .boolean(true))
    XCTAssertEqual(byID["network.probe.downloadSpeed"]?.value, .number(180_000))
    XCTAssertFalse((byID["network.gateway.latency"]?.context["diagnostic.hint"] ?? "").isEmpty)
  }
}
