@_extern(wasm, module: "wasi_snapshot_preview1", name: "fd_write")
@_extern(c)
func fd_write(fd: Int32, iovs: UnsafeRawPointer, iovs_len: Int32, nwritten: UnsafeMutablePointer<Int32>) -> Int32

@_expose(wasm, "wasi_print_static")
func wasi_print(_ string: StaticString) { string.withUTF8Buffer { wasi_print($0) } }

@_expose(wasm, "wasi_print_c")
func wasi_print(_ string: UnsafeBufferPointer<UInt8>) {
     withUnsafeTemporaryAllocation(byteCount: 8, alignment: 4) { iov in
        let iov = iov.baseAddress!
        iov.advanced(by: 0).storeBytes(of: string.baseAddress!, as: UnsafeRawPointer.self)
        iov.advanced(by: 4).storeBytes(of: Int32(string.count), as: Int32.self)
        var nwritten: Int32 = 0
        _ = fd_write(fd: 1, iovs: iov, iovs_len: 1, nwritten: &nwritten)
    }
}
