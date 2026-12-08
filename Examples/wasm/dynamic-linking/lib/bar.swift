// Swift version: DEVELOPMENT-SNAPSHOT-2024-06-13-a

// This is a demo of dlopen / dlsym written in Embedded Swift.
// It loads 'hello.wasm' and calls its _start function

@_silgen_name("wasi_print_static")
func wasi_print(_ string: StaticString)

// The entry point of this WASI program.
@_expose(wasm, "bar")
@_cdecl("bar")
func bar() {
    wasi_print("Hello from bar!\n")
}
