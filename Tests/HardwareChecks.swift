import Foundation
import Hardware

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

        // Non-finite float must return NaN
        var nanF: Float = .nan
        let nanBytes = withUnsafeBytes(of: &nanF) { Array($0) }
        precondition(hw_decode_smc(fourcc("flt "), nanBytes, 4).isNaN)

        // sp78 (signed 7.8 fixed point): +42.5 = 42*256 + 128 = 0x2A80
        let spPos: [UInt8] = [0x2A, 0x80]
        precondition(abs(hw_decode_smc(fourcc("sp78"), spPos, 2) - 42.5) < 0.001)

        // sp78 negative: -2.5 = -640 = 0xFD80
        let spNeg: [UInt8] = [0xFD, 0x80]
        precondition(abs(hw_decode_smc(fourcc("sp78"), spNeg, 2) - (-2.5)) < 0.001)

        // fp88 (unsigned 8.8 fixed point): 130.25 = 0x8240
        let fp88: [UInt8] = [0x82, 0x40]
        precondition(abs(hw_decode_smc(fourcc("fp88"), fp88, 2) - 130.25) < 0.001)

        // fpe2 (unsigned 14.2 fixed point): 2400.5 rpm = 9602 = 0x2582
        let fpe2: [UInt8] = [0x25, 0x82]
        precondition(abs(hw_decode_smc(fourcc("fpe2"), fpe2, 2) - 2400.5) < 0.001)

        // ui8, ui16, si16, ui32
        precondition(hw_decode_smc(fourcc("ui8 "), [2], 1) == 2)
        precondition(hw_decode_smc(fourcc("ui16"), [0x01, 0x00], 2) == 256)
        precondition(hw_decode_smc(fourcc("si16"), [0xFF, 0xF6], 2) == -10)
        precondition(hw_decode_smc(fourcc("ui32"), [0x00, 0x01, 0x00, 0x00], 4) == 65536)

        // Invalid sizes or unknown type -> NaN
        precondition(hw_decode_smc(fourcc("flt "), [0, 0], 2).isNaN)
        precondition(hw_decode_smc(fourcc("xxxx"), [0, 0, 0, 0], 4).isNaN)
        precondition(hw_decode_smc(fourcc("ui8 "), [1], 0).isNaN)

        print("Passed C SMC decoder checks across all supported formats.")
    }
}
