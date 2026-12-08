// Swift version: DEVELOPMENT-SNAPSHOT-2024-06-13-a

typealias DlsymResult = Result<Int32, Error>

@_extern(wasm, module: "wasmkit", name: "dlsym")
@_extern(c)
func __wasm_kit_dlsym(
    _ handle: Int32,
    _ symbol: UnsafePointer<UInt8>, _ symbol_len: Int32,
    _ error_buf: UnsafeMutableRawPointer!, _ error_buf_len: Int32,
    _ retptr: UnsafeMutableRawPointer
) -> Int32

func dlsym(handle: Int32, symbol: StaticString) -> DlsymResult {
    var ret: Int32 = 0
    return symbol.withUTF8Buffer { cSymbol in
        return withUnsafeTemporaryAllocation(byteCount: 200, alignment: 2) { errBuf in
            let retCode = withUnsafeMutablePointer(to: &ret) { retptr in
                __wasm_kit_dlsym(handle, cSymbol.baseAddress!, Int32(cSymbol.count), errBuf.baseAddress, Int32(errBuf.count), retptr)
            }
            if retCode == 0 {
                return DlopenResult.success(ret)
            } else {
                var bytes = InlineArray<200, UInt8>(repeating: 0)
                for (i, byte) in errBuf.enumerated() { bytes[i] = byte }
                return DlopenResult.failure(Error(message: bytes))
            }
        }
    }
}

