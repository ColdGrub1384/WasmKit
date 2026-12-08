// This example demonstrates dynamic linking support in WasmKit.

import WasmKit
import WasmKitWASI
import Foundation

@main
struct Example {

    static let executablePath = "wasm/dynamic-linking/dylink.wasm"

    static let undefinedImports = [
        ("free", FunctionType(parameters: [.i32])),
        ("posix_memalign", FunctionType(parameters: [.i32, .i32, .i32], results: [.i32]))
    ]
 
    static func main() throws {

        // Parse the main module.
        let module = try parseWasm(filePath: executablePath)

        // Create a WASI instance forwarding to the host environment.
        let wasi = try WASIBridgeToHost()

        // Start the WASI command-line application and close the bridge.
        let exitCode = try wasi.runAndClose { wasi in
            
            // Create engine and store.
            let engine = Engine()
            let store = Store(engine: engine)
            
            // Add WASI imports.
            var imports = Imports()
            wasi.link(to: &imports, store: store)

            // Add other required imports.
            for (name, type) in undefinedImports {
                imports.define(module: "env", name: name, Function(store: store, type: type, body: { _, _ in return [] }))
            }

            // Create the dynamic linker and instantiate the module.
            let dynamicLinker = DynamicLinker(
                main: module,
                executablePath: executablePath,
                store: store,
                imports: imports,
            )
            let instance = try dynamicLinker.instantiate()
            return try wasi.start(instance)
        }
        // Exit the Swift program with the WASI exit code.
        exit(Int32(exitCode))
    }
}
