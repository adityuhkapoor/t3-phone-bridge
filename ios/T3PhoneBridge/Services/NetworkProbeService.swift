import Darwin
import Foundation
import ObjectiveC.runtime

/// Clean-room POSIX interface enumeration, truthful RPPairing probe parsing,
/// and DDI XCTAutomationSupport availability probe across all 4 network cells.
enum NetworkProbeService {
    private struct ProbeSpec: Sendable {
        let id: String
        let iface: String
        let mode: String
        let label: String
        let host: String
        let port: UInt16
        let boundIfIndex: UInt32
        let scopeIfIndex: UInt32
        let isIPv6: Bool
    }

    private struct CoreProbeEntry: Decodable {
        let iface: String
        let mode: String
        let addr: String
        let port: UInt16
        let ok: Bool
        let tcp_ok: Bool
        let rppairing_ok: Bool?
        let rppairing_error: String?
        let latency_ms: UInt64?
        let error: String?
    }

    private struct CoreProbePayload: Decodable {
        let probes: [CoreProbeEntry]?
    }

    static func probeAllLocalInterfaces(coreProbeJSON: String? = nil) async -> Gate0ProbeReport {
        async let interfacesTask = Task.detached(priority: .userInitiated) {
            enumerateInterfaces()
        }.value
        async let ddiTask = Task.detached(priority: .userInitiated) {
            probeDDIAutomationSupport()
        }.value

        let interfaces = await interfacesTask
        let ddiProbe = await ddiTask

        let lo0 = interfaces.first(where: { $0.name == "lo0" })?.index ?? if_nametoindex("lo0")
        let bridgeIface = interfaces.first { $0.name.hasPrefix("bridge") && !$0.ipv4.isEmpty }
        let cellularActive = interfaces.contains { $0.name.hasPrefix("pdp_ip") && $0.flags.contains("UP") }
        let wifiActive = interfaces.contains { $0.name == "en0" && $0.flags.contains("UP") && !$0.ipv4.isEmpty }
        let utunNames = interfaces.filter { $0.name.hasPrefix("utun") && $0.flags.contains("UP") }.map(\.name).sorted()

        var results: [EndpointProbeResult]
        if let parsedCore = parseCoreProbes(from: coreProbeJSON), !parsedCore.isEmpty {
            results = parsedCore
        } else {
            let specs = buildProbeSpecs(interfaces: interfaces, lo0: lo0)
            results = []
            results.reserveCapacity(specs.count)
            await withTaskGroup(of: EndpointProbeResult.self) { group in
                for spec in specs {
                    group.addTask {
                        runSpec(spec, timeoutMs: 600)
                    }
                }
                for await item in group {
                    results.append(item)
                }
            }
        }

        // Sort: verified open/RPPairing OK first, then local-rejected TCP opens, then :49152 before :62078.
        results.sort { lhs, rhs in
            if lhs.open != rhs.open { return lhs.open && !rhs.open }
            if lhs.isLocalRejected != rhs.isLocalRejected { return lhs.isLocalRejected && !rhs.isLocalRejected }
            if lhs.port != rhs.port { return lhs.port < rhs.port }
            return lhs.id < rhs.id
        }

        let rawJSON = serializeReport(
            lo0Index: lo0,
            interfaces: interfaces,
            endpoints: results,
            ddiAutomation: ddiProbe,
            coreProbeJSON: coreProbeJSON
        )

        return Gate0ProbeReport(
            timestamp: Date(),
            lo0Index: lo0,
            bridge100Present: bridgeIface != nil,
            bridge100Address: bridgeIface?.ipv4.first,
            cellularActive: cellularActive,
            wifiActive: wifiActive,
            utunInterfaces: utunNames,
            interfaces: interfaces,
            endpoints: results,
            ddiAutomation: ddiProbe,
            coreProbeJSON: coreProbeJSON,
            rawJSON: rawJSON
        )
    }

