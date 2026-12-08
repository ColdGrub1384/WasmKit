// Swift version: DEVELOPMENT-SNAPSHOT-2024-06-13-a

typealias Foo = @convention(c) () -> ()

@_extern(c)
func bar() -> Void

@_silgen_name("wasi_print_static")
func wasi_print(_ string: StaticString)

@_silgen_name("wasi_print_c")
func wasi_print(_ string: UnsafeBufferPointer<UInt8>)

// The entry point of this WASI program.
@_expose(wasm, "_start")
@_cdecl("_start")
func _start() {

    bar()

    // Load foo.wasm
    let fooHandle: Int32
    switch dlopen(path: "libfoo.so", flags: 0) {
    case .success(let handle):
        fooHandle = handle
    case .failure(let error):
        error.print()
        return
    }

    // Call foo from foo.wasm
    let foo: Foo
    switch dlsym(handle: fooHandle, symbol: "foo") {
    case .success(let ptr):
        foo = unsafeBitCast(ptr, to: Foo.self)
    case .failure(let error):
        error.print()
        return
    }
    foo()
}
