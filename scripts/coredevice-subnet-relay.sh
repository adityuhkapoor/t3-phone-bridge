#!/usr/bin/env zsh
# Cross-subnet CoreDevice (devicectl / Xcode) Wi-Fi relay for macOS.
#
# When a Mac and iPhone sit on different L3 subnets/VLANs (so mDNS multicast
# 224.0.0.251:5353 cannot cross the router), CoreDevice / remotepairingd cannot
# discover the iPhone or pass CUNetLinkManager's local-link ARP check.
#
# This tool bridges a single iPhone IP across subnets with zero external deps:
#   1. Sends a unicast mDNS (QU) query to <device-ip>:5353 for _remotepairing._tcp.local.
#      and extracts the service instance name, SRV control port (typically 49152),
#      and TXT records.
#   2. Registers a local Bonjour proxy via `dns-sd -P` bound to this Mac's local
#      interface IP (so CUNetLinkManager's on-link / ARP check passes).
#   3. Relays TCP traffic on the control port (<local-ip>:<port> <-> <device-ip>:<port>).
#   4. Streams `remotepairingd` logs watching for "Got tunnel endpoint" and
#      automatically opens TCP relays for each dynamic data tunnel port.
#
# Requirements: macOS with Xcode Command Line Tools (`swiftc`, `dns-sd`, `log`, `ipconfig`).

set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  coredevice-subnet-relay.sh <device-ip> [options]

Options:
  --iface <ifname>        Local macOS network interface to advertise on (default: active route iface or en0)
  --bind-ip <ipv4>        Explicit local IPv4 address to bind & advertise (default: ipconfig getifaddr <iface>)
  --control-port <port>   Override control TCP port if mDNS SRV differs (default: discovered from SRV, fallback 49152)
  --timeout <seconds>     Unicast mDNS discovery timeout in seconds (default: 5)
  --verbose               Log relay connections and discovered endpoints
  --compile-only          Compile and cache the internal Swift relay helper, then exit (for verification)
  -h, --help              Show this help message

Examples:
  ./scripts/coredevice-subnet-relay.sh 192.0.2.42
  ./scripts/coredevice-subnet-relay.sh 198.51.100.17 --iface en0 --verbose

Once running, run `xcrun devicectl list devices` in another terminal.
Press Ctrl-C to stop the relay and unregister the local Bonjour proxy.
EOF
}