    // Keep active NSXPCConnection / XCTRunnerDaemonSession strongly retained —
    // letting an active NSXPCConnection dealloc without invalidate() aborts in _xpc_api_misuse.
    private static let retainLock = NSLock()
    private static var retainedDaemonSession: AnyObject?
    private static var retainedDaemonProxy: AnyObject?
    private static var retainedXCTAXInstance: NSObject?

    private static func writeProbeStep(_ text: String) {
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let url = docs.appendingPathComponent("probe_step.txt")
            try? (text + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Clean-room read-only check reusing `T3InProcessAutomation` so only one
    /// `XCTRunnerDaemonSession` / `NSXPCConnection` is ever opened in-process.
    static func probeDDIAutomationSupport() -> DDIAutomationProbe {
        let sem = DispatchSemaphore(value: 0)
        var sessionErr: String?
        T3InProcessAutomation.ensureSession(withTimeout: 3.5) { err in
            if let err = err as NSError? {
                sessionErr = "\(err.domain)(\(err.code)): \(err.localizedDescription)"
            }
            sem.signal()
        }
        let waitRes = sem.wait(timeout: .now() + 4.0)
        let open = T3InProcessAutomation.isSessionOpen()
        var detail = T3InProcessAutomation.lastStatusDetail()
        var authorized = false
        var authError: String?

        if waitRes == .timedOut && !open {
            detail += " timeout"
        } else if open {
            // Also verify real screenshot capture works in-process (returns byte count).
            let shotSem = DispatchSemaphore(value: 0)
            var shotBytes = 0
            var shotErr: String?
            T3InProcessAutomation.captureScreenshotPNG(.null) { data, err in
                shotBytes = data?.count ?? 0
                if let err = err as NSError? {
                    shotErr = "\(err.domain)(\(err.code)): \(err.localizedDescription)"
                }
                shotSem.signal()
            }
            _ = shotSem.wait(timeout: .now() + 3.0)
            if shotBytes > 0 {
                authorized = true
                detail += " screenshot=\(shotBytes)B"
            } else if let shotErr {
                authorized = false
                authError = shotErr
                detail += " shotErr=\(shotErr)"
            }
        } else if let sessionErr {
            detail += " err=\(sessionErr)"
        }

        return DDIAutomationProbe(
            dlopenOK: open || !detail.contains("Frameworks failed"),
            dlerror: sessionErr,
            xcaxClientPresent: open,
            xcaxSharedNonNil: open,
            xctSessionPresent: open,
            xctSharedNonNil: open,
            authorized: authorized,
            authError: authError,
            detail: detail
        )
    }

    private static func callSharedSingletonIfAvailable(_ cls: AnyClass?, selectorName: String) -> Bool {
        guard let cls else { return false }
        let sel = NSSelectorFromString(selectorName)
        guard let method = class_getClassMethod(cls, sel) else { return false }
        typealias GetterIMP = @convention(c) (AnyClass, Selector) -> AnyObject?
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: GetterIMP.self)
        return fn(cls, sel) != nil
    }

    private static func parseCoreProbes(from json: String?) -> [EndpointProbeResult]? {
        guard let json, let data = json.data(using: .utf8),
              let payload = try? JSONDecoder().decode(CoreProbePayload.self, from: data),
              let probes = payload.probes else {
            return nil
        }

        return probes.enumerated().map { idx, entry in
            let label: String
            if entry.port == BridgeDefaults.wdaPort {
                label = "WDA local server"
            } else if entry.iface == "loopback_vpn" {
                label = "Clash Mi \(entry.port)"
            } else {
                label = "\(entry.iface) \(entry.mode)"
            }

            let detail: String
            if entry.port == BridgeDefaults.rppairingPort {
                if entry.rppairing_ok == true {
                    detail = "RPPairing OK"
                } else if entry.tcp_ok {
                    let short = entry.rppairing_error?.isEmpty == false ? entry.rppairing_error! : "local-rejected"
                    detail = "TCP open (\(short))"
                } else {
                    detail = entry.error?.isEmpty == false ? entry.error! : "closed"
                }
            } else if entry.ok {
                detail = "open"
            } else {
                detail = entry.error?.isEmpty == false ? entry.error! : "closed"
            }

            return EndpointProbeResult(
                id: "core_\(idx)_\(entry.iface)_\(entry.mode)_\(entry.addr)_\(entry.port)",
                iface: entry.iface,
                mode: entry.mode,
                label: label,
                endpoint: "\(entry.addr):\(entry.port)",
                port: entry.port,
                open: entry.ok,
                tcpOpen: entry.tcp_ok,
                rppairingOk: entry.rppairing_ok,
                latencyMs: entry.latency_ms.map { Int($0) },
                errnoCode: nil,
                detail: detail
            )
        }
    }

    private static func buildProbeSpecs(interfaces: [InterfaceInfo], lo0: UInt32) -> [ProbeSpec] {
        var specs: [ProbeSpec] = []
        let ports: [UInt16] = [BridgeDefaults.rppairingPort, BridgeDefaults.lockdownPort]

        for port in ports {
            specs.append(ProbeSpec(
                id: "loopback_vpn_\(port)",
                iface: "loopback_vpn",
                mode: "v4_direct",
                label: "Loopback VPN",
                host: BridgeDefaults.clashLoopbackHost,
                port: port,
                boundIfIndex: 0,
                scopeIfIndex: 0,
                isIPv6: false
            ))
        }

        specs.append(ProbeSpec(
            id: "wda_8100",
            iface: "lo0",
            mode: "v4_direct",
            label: "WDA local server",
            host: "127.0.0.1",
            port: BridgeDefaults.wdaPort,
            boundIfIndex: 0,
            scopeIfIndex: 0,
            isIPv6: false
        ))

        for iface in interfaces {
            guard iface.flags.contains("UP"), iface.name != "lo0" else { continue }
            for ip in iface.ipv4 {
                for port in ports {
                    specs.append(ProbeSpec(
                        id: "\(iface.name)_v6lo0_\(ip)_\(port)",
                        iface: iface.name,
                        mode: "v6_lo0",
                        label: "\(iface.name) lo0",
                        host: "::ffff:\(ip)",
                        port: port,
                        boundIfIndex: lo0,
                        scopeIfIndex: 0,
                        isIPv6: true
                    ))
                }
            }
        }
        return specs
    }

    private static func enumerateInterfaces() -> [InterfaceInfo] {
        var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPtr) == 0, let first = ifaddrsPtr else {
            return []
        }
        defer { freeifaddrs(ifaddrsPtr) }

        struct Builder {
            var name: String
            var index: UInt32
            var flags: Set<String> = []
            var ipv4: Set<String> = []
            var ipv6: Set<String> = []
        }

        var map: [String: Builder] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let namePtr = current.pointee.ifa_name else { continue }
            let name = String(cString: namePtr)
            let rawFlags = Int32(current.pointee.ifa_flags)
            guard (rawFlags & IFF_UP) != 0 else { continue }

            var builder = map[name] ?? Builder(name: name, index: if_nametoindex(name))
            builder.flags.insert("UP")
            if (rawFlags & IFF_RUNNING) != 0 { builder.flags.insert("RUNNING") }
            if (rawFlags & IFF_LOOPBACK) != 0 { builder.flags.insert("LOOPBACK") }
            if (rawFlags & IFF_BROADCAST) != 0 { builder.flags.insert("BROADCAST") }
            if (rawFlags & IFF_POINTOPOINT) != 0 { builder.flags.insert("P2P") }

            if let addrPtr = current.pointee.ifa_addr {
                let family = Int32(addrPtr.pointee.sa_family)
                if family == AF_INET {
                    var sin = sockaddr_in()
                    memcpy(&sin, addrPtr, MemoryLayout<sockaddr_in>.size)
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        builder.ipv4.insert(String(cString: buf))
                    }
                } else if family == AF_INET6 {
                    var sin6 = sockaddr_in6()
                    memcpy(&sin6, addrPtr, MemoryLayout<sockaddr_in6>.size)
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        builder.ipv6.insert(String(cString: buf))
                    }
                }
            }
            map[name] = builder
        }

        return map.values
            .map {
                InterfaceInfo(
                    name: $0.name,
                    index: $0.index,
                    flags: $0.flags.sorted(),
                    ipv4: $0.ipv4.sorted(),
                    ipv6: $0.ipv6.sorted()
                )
            }
            .sorted { $0.name < $1.name }
    }

    private static func runSpec(_ spec: ProbeSpec, timeoutMs: Int32) -> EndpointProbeResult {
        let displayEndpoint: String
        if spec.isIPv6 {
            let scoped = spec.scopeIfIndex > 0 ? "%\(spec.iface)" : ""
            displayEndpoint = "[\(spec.host)\(scoped)]:\(spec.port)"
        } else {
            displayEndpoint = "\(spec.host):\(spec.port)"
        }

        if spec.isIPv6 {
            let fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                return EndpointProbeResult(
                    id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                    endpoint: displayEndpoint, port: spec.port, open: false, tcpOpen: false,
                    rppairingOk: spec.port == BridgeDefaults.rppairingPort ? false : nil,
                    latencyMs: nil, errnoCode: errno, detail: String(cString: strerror(errno))
                )
            }
            defer { Darwin.close(fd) }

            var v6Only: Int32 = 0
            _ = setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))

            if spec.boundIfIndex > 0 {
                var ifIdx = spec.boundIfIndex
                if setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<UInt32>.size)) != 0 {
                    return EndpointProbeResult(
                        id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                        endpoint: displayEndpoint, port: spec.port, open: false, tcpOpen: false,
                        rppairingOk: spec.port == BridgeDefaults.rppairingPort ? false : nil,
                        latencyMs: nil, errnoCode: errno, detail: "IPV6_BOUND_IF: \(String(cString: strerror(errno)))"
                    )
                }
            }

            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = spec.port.bigEndian
            addr.sin6_scope_id = spec.scopeIfIndex
            guard inet_pton(AF_INET6, spec.host, &addr.sin6_addr) == 1 else {
                return EndpointProbeResult(
                    id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                    endpoint: displayEndpoint, port: spec.port, open: false, tcpOpen: false,
                    rppairingOk: spec.port == BridgeDefaults.rppairingPort ? false : nil,
                    latencyMs: nil, errnoCode: EINVAL, detail: "inet_pton failed"
                )
            }

            return withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    connectNonBlocking(fd: fd, addr: sockPtr, addrLen: socklen_t(MemoryLayout<sockaddr_in6>.size), spec: spec, endpoint: displayEndpoint, timeoutMs: timeoutMs)
                }
            }
        } else {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                return EndpointProbeResult(
                    id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                    endpoint: displayEndpoint, port: spec.port, open: false, tcpOpen: false,
                    rppairingOk: spec.port == BridgeDefaults.rppairingPort ? false : nil,
                    latencyMs: nil, errnoCode: errno, detail: String(cString: strerror(errno))
                )
            }
            defer { Darwin.close(fd) }

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = spec.port.bigEndian
            guard inet_pton(AF_INET, spec.host, &addr.sin_addr) == 1 else {
                return EndpointProbeResult(
                    id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                    endpoint: displayEndpoint, port: spec.port, open: false, tcpOpen: false,
                    rppairingOk: spec.port == BridgeDefaults.rppairingPort ? false : nil,
                    latencyMs: nil, errnoCode: EINVAL, detail: "inet_pton failed"
                )
            }

            return withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    connectNonBlocking(fd: fd, addr: sockPtr, addrLen: socklen_t(MemoryLayout<sockaddr_in>.size), spec: spec, endpoint: displayEndpoint, timeoutMs: timeoutMs)
                }
            }
        }
    }

    private static func connectNonBlocking(
        fd: Int32,
        addr: UnsafePointer<sockaddr>,
        addrLen: socklen_t,
        spec: ProbeSpec,
        endpoint: String,
        timeoutMs: Int32
    ) -> EndpointProbeResult {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let started = CFAbsoluteTimeGetCurrent()
        let rc = Darwin.connect(fd, addr, addrLen)
        if rc == 0 {
            let ms = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            let isRP = spec.port == BridgeDefaults.rppairingPort
            return EndpointProbeResult(
                id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                endpoint: endpoint, port: spec.port, open: !isRP, tcpOpen: true,
                rppairingOk: isRP ? nil : nil,
                latencyMs: ms, errnoCode: 0, detail: isRP ? "TCP open (unverified)" : "open"
            )
        }

        let err = errno
        if err != EINPROGRESS {
            return EndpointProbeResult(
                id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                endpoint: endpoint, port: spec.port, open: false, tcpOpen: false,
                rppairingOk: spec.port == BridgeDefaults.rppairingPort ? false : nil,
                latencyMs: nil, errnoCode: err, detail: String(cString: strerror(err))
            )
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRc = Darwin.poll(&pfd, 1, timeoutMs)
        let ms = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
        if pollRc == 0 {
            return EndpointProbeResult(
                id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                endpoint: endpoint, port: spec.port, open: false, tcpOpen: false,
                rppairingOk: spec.port == BridgeDefaults.rppairingPort ? false : nil,
                latencyMs: ms, errnoCode: ETIMEDOUT, detail: "timeout"
            )
        }
        if pollRc < 0 {
            let pErr = errno
            return EndpointProbeResult(
                id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                endpoint: endpoint, port: spec.port, open: false, tcpOpen: false,
                rppairingOk: spec.port == BridgeDefaults.rppairingPort ? false : nil,
                latencyMs: ms, errnoCode: pErr, detail: String(cString: strerror(pErr))
            )
        }

        var soError: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen)
        if soError == 0 {
            let isRP = spec.port == BridgeDefaults.rppairingPort
            return EndpointProbeResult(
                id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
                endpoint: endpoint, port: spec.port, open: !isRP, tcpOpen: true,
                rppairingOk: nil,
                latencyMs: ms, errnoCode: 0, detail: isRP ? "TCP open (unverified)" : "open"
            )
        }
        return EndpointProbeResult(
            id: spec.id, iface: spec.iface, mode: spec.mode, label: spec.label,
            endpoint: endpoint, port: spec.port, open: false, tcpOpen: false,
            rppairingOk: spec.port == BridgeDefaults.rppairingPort ? false : nil,
            latencyMs: ms, errnoCode: soError, detail: String(cString: strerror(soError))
        )
    }

    private static func serializeReport(
        lo0Index: UInt32,
        interfaces: [InterfaceInfo],
        endpoints: [EndpointProbeResult],
        ddiAutomation: DDIAutomationProbe,
        coreProbeJSON: String?
    ) -> String {
        let iso = ISO8601DateFormatter().string(from: Date())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        var payload: [String: Any] = [
            "timestamp": iso,
            "lo0_index": lo0Index
        ]
        if let ddiData = try? encoder.encode(ddiAutomation),
           let ddiObj = try? JSONSerialization.jsonObject(with: ddiData) {
            payload["ddi_automation"] = ddiObj
        }
        if let ifaceData = try? encoder.encode(interfaces),
           let ifaceObj = try? JSONSerialization.jsonObject(with: ifaceData) {
            payload["interfaces"] = ifaceObj
        }
        if let endData = try? encoder.encode(endpoints),
           let endObj = try? JSONSerialization.jsonObject(with: endData) {
            payload["endpoints"] = endObj
        }
        if let coreProbeJSON,
           let coreData = coreProbeJSON.data(using: .utf8),
           let coreObj = try? JSONSerialization.jsonObject(with: coreData) {
            payload["core_probe"] = coreObj
        }

        guard let out = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(decoding: out, as: UTF8.self)
    }
}
