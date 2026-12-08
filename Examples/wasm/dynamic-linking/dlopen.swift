// Swift version: DEVELOPMENT-SNAPSHOT-2024-06-13-a

// This is a demo of dlopen / dlsym written in Embedded Swift.
// It loads 'foo.wasm' and calls its 'foo' function

typealias DlopenResult = Result<Int32, Error>

@_extern(wasm, module: "wasmkit", name: "dlopen")
@_extern(c)
func __wasm_kit_dlopen(
    _ path: UnsafePointer<UInt8>, _ path_len: Int32,
    _ flags: Int32,
    _ error_buf: UnsafeMutableRawPointer!, _ error_buf_len: Int32,
    _ ld_library_path: UnsafePointer<Int8>!, _ ld_library_path_len: Int32,
    _ handle: UnsafeMutableRawPointer
) -> Int32

func dlopen(path: StaticString, flags: Int) -> DlopenResult {
    var handle: Int32 = 0
    return withUnsafeTemporaryAllocation(byteCount: 200, alignment: 2) { errBuf in
        let retCode = withUnsafeMutablePointer(to: &handle) { handlePtr in
            path.withUTF8Buffer { cPath in
                __wasm_kit_dlopen(cPath.baseAddress!, Int32(cPath.count), Int32(flags), errBuf.baseAddress, Int32(errBuf.count), nil, 0, handlePtr)
            }
        }
        if retCode == 0 {
            return DlopenResult.success(handle)
        } else {
            var bytes = InlineArray<200, UInt8>(repeating: 0)
            for (i, byte) in errBuf.enumerated() { bytes[i] = byte }
            return DlopenResult.failure(Error(message: bytes))
        }
    }
}

