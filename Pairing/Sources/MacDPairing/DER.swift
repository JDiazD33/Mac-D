import Foundation

/// The small subset of DER that a self-signed X.509 certificate needs.
enum DER {
    enum Tag {
        static let boolean: UInt8 = 0x01
        static let integer: UInt8 = 0x02
        static let bitString: UInt8 = 0x03
        static let octetString: UInt8 = 0x04
        static let objectIdentifier: UInt8 = 0x06
        static let utf8String: UInt8 = 0x0C
        static let utcTime: UInt8 = 0x17
        static let generalizedTime: UInt8 = 0x18
        static let sequence: UInt8 = 0x30
        static let set: UInt8 = 0x31
    }

    /// Definite length: short form below 128, otherwise the minimal number of big-endian bytes.
    static func length(_ count: Int) -> [UInt8] {
        precondition(count >= 0, "Negative DER length")
        if count < 0x80 { return [UInt8(count)] }
        var digits: [UInt8] = []
        var remaining = count
        while remaining > 0 {
            digits.insert(UInt8(truncatingIfNeeded: remaining), at: 0)
            remaining >>= 8
        }
        return [0x80 | UInt8(digits.count)] + digits
    }

    static func encode(tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + length(content.count) + content
    }

    static func sequence(_ elements: [UInt8]...) -> [UInt8] {
        encode(tag: Tag.sequence, elements.flatMap { $0 })
    }

    static func set(_ elements: [UInt8]...) -> [UInt8] {
        encode(tag: Tag.set, elements.flatMap { $0 })
    }

    /// Context-specific constructed tag, e.g. `[0]` is `0xA0`.
    static func explicit(_ number: UInt8, _ content: [UInt8]) -> [UInt8] {
        precondition(number < 0x1F, "Only low tag numbers are supported")
        return encode(tag: 0xA0 | number, content)
    }

    static func boolean(_ value: Bool) -> [UInt8] {
        encode(tag: Tag.boolean, [value ? 0xFF : 0x00])
    }

    static func integer(_ value: Int) -> [UInt8] {
        precondition(value >= 0, "Only non-negative integers are supported")
        var bytes: [UInt8] = []
        var remaining = value
        repeat {
            bytes.insert(UInt8(truncatingIfNeeded: remaining), at: 0)
            remaining >>= 8
        } while remaining > 0
        return unsignedInteger(bytes)
    }

    /// Encodes a non-negative big-endian magnitude as the shortest INTEGER:
    /// redundant leading zeros are dropped and one is added when the high bit is set.
    static func unsignedInteger(_ magnitude: [UInt8]) -> [UInt8] {
        var bytes = Array(magnitude.drop(while: { $0 == 0 }))
        if bytes.isEmpty || bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return encode(tag: Tag.integer, bytes)
    }

    static func objectIdentifier(_ components: [UInt]) -> [UInt8] {
        precondition(components.count >= 2, "An object identifier needs at least two arcs")
        precondition(components[0] <= 2 && (components[0] == 2 || components[1] < 40), "Invalid object identifier")
        var content = base128(components[0] * 40 + components[1])
        for component in components.dropFirst(2) {
            content += base128(component)
        }
        return encode(tag: Tag.objectIdentifier, content)
    }

    static func octetString(_ content: [UInt8]) -> [UInt8] {
        encode(tag: Tag.octetString, content)
    }

    /// A BIT STRING whose last byte uses all of its bits unless `unusedBits` says otherwise.
    static func bitString(_ content: [UInt8], unusedBits: UInt8 = 0) -> [UInt8] {
        precondition(unusedBits < 8, "Invalid unused bit count")
        return encode(tag: Tag.bitString, [unusedBits] + content)
    }

    static func utf8String(_ text: String) -> [UInt8] {
        encode(tag: Tag.utf8String, Array(text.utf8))
    }

    /// RFC 5280: UTCTime for 1950 through 2049, GeneralizedTime for any other year.
    static func time(_ date: Date) -> [UInt8] {
        let parts = utcComponents(of: date)
        func pad(_ value: Int, _ width: Int) -> String {
            let digits = String(value)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        let rest = pad(parts.month, 2) + pad(parts.day, 2) + pad(parts.hour, 2)
            + pad(parts.minute, 2) + pad(parts.second, 2) + "Z"
        if (1950...2049).contains(parts.year) {
            return encode(tag: Tag.utcTime, Array((pad(parts.year % 100, 2) + rest).utf8))
        }
        return encode(tag: Tag.generalizedTime, Array((pad(parts.year, 4) + rest).utf8))
    }

    private static func base128(_ value: UInt) -> [UInt8] {
        var bytes = [UInt8(value & 0x7F)]
        var remaining = value >> 7
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0x7F) | 0x80, at: 0)
            remaining >>= 7
        }
        return bytes
    }

    private static func floorDivide(_ dividend: Int, _ divisor: Int) -> Int {
        let quotient = dividend / divisor
        return dividend % divisor != 0 && (dividend < 0) != (divisor < 0) ? quotient - 1 : quotient
    }

    private static func utcComponents(of date: Date) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
        // Civil-from-days (proleptic Gregorian), so the result never depends on locale or calendar settings.
        let seconds = Int(date.timeIntervalSince1970.rounded(.down))
        let days = floorDivide(seconds, 86_400)
        let secondsOfDay = seconds - days * 86_400
        let shifted = days + 719_468
        let era = floorDivide(shifted, 146_097)
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return (year, month, day, secondsOfDay / 3_600, secondsOfDay % 3_600 / 60, secondsOfDay % 60)
    }
}
