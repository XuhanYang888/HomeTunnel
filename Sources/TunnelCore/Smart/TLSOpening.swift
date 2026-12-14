import Foundation

/// Recognize only the outer framing of the initial TLS handshake. Never
/// include a second message, ChangeCipherSpec, or 0-RTT data in a retry.
enum TLSOpening: Equatable {
    case incomplete, passthrough, clientHello(Int)
    static let limit = 65_536

    static func inspect(_ bytes: Data) -> Self {
        bytes.withUnsafeBytes { (data: UnsafeRawBufferPointer) -> Self in
            var offset = 0
            var remaining = 0
            for _ in 0..<16 {
                guard offset < data.count else { return .incomplete }
                guard data[offset] == 22 else { return .passthrough }
                guard offset + 5 <= data.count else { return .incomplete }
                let length = Int(data[offset + 3]) * 256 + Int(data[offset + 4])
                guard data[offset + 1] == 3, data[offset + 2] <= 3,
                      (1...16_384).contains(length), offset + 5 + length <= limit else {
                    return .passthrough
                }
                if offset == 0 {
                    guard length >= 4 else { return .passthrough }
                    guard data.count >= 9 else { return .incomplete }
                    guard data[5] == 1, data[6] == 0 else { return .passthrough }
                    remaining = 4 + Int(data[7]) * 256 + Int(data[8])
                    guard remaining >= 45, remaining + 5 <= limit else { return .passthrough }
                }
                guard length <= remaining else { return .passthrough }
                offset += 5 + length
                guard offset <= data.count else { return .incomplete }
                remaining -= length
                if remaining == 0 { return .clientHello(offset) }
            }
            return .passthrough
        }
    }

    static func startsServerHello(_ bytes: Data) -> Bool {
        bytes.count >= 6 && bytes.first == 22 && bytes[bytes.startIndex + 1] == 3 &&
            bytes[bytes.startIndex + 5] == 2
    }
}