DEVICE_IP=""
IFACE=""
BIND_IP=""
CONTROL_PORT=""
MDNS_TIMEOUT="5"
VERBOSE="0"
COMPILE_ONLY="0"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --iface)
      [[ $# -ge 2 ]] || { echo "error: --iface requires a value" >&2; exit 2; }
      IFACE="$2"
      shift 2
      ;;
    --bind-ip)
      [[ $# -ge 2 ]] || { echo "error: --bind-ip requires a value" >&2; exit 2; }
      BIND_IP="$2"
      shift 2
      ;;
    --control-port)
      [[ $# -ge 2 ]] || { echo "error: --control-port requires a value" >&2; exit 2; }
      CONTROL_PORT="$2"
      shift 2
      ;;
    --timeout)
      [[ $# -ge 2 ]] || { echo "error: --timeout requires a value" >&2; exit 2; }
      MDNS_TIMEOUT="$2"
      shift 2
      ;;
    --verbose)
      VERBOSE="1"
      shift
      ;;
    --compile-only)
      COMPILE_ONLY="1"
      shift
      ;;
    -*)
      echo "error: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -z "$DEVICE_IP" ]]; then
        DEVICE_IP="$1"
        shift
      else
        echo "error: unexpected positional argument: $1" >&2
        usage >&2
        exit 2
      fi
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: coredevice-subnet-relay.sh requires macOS (Darwin)." >&2
  exit 1
fi

for cmd in swiftc dns-sd ipconfig log; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "error: required macOS tool '$cmd' not found in PATH." >&2
    exit 1
  fi
done

# Extract and cache the embedded Swift relay binary in TMPDIR.
SWIFT_SRC="$(mktemp "${TMPDIR:-/tmp}/coredevice-subnet-relay.XXXXXX.swift")"
cleanup_src() { rm -f "$SWIFT_SRC"; }
trap cleanup_src EXIT

cat > "$SWIFT_SRC" <<'SWIFT_EOF'
import Foundation
import Darwin

// MARK: - CLI Config

struct Config {
    var deviceIP: String
    var bindIP: String
    var controlPortOverride: UInt16?
    var mdnsTimeoutSec: Double
    var verbose: Bool
}

func logInfo(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    fputs("[\(ts)] \(msg)\n", stderr)
    fflush(stderr)
}

func parseArgs() -> Config {
    let args = Array(CommandLine.arguments.dropFirst())
    guard args.count >= 2 else {
        fputs("usage: relay <device-ip> <bind-ip> [control-port-or-0] [timeout-sec] [verbose-0-or-1]\n", stderr)
        exit(2)
    }
    let deviceIP = args[0]
    let bindIP = args[1]
    let portVal = args.count > 2 ? (UInt16(args[2]) ?? 0) : 0
    let timeoutVal = args.count > 3 ? (Double(args[3]) ?? 5.0) : 5.0
    let verbose = args.count > 4 ? (args[4] == "1") : false
    return Config(
        deviceIP: deviceIP,
        bindIP: bindIP,
        controlPortOverride: portVal > 0 ? portVal : nil,
        mdnsTimeoutSec: max(1.0, timeoutVal),
        verbose: verbose
    )
}

// MARK: - Unicast mDNS (RFC 1035 / RFC 6762) Discovery

struct DiscoveredService {
    var instanceName: String
    var port: UInt16
    var targetHost: String
    var txtRecords: [String]
}

enum DNSQueryType: UInt16 {
    case ptr = 12
    case txt = 16
    case srv = 33
}

func encodeDNSName(_ name: String) -> [UInt8] {
    var out: [UInt8] = []
    let trimmed = name.hasSuffix(".") ? String(name.dropLast()) : name
    for label in trimmed.split(separator: ".") {
        let bytes = Array(label.utf8)
        out.append(UInt8(min(bytes.count, 63)))
        out.append(contentsOf: bytes.prefix(63))
    }
    out.append(0)
    return out
}

func buildMDNSQuery(txID: UInt16, qname: String, qtype: DNSQueryType) -> [UInt8] {
    var pkt: [UInt8] = []
    // Header: ID, Flags (0x0000 standard query), QDCOUNT=1, AN/NS/AR=0
    pkt.append(UInt8((txID >> 8) & 0xFF))
    pkt.append(UInt8(txID & 0xFF))
    pkt.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    pkt.append(contentsOf: encodeDNSName(qname))
    pkt.append(UInt8((qtype.rawValue >> 8) & 0xFF))
    pkt.append(UInt8(qtype.rawValue & 0xFF))
    // QCLASS = IN (0x0001) | QU unicast-response bit (0x8000) -> 0x8001
    pkt.append(0x80)
    pkt.append(0x01)
    return pkt
}

func readUInt16BE(_ data: [UInt8], _ offset: Int) -> UInt16? {
    guard offset + 2 <= data.count else { return nil }
    return (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
}

func decodeDNSName(_ data: [UInt8], startOffset: Int) -> (name: String, nextOffset: Int)? {
    var labels: [String] = []
    var offset = startOffset
    var jumped = false
    var returnOffset = startOffset
    var guardSteps = 0

    while offset < data.count && guardSteps < 128 {
        guardSteps += 1
        let len = data[offset]
        if len == 0 {
            if !jumped { returnOffset = offset + 1 }
            return (labels.joined(separator: "."), returnOffset)
        }
        if (len & 0xC0) == 0xC0 {
            guard offset + 1 < data.count else { return nil }
            let ptr = Int(((UInt16(len & 0x3F) << 8) | UInt16(data[offset + 1])))
            if !jumped {
                returnOffset = offset + 2
                jumped = true
            }
            offset = ptr
            continue
        }
        let labelLen = Int(len)
        offset += 1
        guard offset + labelLen <= data.count else { return nil }
        let slice = data[offset..<(offset + labelLen)]
        labels.append(String(decoding: slice, as: UTF8.self))
        offset += labelLen
    }
    return nil
}

struct ParsedDNSRecords {
    var ptrTargets: [String] = []
    var srvByName: [String: (port: UInt16, target: String)] = [:]
    var txtByName: [String: [String]] = [:]
}

func parseDNSResponse(_ data: [UInt8]) -> ParsedDNSRecords {
    var result = ParsedDNSRecords()
    guard data.count >= 12 else { return result }
    let qdCount = Int(readUInt16BE(data, 4) ?? 0)
    let anCount = Int(readUInt16BE(data, 6) ?? 0)
    let nsCount = Int(readUInt16BE(data, 8) ?? 0)
    let arCount = Int(readUInt16BE(data, 10) ?? 0)

    var offset = 12
    for _ in 0..<qdCount {
        guard let (_, next) = decodeDNSName(data, startOffset: offset) else { return result }
        offset = next + 4
        if offset > data.count { return result }
    }

    let totalRR = anCount + nsCount + arCount
    for _ in 0..<totalRR {
        guard let (rrName, afterName) = decodeDNSName(data, startOffset: offset) else { break }
        guard afterName + 10 <= data.count else { break }
        let rrType = readUInt16BE(data, afterName) ?? 0
        let rdLen = Int(readUInt16BE(data, afterName + 8) ?? 0)
        let rdataStart = afterName + 10
        let rdataEnd = rdataStart + rdLen
        guard rdataEnd <= data.count else { break }

        let key = rrName.lowercased()
        switch rrType {
        case DNSQueryType.ptr.rawValue:
            if let (target, _) = decodeDNSName(data, startOffset: rdataStart) {
                result.ptrTargets.append(target)
            }
        case DNSQueryType.srv.rawValue:
            if rdLen >= 6,
               let port = readUInt16BE(data, rdataStart + 4),
               let (target, _) = decodeDNSName(data, startOffset: rdataStart + 6) {
                result.srvByName[key] = (port: port, target: target)
            }
        case DNSQueryType.txt.rawValue:
            var txts: [String] = []
            var pos = rdataStart
            while pos < rdataEnd {
                let slen = Int(data[pos])
                pos += 1
                guard pos + slen <= rdataEnd else { break }
                if slen > 0 {
                    txts.append(String(decoding: data[pos..<(pos + slen)], as: UTF8.self))
                }
                pos += slen
            }
            if !txts.isEmpty {
                result.txtByName[key] = txts
            }
        default:
            break
        }
        offset = rdataEnd
    }
    return result
}

func sendUnicastMDNS(to deviceIP: String, qname: String, qtype: DNSQueryType, timeoutSec: Double) -> ParsedDNSRecords {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { return ParsedDNSRecords() }
    defer { close(fd) }

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = UInt16(5353).bigEndian
    guard inet_pton(AF_INET, deviceIP, &addr.sin_addr) == 1 else {
        return ParsedDNSRecords()
    }

    let txID = UInt16.random(in: 1...65534)
    let query = buildMDNSQuery(txID: txID, qname: qname, qtype: qtype)

    let deadline = Date().addingTimeInterval(timeoutSec)
    var merged = ParsedDNSRecords()
    var attempts = 0

    while Date() < deadline {
        if attempts < 3 {
            attempts += 1
            let _ = query.withUnsafeBytes { rawBuf in
                withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        let remainingMs = max(50, Int32(min(0.6, deadline.timeIntervalSinceNow) * 1000))
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let rc = poll(&pfd, 1, remainingMs)
        if rc > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = recv(fd, &buf, buf.count, 0)
            if n > 12 {
                let parsed = parseDNSResponse(Array(buf.prefix(n)))
                merged.ptrTargets.append(contentsOf: parsed.ptrTargets)
                for (k, v) in parsed.srvByName { merged.srvByName[k] = v }
                for (k, v) in parsed.txtByName { merged.txtByName[k] = v }
                if !merged.ptrTargets.isEmpty || !merged.srvByName.isEmpty || !merged.txtByName.isEmpty {
                    // Drain any immediately queued follow-up packet within 120ms.
                    var pfd2 = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    if poll(&pfd2, 1, 120) > 0 {
                        let n2 = recv(fd, &buf, buf.count, 0)
                        if n2 > 12 {
                            let p2 = parseDNSResponse(Array(buf.prefix(n2)))
                            merged.ptrTargets.append(contentsOf: p2.ptrTargets)
                            for (k, v) in p2.srvByName { merged.srvByName[k] = v }
                            for (k, v) in p2.txtByName { merged.txtByName[k] = v }
                        }
                    }
                    return merged
                }
            }
        }
    }
    return merged
}

func discoverRemotePairing(deviceIP: String, timeoutSec: Double) -> DiscoveredService? {
    let serviceType = "_remotepairing._tcp.local"
    var records = sendUnicastMDNS(to: deviceIP, qname: serviceType, qtype: .ptr, timeoutSec: timeoutSec)
    guard let fullInstance = records.ptrTargets.first(where: { $0.lowercased().hasSuffix(".\(serviceType)") }) else {
        return nil
    }

    let key = fullInstance.lowercased()
    if records.srvByName[key] == nil {
        let srvRec = sendUnicastMDNS(to: deviceIP, qname: fullInstance, qtype: .srv, timeoutSec: min(2.0, timeoutSec))
        for (k, v) in srvRec.srvByName { records.srvByName[k] = v }
        for (k, v) in srvRec.txtByName { records.txtByName[k] = v }
    }
    if records.txtByName[key] == nil {
        let txtRec = sendUnicastMDNS(to: deviceIP, qname: fullInstance, qtype: .txt, timeoutSec: min(2.0, timeoutSec))
        for (k, v) in txtRec.txtByName { records.txtByName[k] = v }
    }

    let suffix = ".\(serviceType)"
    let instanceName = String(fullInstance.dropLast(suffix.count))
    let srv = records.srvByName[key]
    let port = srv?.port ?? 49152
    let targetHost = srv?.target ?? "remotepairing-relay.local"
    let txts = records.txtByName[key] ?? []

    return DiscoveredService(
        instanceName: instanceName,
        port: port,
        targetHost: targetHost,
        txtRecords: txts
    )
}

// MARK: - Bidirectional TCP Relay

final class TCPRelayManager {
    private let bindIP: String
    private let deviceIP: String
    private let verbose: Bool
    private let queue = DispatchQueue(label: "t3.coredevice.relay.mgr")
    private var activePorts: Set<UInt16> = []
    private var listenFDs: [Int32] = []

    init(bindIP: String, deviceIP: String, verbose: Bool) {
        self.bindIP = bindIP
        self.deviceIP = deviceIP
        self.verbose = verbose
    }

    @discardableResult
    func ensureForwarding(port: UInt16, label: String) -> Bool {
        return queue.sync {
            if activePorts.contains(port) { return true }
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                logInfo("error: socket() failed for \(label) port \(port): errno=\(errno)")
                return false
            }

            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, bindIP, &addr.sin_addr) == 1 else {
                close(fd)
                logInfo("error: invalid bind IP \(bindIP)")
                return false
            }

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                let err = errno
                close(fd)
                logInfo("error: bind(\(bindIP):\(port)) failed for \(label): \(String(cString: strerror(err)))")
                return false
            }

            guard listen(fd, 64) == 0 else {
                let err = errno
                close(fd)
                logInfo("error: listen(\(bindIP):\(port)) failed for \(label): \(String(cString: strerror(err)))")
                return false
            }

            activePorts.insert(port)
            listenFDs.append(fd)
            logInfo("relay [\(label)]: \(bindIP):\(port) -> \(deviceIP):\(port)")

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop(listenFD: fd, port: port, label: label)
            }
            return true
        }
    }

    func stopAll() {
        queue.sync {
            for fd in listenFDs {
                shutdown(fd, SHUT_RDWR)
                close(fd)
            }
            listenFDs.removeAll()
            activePorts.removeAll()
        }
    }

    private func acceptLoop(listenFD: Int32, port: UInt16, label: String) {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(listenFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(clientFD: clientFD, port: port, label: label)
            }
        }
    }

    private func connectUpstream(port: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return -1 }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, deviceIP, &addr.sin_addr) == 1 else {
            close(fd)
            return -1
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            close(fd)
            return -1
        }
        return fd
    }

    private func handleClient(clientFD: Int32, port: UInt16, label: String) {
        var one: Int32 = 1
        setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let upstreamFD = connectUpstream(port: port)
        guard upstreamFD >= 0 else {
            if verbose { logInfo("relay [\(label)] connect to \(deviceIP):\(port) failed") }
            close(clientFD)
            return
        }
        if verbose { logInfo("relay [\(label)] connected client <-> \(deviceIP):\(port)") }

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.pump(from: clientFD, to: upstreamFD)
            shutdown(upstreamFD, SHUT_WR)
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.pump(from: upstreamFD, to: clientFD)
            shutdown(clientFD, SHUT_WR)
            group.leave()
        }
        group.wait()
        close(clientFD)
        close(upstreamFD)
    }

    private static func pump(from src: Int32, to dst: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(src, &buf, buf.count, 0)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                break
            }
            var sent = 0
            while sent < n {
                let w = buf.withUnsafeBytes { raw in
                    send(dst, raw.baseAddress!.advanced(by: sent), n - sent, 0)
                }
                if w <= 0 {
                    if w < 0 && errno == EINTR { continue }
                    return
                }
                sent += w
            }
        }
    }
}

