// Build with swiftc -O -whole-module-optimization -parse-as-library Sources/HyperionCore/*.swift scripts/measure_output.swift -o /tmp/WGlowMeasure
// Add --latency to collect WLED completion samples for up to ten seconds.
// Runs locally. Use --screen only with existing screen recording permission.
// No image or LED payload is saved. All UDP destinations are bound to loopback.
import Foundation
import Darwin
import CoreVideo

private final class Receiver: @unchecked Sendable {
    let fd: Int32
    let port: UInt16
    let source: DispatchSourceRead
    let queue = DispatchQueue(label: "WGlow.measure", qos: .userInitiated)
    var times: [UInt64] = []
    var invalid = 0

    init(rgbw: Bool) {
        let socketFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        fd = socketFD
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(address.sin_len)
        withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(Darwin.bind(socketFD, $0, length) == 0)
                precondition(getsockname(socketFD, $0, &length) == 0)
            }
        }
        port = UInt16(bigEndian: address.sin_port)
        source = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: queue)
        source.setEventHandler { [weak self] in
            var buf = [UInt8](repeating: 0, count: 1500)
            while true {
                let n = recv(socketFD, &buf, 1500, MSG_DONTWAIT)
                if n < 0 { break }
                let now = DispatchTime.now().uptimeNanoseconds
                if n != (rgbw ? 490 : 370) || buf[0] != 0x41 || buf[2] != (rgbw ? 27 : 11)
                    || buf[7] != (rgbw ? 40 : 0) { self?.invalid += 1 }
                self?.times.append(now)
            }
        }
        source.setCancelHandler { close(socketFD) }
        source.resume()
    }
    deinit { source.cancel() }
}

private func usage() -> (Double, Double) {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    let cpu = Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec)/1e6
    return (cpu, Double(ru.ru_maxrss)/1048576)
}

private func wakeups() -> (interrupt: UInt64, idle: UInt64)? {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    return result == 0 ? (info.ri_interrupt_wkups, info.ri_pkg_idle_wkups) : nil
}

private func stats(_ numbers: [Double]) -> String {
    let a = numbers.sorted()
    if a.isEmpty { return "n/a" }
    return String(format: "%.3f/%.3f", a[a.count/2], a[Int(ceil(Double(a.count)*0.95))-1])
}

