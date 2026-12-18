#if os(macOS) || os(iOS) || os(Linux) || os(Android)
    import Foundation
    import Synchronization
    import Testing
    import WAT
    import WASI
    import WasmKit
    import WasmKitWASI
    import WasmKitWASIThreads
    import WasmKitDynamicLoader

    @Suite(.enabled(if: Engine().configuration.memoryBoundsChecking == .mprotect)) struct WASIThreadsDynamicLoaderTests {

        static var libURL: URL {
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent("Fixtures")
        }

        static func parse(moduleURL: URL) throws -> Module {
            let content = try String(contentsOf: moduleURL, encoding: .utf8)
            return try parseWasm(bytes: wat2wasm(content), features: .all)
        }

        static var mainModule: Module {
            get throws {
                try parse(moduleURL: libURL.appendingPathComponent("wasi-threads-dylink-main.wat"))
            }
        }

        static var sideModule: Module {
            get throws {
                try parse(moduleURL: libURL.appendingPathComponent("wasi-threads-dylink-side.wat"))
            }
        }

        static var runtimeSideModule: Module {
            get throws {
                try parse(moduleURL: libURL.appendingPathComponent("wasi-threads-dylink-runtime-side.wat"))
            }
        }

        struct LoggedValue: Equatable {
            var tid: Int
            var value: UInt32
        }

        @Test
        func sideModules() throws {
            // This checks that both the global and thread local memory for dynamically linked modules is correct
            // when duplicated for thread creation. It loads a module at the initialization of `DynamicLoader`
            // and another one later which has its memory allocated with malloc.

            let store = Store(engine: Engine(configuration: .init(features: .all)))
            let processControl = WASIThreadsProcessControl(
                terminateAfterMainReturn: { code in
                    exit(Int32(truncatingIfNeeded: code))
                },
                terminateAfterWorkerFailure: { error in
                    fputs("error: \(error)\n", stderr)
                    exit(Int32(truncatingIfNeeded: (error as? WASIExitCode)?.code ?? 1))
                }
            )

            let loggedIntegers = Mutex([LoggedValue]())

            let threads_semaphores = Mutex([Int:DispatchSemaphore]())
            let main = try Self.mainModule
            let threads = try WASIThreads(
                module: main,
                engine: store.engine,
                configuration: .init(maximumThreads: 2),
                processControl: processControl,
                childImports: { store in
                    var imports = Imports()
                    imports.define(module: "env", name: "log_int", Function(store: store, type: .init(parameters: [.i32]), body: { caller, params in
                        loggedIntegers.withLock {
                            $0.append(LoggedValue(tid: caller.store.dynamicLoader.tid, value: params[0].i32))
                        }
                        return []
                    }))
                    imports.define(module: "env", name: "wait_thread", Function(store: store, type: .init(parameters: [.i32]), body: { caller, params in
                        let semaphore = DispatchSemaphore(value: 0)
                        threads_semaphores.withLock {
                            $0[Int(params[0].i32)] = semaphore
                        }
                        semaphore.wait()
                        return []
                    }))
                    imports.define(module: "env", name: "thread_done", Function(store: store, type: .init(parameters: [.i32]), body: { caller, params in
                        _ = threads_semaphores.withLock {
                            $0[Int(params[0].i32)]?.signal()
                        }
                        return []
                    }))
                    return imports
                }
            )
            let imports = try threads.makeImports(store: store)
            var dynamicLoader = try DynamicLoader(
                store: store,
                mainModule: main,
                sideModules: [Self.sideModule],
                imports: imports
            )
            _ = try dynamicLoader.load(try Self.runtimeSideModule)
            try dynamicLoader.mainInstance.exportedFunction(name: "_start")!()
            
            let expectedValues = [
                (tid: 0, value: 1),
                (tid: 0, value: 1),
                (tid: 1, value: 0),
                (tid: 1, value: 2),
                (tid: 0, value: 1)
            ].map({ LoggedValue(tid: $0.tid, value: $0.value) })
            loggedIntegers.withLock {
                #expect($0 == expectedValues)
            }
        }
    }
#endif