// MARK: - remotepairingd Log Watcher ("Got tunnel endpoint")

func extractTunnelPort(from line: String) -> UInt16? {
    guard let marker = line.range(of: "Got tunnel endpoint", options: .caseInsensitive) else {
        return nil
    }
    let tail = String(line[marker.upperBound...])
    let patterns = [
        #"(?i)\bport\s*[=:\s]\s*(\d{4,5})\b"#,
        #"(?:\]|\d+\.\d+\.\d+\.\d+|[A-Za-z0-9._%-]+):(\d{4,5})(?:\b|[^0-9])"#
    ]
    for pattern in patterns {
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(tail.startIndex..<tail.endIndex, in: tail)
            let matches = regex.matches(in: tail, range: range)
            for m in matches.reversed() {
                if m.numberOfRanges >= 2,
                   let r = Range(m.range(at: 1), in: tail),
                   let p = UInt16(tail[r]),
                   p >= 1024 {
                    return p
                }
            }
        }
    }
    return nil
}

// MARK: - Main

signal(SIGPIPE, SIG_IGN)
let cfg = parseArgs()

logInfo("querying unicast mDNS \(cfg.deviceIP):5353 for _remotepairing._tcp.local ...")
guard let svc = discoverRemotePairing(deviceIP: cfg.deviceIP, timeoutSec: cfg.mdnsTimeoutSec) else {
    logInfo("error: no _remotepairing._tcp response from \(cfg.deviceIP):5353 within \(Int(cfg.mdnsTimeoutSec))s.")
    logInfo("hint: ensure iPhone screen is unlocked, Wi-Fi is connected, and router allows UDP/5353 + TCP/49152 between subnets.")
    exit(1)
}

