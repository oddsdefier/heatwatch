import Foundation
import Darwin
import Hardware
import HeatWatchCore

enum HardwareChecks {
    private static func fourcc(_ s: String) -> UInt32 {
        let bytes = Array(s.utf8)
        precondition(bytes.count == 4)
        return (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
    }

    static func run() {
        // flt (4-byte IEEE 754 float)
        var f: Float = 54.5
        let fltBytes = withUnsafeBytes(of: &f) { Array($0) }
        let fltDecoded = hw_decode_smc(fourcc("flt "), fltBytes, 4)
        precondition(abs(fltDecoded - 54.5) < 0.001, "flt decode failed: \(fltDecoded)")

        // Non-finite floats must return NaN
        for badFloat: Float in [.nan, .infinity, -.infinity] {
            var val = badFloat
            let bytes = withUnsafeBytes(of: &val) { Array($0) }
            precondition(hw_decode_smc(fourcc("flt "), bytes, 4).isNaN)
        }

        // sp78 (signed 7.8 fixed point): +42.5 = 42*256 + 128 = 0x2A80
        let spPos: [UInt8] = [0x2A, 0x80]
        precondition(abs(hw_decode_smc(fourcc("sp78"), spPos, 2) - 42.5) < 0.001)

        // sp78 negative & extremes: -2.5 = 0xFD80, min = -128.0 = 0x8000, max = 127.996 = 0x7FFF
        let spNeg: [UInt8] = [0xFD, 0x80]
        precondition(abs(hw_decode_smc(fourcc("sp78"), spNeg, 2) - (-2.5)) < 0.001)
        precondition(abs(hw_decode_smc(fourcc("sp78"), [0x80, 0x00], 2) - (-128.0)) < 0.001)
        precondition(abs(hw_decode_smc(fourcc("sp78"), [0x7F, 0xFF], 2) - (32767.0 / 256.0)) < 0.001)

        // fp88 (unsigned 8.8 fixed point): 130.25 = 0x8240
        let fp88: [UInt8] = [0x82, 0x40]
        precondition(abs(hw_decode_smc(fourcc("fp88"), fp88, 2) - 130.25) < 0.001)

        // fpe2 (unsigned 14.2 fixed point): 2400.5 rpm = 9602 = 0x2582, max = 16383.75 = 0xFFFF
        let fpe2: [UInt8] = [0x25, 0x82]
        precondition(abs(hw_decode_smc(fourcc("fpe2"), fpe2, 2) - 2400.5) < 0.001)
        precondition(abs(hw_decode_smc(fourcc("fpe2"), [0xFF, 0xFF], 2) - 16383.75) < 0.001)

        // ui8, ui16, si16, ui32 including extremes
        precondition(hw_decode_smc(fourcc("ui8 "), [2], 1) == 2)
        precondition(hw_decode_smc(fourcc("ui16"), [0x01, 0x00], 2) == 256)
        precondition(hw_decode_smc(fourcc("ui16"), [0xFF, 0xFF], 2) == 65535)
        precondition(hw_decode_smc(fourcc("si16"), [0xFF, 0xF6], 2) == -10)
        precondition(hw_decode_smc(fourcc("ui32"), [0x00, 0x01, 0x00, 0x00], 4) == 65536)
        precondition(hw_decode_smc(fourcc("ui32"), [0xFF, 0xFF, 0xFF, 0xFF], 4) == 4_294_967_295)

        // Invalid sizes, null pointers, or unknown types return NaN.
        precondition(hw_decode_smc(fourcc("flt "), [0, 0], 2).isNaN)
        precondition(hw_decode_smc(fourcc("xxxx"), [0, 0, 0, 0], 4).isNaN)
        precondition(hw_decode_smc(fourcc("ui8 "), [1], 0).isNaN)
        precondition(hw_sensor(nil, "Tp01").isNaN)

        // Clock table entries hold (frequency, voltage) as little-endian pairs, in kHz or Hz.
        func clockEntry(_ raw: UInt32) -> [UInt8] {
            withUnsafeBytes(of: raw.littleEndian) { Array($0) } + [0, 0, 0, 0]
        }
        let clockTable = clockEntry(912_000) + clockEntry(4_464_000) + clockEntry(3_204_000_000) + clockEntry(0)
        precondition(hw_decode_clock_mhz(clockTable, clockTable.count, 0) == 912)
        precondition(hw_decode_clock_mhz(clockTable, clockTable.count, 1) == 4_464)
        precondition(hw_decode_clock_mhz(clockTable, clockTable.count, 2) == 3_204)
        precondition(hw_decode_clock_mhz(clockTable, clockTable.count, 3).isNaN)
        precondition(hw_decode_clock_mhz(clockTable, clockTable.count, 4).isNaN)
        precondition(hw_decode_clock_mhz(clockTable, clockTable.count, -1).isNaN)
        precondition(hw_decode_clock_mhz(nil, 8, 0).isNaN)
        precondition(hw_decode_clock_mhz([0x01, 0x02, 0x03, 0x04], 4, 0).isNaN)
        precondition(hw_clock_mhz(nil).isNaN)

        // Verified E-core / Darwin background throttle primitive
        precondition(hw_set_background_verified(0, 1, 1) == 0, "PID 0 must be rejected")
        precondition(hw_set_background_verified(1, 1, 1) == 0, "PID 1 must be rejected")
        precondition(hw_set_background_verified(ProcessInfo.processInfo.processIdentifier, 1, 1) == 0, "Self PID must be rejected")

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["10"]
        do {
            try sleeper.run()
            defer {
                if sleeper.isRunning { sleeper.terminate() }
                sleeper.waitUntilExit()
            }
            let pid = sleeper.processIdentifier
            var nodesPtr: UnsafeMutablePointer<HWProcessNode>?
            let nodeCount = hw_user_process_tree(&nodesPtr)
            precondition(nodeCount > 0 && nodesPtr != nil, "hw_user_process_tree must enumerate child")
            var birth: UInt64 = 0
            if let ptr = nodesPtr {
                defer { hw_free_tree(ptr) }
                for i in 0..<Int(nodeCount) where ptr[i].pid == pid {
                    birth = ptr[i].birth
                    break
                }
            }
            precondition(birth != 0, "Child birth timestamp must be populated")
            precondition(hw_process_alive(pid, birth) == 1, "Child must verify alive with exact birth")
            precondition(hw_process_alive(pid, birth ^ 1) == 0, "Child must fail alive check with mismatched birth")
            precondition(hw_signal_verified(pid, birth ^ 1, SIGCONT) == 0, "Signal with wrong birth must be rejected")
            precondition(hw_signal_verified(pid, birth, 0) == 1, "Signal 0 probe with exact birth must succeed")
            var pathBuf = [CChar](repeating: 0, count: 1024)
            let pathLen = hw_process_path(pid, &pathBuf, UInt32(pathBuf.count))
            precondition(pathLen > 0, "hw_process_path must return child path")
            let path = pathBuf.withUnsafeBufferPointer { buf in
                buf.baseAddress.map { String(cString: $0) } ?? ""
            }
            precondition(path.hasSuffix("/sleep"), "Unexpected child path: \(path)")
            var titleBuf = [CChar](repeating: 0, count: 128)
            precondition(hw_process_title(pid, &titleBuf, UInt32(titleBuf.count)) >= 0)
            precondition(hw_process_title(pid, nil, 0) == 0)
            precondition(hw_set_background_verified(pid, birth ^ 1, 1) == 0, "Wrong birth must be rejected")
            precondition(hw_set_background_verified(pid, birth, 1) == 1, "Setting background throttle on child must succeed")
            precondition(hw_set_background_verified(pid, birth, 0) == 1, "Clearing background throttle on child must succeed")
        } catch {
            preconditionFailure("Failed to launch test sleep process: \(error)")
        }

        // Bounded posix_spawn /bin/ps fallback check (numeric counters + lstart only, no NSTask regression)
        var psTimesMS: [Double] = []
        for _ in 0..<5 {
            let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            var psPtr: UnsafeMutablePointer<CChar>?
            let psLen = hw_read_ps_fallback(&psPtr)
            let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            precondition(psLen > 0 && psPtr != nil, "hw_read_ps_fallback must return ps output")
            if let ptr = psPtr {
                defer { hw_free_buffer(ptr) }
                let text = ptr.withMemoryRebound(to: UInt8.self, capacity: Int(psLen)) { bytes in
                    String(decoding: UnsafeBufferPointer(start: bytes, count: Int(psLen)), as: UTF8.self)
                }
                let lines = text.split(separator: "\n")
                precondition(lines.count >= 5, "hw_read_ps_fallback must enumerate live processes")
                for line in lines {
                    precondition(!line.contains("/"), "ps fallback must never emit filesystem paths or command args: \(line)")
                    let fields = line.split(whereSeparator: \.isWhitespace)
                    precondition(fields.count == 7 && Int32(fields[0]) != nil, "ps fallback must emit strictly 7 numeric/lstart columns")
                    precondition(SamplingCatalog.cpuTime(String(fields[1])) != nil, "ps fallback column 2 must be valid CPU time: \(fields[1])")
                }
            }
            psTimesMS.append(Double(t1 - t0) / 1_000_000.0)
        }
        psTimesMS.sort()
        let psMedianMS = psTimesMS[psTimesMS.count / 2]
        precondition(psMedianMS < 50.0, "hw_read_ps_fallback median (\(psMedianMS)ms) regressed above 50ms budget")

        print("Passed C SMC decoder, verified E-core throttle, and bounded ps fallback checks.")
    }
}
