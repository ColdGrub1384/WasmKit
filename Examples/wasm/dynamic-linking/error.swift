// Swift version: DEVELOPMENT-SNAPSHOT-2024-06-13-a

struct Error: Swift.Error {
    let message: InlineArray<200, UInt8>
    func print() {
        message.span.withUnsafeBytes { buffer in
            wasi_print(buffer.bindMemory(to: UInt8.self))
        }
        wasi_print("\n")
    }
}