let controlPort = cfg.controlPortOverride ?? svc.port
let proxyHost = "t3-coredevice-relay.local"
logInfo("discovered service '\(svc.instanceName)' port=\(controlPort) txt=\(svc.txtRecords.count) record(s)")
if cfg.verbose && !svc.txtRecords.isEmpty {
    logInfo("TXT: \(svc.txtRecords.joined(separator: " "))")
}

let relayMgr = TCPRelayManager(bindIP: cfg.bindIP, deviceIP: cfg.deviceIP, verbose: cfg.verbose)
guard relayMgr.ensureForwarding(port: controlPort, label: "control") else {
    logInfo("error: failed to bind control relay on \(cfg.bindIP):\(controlPort)")
    exit(1)
}

// 1. Start `dns-sd -P` proxy registration bound to Mac's local IP (passes CUNetLinkManager ARP check).
let dnssd = Process()
dnssd.executableURL = URL(fileURLWithPath: "/usr/bin/dns-sd")
var dnssdArgs = [
    "-P",
    svc.instanceName,
    "_remotepairing._tcp",
    "local",
    String(controlPort),
    proxyHost,
    cfg.bindIP
]
dnssdArgs.append(contentsOf: svc.txtRecords)
dnssd.arguments = dnssdArgs
dnssd.standardOutput = FileHandle.nullDevice
dnssd.standardError = FileHandle.nullDevice
try dnssd.run()
logInfo("advertising Bonjour proxy '\(svc.instanceName)' -> \(cfg.bindIP):\(controlPort) via dns-sd -P")

