import Foundation
import Testing
import WasmKit
import WasmParser
import WAT

@_spi(WASIPlatform) @testable import WASI

@Suite
struct WASIDynamicLoaderTests {

    static var libURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
    }

    static var mainModuleURL: URL {
        libURL
            .appendingPathComponent("wasi-dylink-main.wat")
    }

    static var mainModule: Module {
        get throws {
            try parseWasm(bytes: wat2wasm(String(contentsOf: mainModuleURL, encoding: .utf8))) 
        }
    }

    @Test
    func loadSideModuleFromFileSystemDylinkRunpath() throws {
        let store = Store(engine: Engine())
        let wasi = try WASIBridgeToHost(
            preopens: [WASIBridgeToHost.Preopen(guestPath: "/lib", hostPath: Self.libURL.path)]
        )
        try wasi.runAndClose { wasi in
            var imports = Imports()
            wasi.link(to: &imports, store: store, capabilities: [.process])
            let dynamicLoader = try wasi.dynamicLoader(mainModule: Self.mainModule, store: store, imports: imports)
            let retCode = try wasi.start(dynamicLoader.mainInstance)
            #expect(retCode == 2)
            try wasi.close()
        }
    }

    @Test
    func loadSideModuleFromFileSystemLdLibraryPath() throws {
        let store = Store(engine: Engine())
        let wasi = try WASIBridgeToHost(
            environment: ["LD_LIBRARY_PATH": "/local/lib"],
            preopens: [WASIBridgeToHost.Preopen(guestPath: "/local/lib", hostPath: Self.libURL.path)]
        )
        try wasi.runAndClose { wasi in
            var imports = Imports()
            wasi.link(to: &imports, store: store, capabilities: [.process])
            let dynamicLoader = try wasi.dynamicLoader(mainModule: Self.mainModule, store: store, imports: imports)
            let retCode = try wasi.start(dynamicLoader.mainInstance)
            #expect(retCode == 2)
            try wasi.close()
        }
    }

}