@main struct OutputMeasurement {
    static func main() async throws {
        if CommandLine.arguments.contains("--accelerated") {
            let engine = SmoothingEngine()
            var smooth = SmoothingConfig(enabled: true, timeMs: 110, updateFrequencyHz: 50)
            smooth.adaptive = true
            let clock = LEDOutputClock(synchronized: true, delayMs: 20)
            var target = [Double](repeating: 0, count: 480)
            var out = [UInt8]()
            var last: UInt64 = 0
            let start = ProcessInfo.processInfo.systemUptime
            for frame in 0..<(4*3600*25) {
                let stamp = UInt64(frame)*40_000_000
                let deadline = clock.deadline(stamp)
                precondition(deadline > last && deadline-stamp < 32_000_000)
                last = deadline
                if frame % 1500 == 0 { engine.reset() }
                let value = Double((frame*29)%256)
                target.withUnsafeMutableBufferPointer { $0.update(repeating: value) }
                engine.setFloatingTarget(target)
                let t = Double(deadline)*1e-9
                for tick in [t,t+0.02] {
                    let result = engine.step(now: tick, config: smooth, into: &out)
                    precondition(result.hasData && out.count == target.count)
                }
                if frame%1500 == 0 { precondition(out.first == UInt8(value)) }
            }
            print("4h virtual time, 360000 targets, 720000 smoothing ticks, 240 resets",
                  ProcessInfo.processInfo.systemUptime-start, "wall seconds, peak MiB", usage().1)
            return
        }
        let screen = CommandLine.arguments.contains("--screen")
        let seconds = max(1, min(86400, Int(ProcessInfo.processInfo.environment["WGLOW_SECONDS"] ?? "") ?? (screen ? 6 : 5)))
        let hdr = CommandLine.arguments.contains("--hdr")
        let dual = CommandLine.arguments.contains("--dual")
        let delay = CommandLine.arguments.contains("--delay") ? 20 : 0
        if screen && !ScreenCaptureManager.hasScreenCapturePermission() {
            print("Screen capture permission unavailable")
            return
        }
        let cfg = CaptureConfig(targetWidth: 320, targetHeight: 180, maxFPS: 25, dynamicRange: hdr ? .hdrPQ : .sdr)
        let inputs = dual ? [Receiver(rgbw: false),Receiver(rgbw: true)] : [Receiver(rgbw: false)]
        let clients = inputs.enumerated().map { i, input in
            let client = WLEDDirectClient()
            let server = WLEDServerConfig(host: "127.0.0.1", ddpPort: input.port)
            var color = ColorCalibrationConfig(gammaRed: 1, gammaGreen: 1, gammaBlue: 1)
            color.highPrecision = dual || hdr
            let route = i == 0 ? WLEDOutputRoute() : WLEDOutputRoute(whiteMix: 0.8, start: 10, length: 120)
            client.start(server: server, calibration: color, smoothing: .init(enabled: false), route: route,
                         clock: .init(synchronized: dual,delayMs: i == 0 ? 0 : delay))
            return client
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        let processor = ImageProcessor()
        var starts = [UInt64]()
        let lock = NSLock()
        let stream = ScreenCaptureManager()
        func process(_ base: UnsafeRawPointer, _ row: Int) {
            let t = DispatchTime.now().uptimeNanoseconds
            lock.withLock { starts.append(t) }
            func submit(_ ptr: UnsafeRawPointer, _ stride: Int, exposure: Double? = nil) {
                let border = processor.detectActiveBorder(baseAddress: ptr,width: 320,height: 180,bytesPerRow: stride,config: cfg,pqExposure: exposure)
                for c in clients {
                    c.submitLockedBGRABuffer(baseAddress: ptr,srcWidth: 320,srcHeight: 180,bytesPerRow: stride,
                                             border: border,hdr: hdr && exposure == nil ? processor.hdrFloat : nil,pqExposure: exposure,captured: t)
                }
            }
            if hdr && !dual {
                let exposure = processor.pqExposure(base: base,width: 320,height: 180,stride: row,adaptive: true)
                submit(base,row,exposure: exposure)
            } else if hdr {
                guard processor.prepareHDR(base: base, width: 320, height: 180, stride: row, adaptive: true, keepFloat: true) else { return }
                processor.hdrBGRAScratch.withUnsafeBytes { submit($0.baseAddress!,1280) }
            } else { submit(base,row) }
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let measureLatency = CommandLine.arguments.contains("--latency")
        if measureLatency {
            for client in clients {
                client.setFrameCounting(true)
                client.beginLatencyTest(start: start, deadline: start + 10_000_000_000)
            }
        }
        let initialWakeups = wakeups()
        let before = usage().0
        if screen {
            stream.onFrame = { buffer in
                guard CVPixelBufferGetWidth(buffer) == 320, CVPixelBufferGetHeight(buffer) == 180,
                      CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
                defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
                if let ptr = CVPixelBufferGetBaseAddress(buffer) { process(ptr,CVPixelBufferGetBytesPerRow(buffer)) }
            }
            try await stream.start(config: cfg)
            try await Task.sleep(nanoseconds: UInt64(seconds)*1_000_000_000)
            await stream.stop()
        } else {
            var pixels = [UInt32](repeating: 0,count: 320*180)
            for frame in 0..<(25*seconds) {
                let i = frame % 125
                if frame > 0 && frame % 750 == 0 {
                    print(String(format: "elapsed %ds peakRSS %.2fMiB", frame/25, usage().1))
                    fflush(stdout)
                }
                let word = hdr ? UInt32((250+i*4)<<20 | (420<<10) | 300) : UInt32((i+55)<<16 | (31<<8) | 18)
                pixels.withUnsafeMutableBufferPointer { $0.update(repeating: word) }
                pixels.withUnsafeBytes { process($0.baseAddress!,1280) }
                let due = start + UInt64(frame+1)*40_000_000, now = DispatchTime.now().uptimeNanoseconds
                if due > now { try await Task.sleep(nanoseconds: due-now) }
            }
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds-start)/1e9
        let after = usage()
        if let initialWakeups, let final = wakeups() {
            print("interrupt_wakeups", final.interrupt - initialWakeups.interrupt, "package_idle_wakeups", final.idle - initialWakeups.idle)
        }
        let frames = lock.withLock { starts }
        let rx = inputs.map { input in input.queue.sync { input.times } }
        let errors = inputs.map { input in input.queue.sync { input.invalid } }
        print(String(format:"duration %.2fs cpu %.2f%% peakRSS %.2fMiB",elapsed,(after.0-before)/elapsed*100,after.1))
        print("frames",frames.count,"packets",rx.map(\.count),"invalid",errors)
        for client in clients {
            let summary = client.finishLatencyTest()
            if let v = summary {
                print(String(format:"callback-to-send median/p95 ms %.3f/%.3f",v.median,v.p95), "samples", v.count)
            }
            precondition(measureLatency || summary == nil)
            if measureLatency { print("delivery", client.deliveryCounters()) }
            await client.stopAndWait()
        }
        if !screen && rx.allSatisfy({ $0.count == frames.count }) {
            for times in rx {
                print("callback-to-receive median/p95 ms",stats(zip(times,frames).map { Double($0-$1)/1e6 }))
            }
            if dual { print("absolute skew median/p95 ms",stats(zip(rx[0],rx[1]).map { abs(Double($1)-Double($0))/1e6 })) }
        }
        precondition(!frames.isEmpty && rx.allSatisfy { !$0.isEmpty } && errors.allSatisfy { $0 == 0 })
    }
}