// 2. Stream `remotepairingd` logs and auto-forward dynamic tunnel ports on "Got tunnel endpoint".
let logProc = Process()
logProc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
logProc.arguments = [
    "stream",
    "--info",
    "--debug",
    "--style", "compact",
    "--predicate", "process == \"remotepairingd\""
]
let logPipe = Pipe()
logProc.standardOutput = logPipe
logProc.standardError = FileHandle.nullDevice
try logProc.run()
logInfo("watching remotepairingd logs for dynamic tunnel endpoints (ready for `xcrun devicectl list devices`)")

var shuttingDown = false
let shutdownLock = NSLock()
func shutdownAll() {
    shutdownLock.lock()
    if shuttingDown {
        shutdownLock.unlock()
        return
    }
    shuttingDown = true
    shutdownLock.unlock()

    logInfo("shutting down relay and unregistering Bonjour proxy...")
    if logProc.isRunning { logProc.terminate() }
    if dnssd.isRunning { dnssd.terminate() }
    relayMgr.stopAll()
    exit(0)
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigIntSrc.setEventHandler { shutdownAll() }
sigIntSrc.resume()
let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigTermSrc.setEventHandler { shutdownAll() }
sigTermSrc.resume()

DispatchQueue.global(qos: .utility).async {
    let fh = logPipe.fileHandleForReading
    var pending = Data()
    while true {
        let chunk = fh.availableData
        if chunk.isEmpty { break }
        pending.append(chunk)
        while let nl = pending.firstIndex(of: 0x0A) {
            let lineData = pending[pending.startIndex..<nl]
            pending.removeSubrange(pending.startIndex...nl)
            let line = String(decoding: lineData, as: UTF8.self)
            if let dynPort = extractTunnelPort(from: line) {
                if cfg.verbose { logInfo("remotepairingd tunnel endpoint port=\(dynPort)") }
                relayMgr.ensureForwarding(port: dynPort, label: "tunnel")
            }
        }
    }
}

dispatchMain()
SWIFT_EOF

SRC_HASH="$(shasum -a 256 "$SWIFT_SRC" | awk '{print $1}' | cut -c1-16)"
BIN_CACHE="${TMPDIR:-/tmp}/coredevice-subnet-relay-${SRC_HASH}.bin"

if [[ ! -x "$BIN_CACHE" ]]; then
  TMP_BIN="${BIN_CACHE}.tmp.$$"
  swiftc -O -warnings-as-errors "$SWIFT_SRC" -o "$TMP_BIN"
  mv -f "$TMP_BIN" "$BIN_CACHE"
fi

if [[ "$COMPILE_ONLY" == "1" ]]; then
  echo "Compiled and verified helper: $BIN_CACHE"
  exit 0
fi

if [[ -z "$DEVICE_IP" ]]; then
  echo "error: missing required <device-ip> argument." >&2
  usage >&2
  exit 2
fi

# Validate IPv4 format for <device-ip>.
if ! [[ "$DEVICE_IP" =~ '^([0-9]{1,3}\.){3}[0-9]{1,3}$' ]]; then
  echo "error: <device-ip> must be an IPv4 address (got '$DEVICE_IP')." >&2
  exit 2
fi

if [[ -z "$IFACE" ]]; then
  IFACE="$(route -n get default 2>/dev/null | awk '/interface:/ {print $2; exit}')"
  IFACE="${IFACE:-en0}"
fi

if [[ -z "$BIND_IP" ]]; then
  BIND_IP="$(ipconfig getifaddr "$IFACE" 2>/dev/null || true)"
  if [[ -z "$BIND_IP" ]]; then
    echo "error: could not determine IPv4 address for interface '$IFACE'. Pass --iface <ifname> or --bind-ip <ipv4>." >&2
    exit 1
  fi
fi

if [[ "$BIND_IP" == "$DEVICE_IP" ]]; then
  echo "error: <device-ip> ($DEVICE_IP) matches local interface IP ($BIND_IP)." >&2
  exit 2
fi

echo "Cross-subnet CoreDevice relay: device=${DEVICE_IP} via local ${IFACE} (${BIND_IP})"
exec "$BIN_CACHE" "$DEVICE_IP" "$BIND_IP" "${CONTROL_PORT:-0}" "$MDNS_TIMEOUT" "$VERBOSE"
