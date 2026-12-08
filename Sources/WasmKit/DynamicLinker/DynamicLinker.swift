import WasmParser

#if !$Embedded

    #if canImport(Darwin)
        import Darwin
    #elseif canImport(Glibc)
        import Glibc
    #elseif canImport(Musl)
        import Musl
    #elseif canImport(Android)
        import Android
    #elseif canImport(WASILibc)
        import WASILibc
    #elseif os(Windows)
        import ucrt
    #endif

    fileprivate func alignUp(byteCount: UInt32, alignment: UInt32) -> UInt32 {
        precondition(alignment > 0 && alignment.nonzeroBitCount == 1)
        let remainder = byteCount % alignment
        guard remainder != 0 else { return byteCount }
        let (aligned, overflow) = byteCount.addingReportingOverflow(alignment - remainder)
        precondition(!overflow, "WebAssembly memory layout exceeds wasm32 address space")
        return aligned
    }

    fileprivate func resolve(path: String) -> String {
        withUnsafeTemporaryAllocation(byteCount: Int(PATH_MAX), alignment: 1) {
            let ptr = $0.baseAddress!.bindMemory(to: UInt8.self, capacity: $0.count)
            if realpath("\(path)", ptr) != nil {
                var bytes = Array($0.bindMemory(to: UInt8.self))
                return String(cString: &bytes)
            } else {
                return path
            }
        }
    }

    fileprivate extension String {
        
        var lastComponent: String? {
            if let last = split(separator: "/").last {
                String(last)
            } else {
                nil
            }
        }

        func deletingLastComponent() -> String {
            var comps = split(separator: "/")
            guard comps.count > 0 else { return self }
            comps.removeLast()
            return comps.joined(separator: "/")
        }
    }

    /// A dynamic linker following the [WebAssembly Dynamic Linking](https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md) convention.
    ///
    /// The linker is responsible for loading the main module with its dependencies, managing symbol resolution accross instances, assigning memory static space and managing thread local storage.
    ///
    /// The main module is loaded first, with a memory base of 0. The heap goes after the static memory of the main module. After the heap goes the static memory of loaded dependencies. A strong reference to the linker must exist while its main module is executing.
    ///
    /// This class also provides host imports for `dlopen` and `dlsym` with signatures borrowed from WASIX. The static memory of modules loaded at runtime with `dlopen` start at the end of the shared memory. The memory must be big enough otherwise `dlopen` may fail or overwrite reserved memory. 
    ///
    /// > The `__indirect_function_table` of the main module is expected to be growable, as the linker may need to register functions in it.
    public final class DynamicLinker: Identifiable {

        // The main module.
        public let main: Module

        /// The main module instance.
        public private(set) var mainInstance: Instance?

        /// Executable path.
        public let executablePath: String?

        /// A list of directory paths to search libraries in, relative to ``DynamicLinker.executablePath``.
        public var runtimePath = [String]()

        /// The `Store` to allocate the instances in.
        public let store: Store

        /// The imports used for instantiation. Additional imports will be written by the linker for symbol resolution.
        public var imports: Imports

        /// All loaded module instances, including the main one.
        public private(set) var loaded = [Instance]()

        /// All loaded modules, including the main one.
        public private(set) var loadedModules = [Module]()

        /// Modules loaded at startup including the main module.
        public private(set) var startupLoadedModules = [Module]() 

        /// Modules loaded at runtime with dlopen or manually by the linker.
        public private(set) var runtimeLoadedModules = [Module]()

        /// The WASI thread id, where 0 is the main thread.
        ///
        /// When this value is not 0, some instantiation steps are skipped and thread local storage is reserved for modules. 
        public var tid = 0

        /// The size reserved for thread local storage, which is 16MiB by default.
        ///
        /// WASI libc and modules that statically link it manage their own TLS dynamically with malloc.
        /// For other modules instantiated during the creation of a new thread, a space is reserved by the linker.
        /// The space reserved by the linker for TLS is determined by this value. A trap may be reached if it does not fit in the shared memory.
        public var tlsMaxSize: UInt32 = 1677721

        /// An object tracking the thread local memory reserved by the linker for modules, in its own thread.
        public var threadLocalStorage: ThreadLocalStorage? 

        internal var memory: Memory?

        internal var indirectFunctionTable: Table?

        internal var exceptionTags = [String:Tag]()

        private var mainModuleRuntimePaths = [String]()

        private var parsedModulePaths = [Module.Identifier:String]()

        private var loadedInstances = [(handle: InternalInstance, filePath: String?)]()

        private var totalTableSize: Int32 = 0

        private var memoryBases: [UInt32] = [0]
        
        private var tableBases: [UInt32] = [0]
        
        private var memoryBase: UInt32 = 0

        private var tableBase: UInt32 = 0

        private var tlsBegin: UInt32 = 0

        private var mainLinkerId: Identifier!

        private var _tls = PlatformMutex([UnsafeRawBufferPointer.SubSequence]())

        private var resolutionHandlers = [(() throws -> ())]()

        /// Initializes the dynamic linker.
        ///
        /// - Parameters:
        ///     - main: The main executable module.
        ///     - executablePath: Executable path.
        ///     - runtimePath: A list of directory paths to search libraries in.
        ///     - store: The `Store` to allocate the instances in.
        ///     - imports: The imports used for instantiation.
        public init(
            main: Module,
            executablePath: String? = nil,
            runtimePath: [String] = [],
            store: Store,
            imports: Imports,
        ) {
            self.id = Self.linkerCount.withLock { $0 }
            self.main = main
            self.executablePath = executablePath
            self.runtimePath = runtimePath
            self.store = store
            self.imports = imports
            self.mainLinkerId = id

            Self.linkers.withLock {
                $0[id] = WeakBox(linker: self) 
            }
            Self.linkerCount.withLock { $0 += 1 }
        }

        deinit {
            Self.linkers.withLock {
                $0[id] = nil
            }

            Self.instances.withLock {
                let linkerIds = $0.keys
                for linkerId in linkerIds {
                    if $0[linkerId] == id {
                        $0[linkerId] = nil
                    }
                }
            }

            Self.subLinkers.withLock {
                if id == mainLinkerId {
                    $0[id] = nil
                } else {
                    $0[id]?.removeAll(where: { $0 == id })
                }
            }
        }

        /// Frees the thread local storage reserved by the linker.
        public func freeTLS() throws {
            _tls.withLock {
                for range in $0 { 
                    threadLocalStorage?.free(range: range)
                }
            }
        }

        /// Searches for a library by its file name in `runtimePath` and parses it.
        ///
        /// - Parameters:
        ///     - library: The file name of the library (it can be an absolute path).
        ///     - features: A feature set passed to `parseWasm(bytes:features:)`.
        ///
        /// - Throws: `DynamicLinker.Error`, or a parsing error.
        /// - Returns: The parsed module, or `nil` when a module with the same path was already parsed by the linker.
        public func parse(library: String, features: WasmFeatureSet) throws -> Module? {
            var libraryPath: String?
            var fileHandle: Int32 = -1 

            if library.hasPrefix("/") {
                libraryPath = library
                fileHandle = open("\(library)", O_RDONLY)
            } else {
                for directoryPath in runtimePath {
                    let relativeFilePath = directoryPath + "/" + library
                    let filePath: String
                    if let executablePath, !relativeFilePath.hasPrefix("/") {
                        // Resolve runtime paths relative to the executable's path
                        let executableDirectory = executablePath.deletingLastComponent()
                        filePath = executableDirectory + "/" + relativeFilePath
                    } else {
                        filePath = relativeFilePath
                    }

                    fileHandle = open("\(filePath)", O_RDONLY)
                    if fileHandle != -1 {
                        libraryPath = filePath
                        break
                    }
                }
            }

            guard fileHandle != -1, var libraryPath else {
                throw Error.libraryNotFound(name: library, searchPath: runtimePath)
            }

            libraryPath = resolve(path: libraryPath)

            defer { close(fileHandle) }

            guard !parsedModulePaths.contains(where: { $0.value == libraryPath }) else { return nil } 

            let module = try parseWasm(fileHandle: fileHandle, features: features)
            parsedModulePaths[module.id] = libraryPath
            return module
        }

        private func runtimeSearchPath(for module: Module) -> [String]? {
            guard let dylinkSection = module.customSections.first(where: { $0.name == "dylink.0" }) else {
                return nil
            }
            var sectionBytes = Array(dylinkSection.bytes)
            for subsection in Self.parseDylink(bytes: &sectionBytes) {
                guard case .runtimePath(let path)  = subsection else {
                    continue
                }
                return path
            }
            return nil
        }

        private func parse(needed: inout [String], for module: Module, features: WasmFeatureSet) throws -> [Module] {
            guard let dylinkSection = module.customSections.first(where: { $0.name == "dylink.0" }) else {
                return []
            }

            var dylinkSectionBytes = Array(dylinkSection.bytes)
            let parsedDylinkSection = Self.parseDylink(bytes: &dylinkSectionBytes)

            var neededLibraries = [String]()
            for field in parsedDylinkSection {
                if case .needed(let entries) = field {
                    neededLibraries.append(contentsOf: entries)
                    break
                }
            }

            var modules = [Module]()
            for neededLibrary in neededLibraries {
                guard !needed.contains(neededLibrary) else { continue }
     
                let runtimePath = self.runtimePath
                if let runtimeSearchPath = runtimeSearchPath(for: module) {
                    self.runtimePath.insert(contentsOf: runtimeSearchPath, at: 0)
                }

                guard let parsedModule = try parse(library: neededLibrary, features: features) else { continue }
                needed.append(neededLibrary)

                self.runtimePath = runtimePath 

                guard parsedModule.customSections.contains(where: { $0.name == "dylink.0" }) else {
                    throw Error.missingDylinkSection(moduleName: neededLibrary)
                }

                modules.append(parsedModule)
                modules.append(contentsOf: try parse(needed: &needed, for: parsedModule, features: features))
            }
            return modules
        }

        /// Searches and returns all dependencies of the main module, and their own dependencies recursively.
        ///
        /// The needed libraries are searched in the `WASM_DYLINK_RUNTIME_PATH` directories of each module, or the `DynamicLinker.runtimePath` of the receiver.
        ///
        /// - Parameters:
        ///     - features: Set of features passed to `parseWasm(bytes:features:)`.
        ///
        /// - Throws: A `DynamicLinker.Error.libraryNotFound(name:runtimePath:)`, a `DynamicLinker.Error.missingDylinkSection(moduleName:)` or a parsing error.
        /// - Returns: All dependencies parsed. 
        public func parseAll(features: WasmFeatureSet = .all) throws -> [Module] {
            var needed = [String]()
            return try parse(needed: &needed, for: main, features: features)
        }

        /// Instantiates the main module with all its needed modules.
        ///
        /// If the main module is already instantiated, this function returns it and does nothing.
        ///
        /// - Returns: The instantiated main module.
        public func instantiate() throws -> Instance {
            if let mainInstance = loaded.first {
                return mainInstance
            } else {
                let neededModules = try parseAll(features: store.engine.configuration.features)
                return try instantiate(linking: neededModules)
            }
        }

        /// Instantiates the main module, with a list of linked modules.
        ///
        /// This function does not search for the dependencies of any module, it is the responsibility of the caller to pass them.
        /// If the main module is already instantiated, this function links the passed modules on top of the existing instances and returns the previously loaded main module instance.
        ///
        /// - Parameters:
        ///     - modules: Modules to link.
        ///
        /// - Returns: The main instance.
        public func instantiate(linking modules: [Module]) throws -> Instance {
            try _instantiate(linking: modules)
            return mainInstance!
        }

        /// Links and instantiates the given module.
        ///
        /// Also instantiates the main module if needed.
        ///
        /// - Parameters:
        ///     - module: Module to link.
        ///     - withDependencies: If `true`, libraries needed by the module will also be linked if they are not already.
        ///
        /// - Returns: The instantiated module.
        @discardableResult public func link(module: Module, withDependencies: Bool = true) throws -> Instance {
            let dependencies: [Module]
            if withDependencies {
                var needed = [String]()
                dependencies = try parse(needed: &needed, for: module, features: module.features)
            } else {
                dependencies = []
            }

            let instantiated = try _instantiate(linking: [module]+dependencies)
            return instantiated[0] 
        }

        /// Links and instantiates the given modules.
        ///
        /// Also instantiates the main module if needed.
        ///
        /// - Parameters:
        ///     - modules: Modules to link.
        ///     - withDependencies: If `true`, libraries needed by the modules will also be linked if they are not already.
        ///
        /// - Returns: The instantiated modules.
        @discardableResult public func link(modules: [Module], withDependencies: Bool = true) throws -> [Instance] {
            var linked = [Instance]()
            for module in modules {
                linked.append(try link(module: module, withDependencies: withDependencies))
            }
            return linked
        }

        @discardableResult private func _instantiate(linking modules: [Module]) throws -> [Instance] {
            if let (memory, storeAllocator) = imports.lookup(module: "env", name: "memory"), self.memory == nil {
                if case .memory(let internalMemory) = memory {
                    self.memory = Memory(handle: internalMemory, allocator: storeAllocator)
                }
            }

            var nowLoaded = [Instance]()

            let mainDylinkSection = main.customSections.first(where: { $0.name == "dylink.0" })?.bytes
            let parsedDylinkSection: [Dylink]?
            if let mainDylinkSection {
                var bytes = Array(mainDylinkSection)
                parsedDylinkSection = Self.parseDylink(bytes: &bytes)
            } else {
                parsedDylinkSection = nil
            }

            for subsection in parsedDylinkSection ?? [] {
                if case .runtimePath(let runtimePath) = subsection {
                    self.runtimePath = runtimePath
                    break
                }
            }

            // If a main module is already instantiated, we just link the modules next to it.
            // If not, also instantiate the main module.

            let loadingModules: [Module]
            let isLoadingMain: Bool
            if self.loadedModules.count == 0 {
                loadingModules = [main]+modules
                isLoadingMain = true
            } else {
                loadingModules = modules
                isLoadingMain = false
            }

            // dlopen / dlsym

            Self.registerLinkerImports(in: &imports, store: store) 

            // Compute the size needed for __indirect_function_table
            //
            // We use the table size reported by the dylink.0 section and
            // we add the number of GOT.func imports for which we will create slots ourselves (the linker)

            for module in loadingModules {
                for customSection in module.customSections {
                    guard customSection.name == "dylink.0" else {
                        continue
                    }
                    var bytes = Array(customSection.bytes)
                    let dylink = Self.parseDylink(bytes: &bytes)
                    for entry in dylink {
                        guard case .memInfo(_, _, var tableSize, let tableAlignment) = entry else {
                            continue
                        }

                        tableSize = Int32(alignUp(byteCount: UInt32(tableSize), alignment: UInt32(1) << UInt32(tableAlignment)))
                        totalTableSize += tableSize + Int32(module.imports.count(where: { $0.module == "GOT.func" }))

                        break
                    }
                }
            }
            
            // Resolve symbols:
            //
            // We find every module exports and re-export them through the env module.
            //
            // GOT.mem imports are resolved after all modules are initialized by adding
            // the exporter's  __memory_base to the imported global's pointer value.
            //
            // GOT.func imports are offsets in __indirect_function_table. We reserve slots
            // and assign them after all modules are initialized.
            //
            // For exception tags, we provide a stub because we cannot modify it later.
            // ExceptionHandling.swift resolves exported tags to their imported stub.

            var gotMemGlobals = [String:Global]()

            for (i, module) in ([main]+modules).enumerated() {

                guard let dylinkSection = module.customSections.first(where: { $0.name == "dylink.0" }) else {
                    continue
                }
                var sectionBytes = Array(dylinkSection.bytes)
                let parsedDylinkSection = Self.parseDylink(bytes: &sectionBytes)

                // Resolve GOT.func imports
                for (tableIndex, imported) in module.imports.filter({ $0.module == "GOT.func" }).enumerated() {
                    let gotFuncGlobal = try Global(store: store, type: .init(mutability: .variable, valueType: .i32), value: .i32(0))
                    imports.define(module: "GOT.func", name: imported.name, gotFuncGlobal)

                    resolutionHandlers.append({ [weak self] in
                        guard let self else {
                            return
                        }
                        
                        var moduleTableEnd: UInt32?
                        for subsection in parsedDylinkSection {
                            guard case .memInfo(memorySize: _, memoryAlignment: _, tableSize: let tableSize, tableAlignment: let tableAlignment) = subsection else {
                                continue
                            }
                            moduleTableEnd = alignUp(byteCount: UInt32(tableSize), alignment: UInt32(1) << UInt32(tableAlignment))
                            break
                        }

                        guard let moduleTableEnd else {
                            return
                        }

                        let exportedFunction = self.loaded.compactMap({ $0.exportedFunction(name: imported.name) }).first

                        let newTableIndex = tableBases[i]+moduleTableEnd+UInt32(tableIndex)
                        if Int(newTableIndex) >= Int(self.totalTableSize) {
                            return
                        }

                        try gotFuncGlobal.assign(.i32(newTableIndex))

                        if let exportedFunction {
                            indirectFunctionTable?[Int(newTableIndex)] = .function(exportedFunction.handle.bitPattern)
                        }
                    })
                }

                // Resolve weak imports
                var weakImports = [(name: String, type: ImportDescriptor)]()
                for subsection in parsedDylinkSection {
                    guard case .import(info: let importInfo) = subsection else {
                        continue
                    }
                    for imported in importInfo {
                        if (imported.flags & 1) != 0, let importedDescriptor = module.imports.first(where: { $0.name == imported.field })?.descriptor { // WASM_SYM_BINDING_WEAK = 1
                            weakImports.append((name: imported.field, type: importedDescriptor))
                        }
                    }
                    break
                }
                for weakImport in weakImports {
                    switch weakImport.type {
                    case .function(let typeIndex):
                        guard let type = module.functionType(at: typeIndex) else {
                            continue
                        }

                        let function = Function(store: store, type: type, body: { [weak self] _, args in
                            if let function = (self?.loaded ?? [])?.compactMap( { return $0.exportedFunction(name: weakImport.name)  } ).first {
                                return try function.invoke(args)
                            } else {
                                throw Error.undefinedSymbol(name: weakImport.name)
                            }
                        })
                        imports.define(module: "env", name: weakImport.name, function)
                    default:
                        continue
                    }
                }
            }

            // Re-export through the "env" module, including previously loaded modules
            for module in loadedModules+loadingModules { 
               for export in module.exports {
                    switch export.descriptor {
                    case .function(_):
                        guard let functionType = module.exportedFunctionType(named: export.name) else {
                            continue
                        }

                        // Resolve "env" function imports on demand
                        imports.define(module: "env", name: export.name, Function(store: store, type: functionType, body: { [weak self] caller, args in
                            if let function = (self?.loaded ?? [])?.compactMap( { return $0.exportedFunction(name: export.name)  } ).first {
                                return try function.invoke(args)
                            } else {
                                throw Error.undefinedSymbol(name: export.name)
                            }
                        }))

                     default:
                        switch export.descriptor {
                        case .table(_):
                            // TODO: Unimplemented
                            break
                        case .memory(_):
                            // TODO: Unimplemented
                            break
                        case .global(let index):
                            let globalsImports = module.imports.filter({
                                if case .global(_) = $0.descriptor {
                                    return true
                                } else {
                                    return false
                                }
                            })

                            let global = module.globals[Int(index)-globalsImports.count]
                            let gotMemGlobal = try gotMemGlobals[export.name] ?? Global(store: store, type: GlobalType(mutability: .variable, valueType: global.type.valueType), value: .i32(0))
                            imports.define(module: "GOT.mem", name: export.name, gotMemGlobal)
                            gotMemGlobals[export.name] = gotMemGlobal
                        case .tag(let index):
                            // Dynamically loaded modules can export tags to the main module.
                            // Because the main module is loaded first, we provide a stub tag and register it.
                            // ExceptionHandling.swift converts a thrown exported tag into the stub so it can be caught from the main.

                            let tagType = try module.types.functionType(at: module.tags[Int(index)].type)
                            let tag = exceptionTags[export.name] ?? Tag(store: store, type: tagType)
                            imports.define(module: "env", name: export.name, tag)

                            exceptionTags[export.name] = tag
                        default:
                            fatalError("Unhandled export descriptor: \(export.descriptor)")
                        }

                        // Resolve GOT.mem imports:
                        // Import the global, and add the exporter's __memory_base
                        resolutionHandlers.append({ [weak self] in
                            guard let self else { return }
                            guard self.loadedModules.contains(where: { $0.imports.contains(where: { $0.name == export.name && $0.module == "GOT.mem" }) }) else {
                                return
                            }
                            for (i, instance) in self.loaded.enumerated() {
                                if case .global(let global) = instance.export(export.name), case .global(let gotMemGlobal) = gotMemGlobals[export.name]?.externalValue {
                                    let exporterMemoryBase = self.memoryBases[i] 
                                    try gotMemGlobal.assign(.i32(exporterMemoryBase+global.value.i32))
                                }
                            }
                        })
                    }
                }
            } 

            // Imports needed for executables linked with -pie:
            //
            // - __indirect_function_table: We create it with the needed size
            // - __stack_pointer, __stack_high, __stack_low: We reserve 64kib at the very begining for the stack
            // - __heap_base, __heap_end: Goes from the end of the main's required memory up to a maximum of 16MiB further
            // - __memory_base: Main module starts at 0
            // - __table_base: Main module starts at 1

            let mainInstance: Instance
            var exportedHeapEnd: UInt32?
            if isLoadingMain {
                var mainTableSize: UInt32 = 0
                for subsection in parsedDylinkSection ?? [] {
                    guard case .memInfo(memorySize: _, memoryAlignment: _, tableSize: let tableSize, tableAlignment: let tableAlignment) = subsection else {
                        continue
                    }
                    mainTableSize = alignUp(byteCount: UInt32(tableSize), alignment: UInt32(1) << UInt32(tableAlignment))
                    break
                }

                if !main.exports.contains(where: { $0.name == "__indirect_function_table" }) {
                    indirectFunctionTable = try Table(store: store, type: .init(elementType: .funcRef, limits: .init(min: UInt64(totalTableSize))))
                    if mainTableSize < totalTableSize {
                        _ = try indirectFunctionTable!.handle.withValue {
                            try $0.grow(by: UInt64(UInt32(totalTableSize) - mainTableSize), value: .function(nil), resourceLimiter: DefaultResourceLimiter())
                        }
                    }
                    imports.define(module: "env", name: "__indirect_function_table", indirectFunctionTable!)
                }

                if !main.exports.contains(where: { $0.name == "__stack_pointer" }) {
                    let stackPointer: UInt32 = 65536
                    let stackHigh: UInt32 = 65536
                    let stackLow: UInt32 = 0

                    imports.define(module: "env", name: "__stack_pointer",  try Global(store: store, type: .init(mutability: .variable, valueType: .i32), value: .i32(stackPointer)))
                    imports.define(module: "env", name: "__stack_high", try Global(store: store, type: .init(mutability: .constant, valueType: .i32), value: .i32(stackHigh)))
                    imports.define(module: "env", name: "__stack_low", try Global(store: store, type: .init(mutability: .constant, valueType: .i32), value: .i32(stackLow)))

                    imports.define(module: "GOT.mem", name: "__stack_pointer",  try Global(store: store, type: .init(mutability: .variable, valueType: .i32), value: .i32(stackPointer)))
                    imports.define(module: "GOT.mem", name: "__stack_high", try Global(store: store, type: .init(mutability: .variable, valueType: .i32), value: .i32(stackHigh)))
                    imports.define(module: "GOT.mem", name: "__stack_low", try Global(store: store, type: .init(mutability: .variable, valueType: .i32), value: .i32(stackLow)))
                }

                if !main.exports.contains(where: { $0.name == "__heap_base" }) {
                    for subsection in parsedDylinkSection ?? [] {
                        guard case .memInfo(memorySize: let memorySize, memoryAlignment: let memoryAlignment, tableSize: _, tableAlignment: _) = subsection else {
                            continue
                        }
                        let heapBase = alignUp(byteCount: UInt32(memorySize), alignment: UInt32(1) << UInt32(memoryAlignment))
                        var heapEnd = heapBase + alignUp(byteCount: UInt32(16777216), alignment: UInt32(1) << UInt32(memoryAlignment))
                        if let max = memory?.type.max, heapEnd > max {
                            heapEnd = UInt32(max)
                        }

                        imports.define(module: "env", name: "__heap_base", try Global(store: store, type: .init(mutability: .constant, valueType: .i32), value: .i32(heapBase)))
                        imports.define(module: "env", name: "__heap_end", try Global(store: store, type: .init(mutability: .constant, valueType: .i32), value: .i32(heapEnd)))
                        imports.define(module: "GOT.mem", name: "__heap_base", try Global(store: store, type: .init(mutability: .variable, valueType: .i32), value: .i32(heapBase)))
                        imports.define(module: "GOT.mem", name: "__heap_end", try Global(store: store, type: .init(mutability: .variable, valueType: .i32), value: .i32(heapEnd)))
                        exportedHeapEnd = heapEnd

                        break
                    }
                }

                if !main.exports.contains(where: { $0.name == "__memory_base" }) {
                    let memoryBase = try Global(store: store, type: .init(mutability: .constant, valueType: .i32), value: .i32(0))
                    imports.define(module: "env", name: "__memory_base", memoryBase)
                }

                if !main.exports.contains(where: { $0.name == "__table_base" }) {
                    let tableBase = try Global(store: store, type: .init(mutability: .constant, valueType: .i32), value: .i32(1))
                    imports.define(module: "env", name: "__table_base", tableBase)
                }

                // Load main module

                mainInstance = try main.instantiate(store: store, imports: imports)
                mainInstance.handle.withValue {
                    $0.dynamicLinker = WeakBox(linker: self)
                }

                self.mainInstance = mainInstance
                self.loaded.append(mainInstance)
                self.loadedInstances.append((handle: mainInstance.handle, filePath: nil))
                nowLoaded.append(mainInstance)
                Self.instances.withLock {
                    $0[InstanceBox(handle: mainInstance.handle)] = id
                }

                // Register exported memory
            
                if case .memory(let memory) = mainInstance.export("memory") {
                    self.memory = memory
                }

                // Grow table if needed

                if case .table(let table) = mainInstance.export("__indirect_function_table") {
                    indirectFunctionTable = table
                    if mainTableSize < totalTableSize {
                        _ = try indirectFunctionTable?.handle.withValue {
                            try $0.grow(by: UInt64(UInt32(totalTableSize) - mainTableSize), value: .function(nil), resourceLimiter: DefaultResourceLimiter())
                        }
                    }
                }
            } else {
                mainInstance = loaded[0]
            }

            // Assign the static memory region of every module:
            //
            // The main module owns the initial heap region, which goes after its static memory.
            //
            // We use __heap_end or __wasm_first_page_end to determine the end of the main module's memory,
            // and add the memorysize value provided by each libraries dylink.0 mem-info to it.

            if isLoadingMain {
                if case .global(let exportedMemoryBase) = mainInstance.export("__memory_base") {
                    memoryBase = exportedMemoryBase.value.i32
                }
                if case .global(let heapEnd) = mainInstance.export("__heap_end") {
                    memoryBase += heapEnd.value.i32
                } else if case .global(let firstPageEnd) = mainInstance.export("__wasm_first_page_end") {
                    memoryBase += firstPageEnd.value.i32 // TODO: explain
                } else if let exportedHeapEnd {
                    memoryBase += exportedHeapEnd
                }
            }

            // Assign a region for thread local storage:
            //
            // This is tricky. Each module exports its own __tls_base and __wasm_init_tls.
            //
            // WASI libc manage this only for its own tls if dynamically linked, or for the module it was statically
            // linked to. It dynamically allocates the space using malloc, but we cannot do this as the host if malloc and free
            // are not exported so we shouldn't rely on it.
            //
            // So, we let the module exporting wasi_thread_start manage its tls itself and for other modules, we reserve a space
            // statically. I thought maybe we could multiply the tls size of all modules by the maximum number of threads we want
            // to run concurrently. But that will loose all meaning when implementing dlopen. So instead we just reserve a size big enough.
            //
            // TODO: Try to stay in the memory's limits as much as possible 

            if isLoadingMain, parsedDylinkSection != nil {
                tlsBegin = memoryBase
                memoryBase += tlsMaxSize
                threadLocalStorage = ThreadLocalStorage(start: Int(tlsBegin), count: Int(tlsMaxSize))
            }
     
            // Assign the table base of every module:
            //
            // We created earlier an __indirect_function_table adding the sizes of every module's table.
            // Each module's __table_base corresponds to the last module's reported table size plus
            // the number of GOT.func imports for which we fill slots ourselves 

            if isLoadingMain {
                if case .global(let exportedTableBase) = mainInstance.export("__table_base") {
                    tableBase = exportedTableBase.value.i32
                }
     
                for subsection in parsedDylinkSection ?? [] {
                    guard case .memInfo(memorySize: _, memoryAlignment: _, tableSize: let tableSize, tableAlignment: let tableAlignment) = subsection else {
                        continue
                    }
                    let alignedMainTableSize = alignUp(
                        byteCount: UInt32(tableSize),
                        alignment: UInt32(1) << UInt32(tableAlignment)
                    )
                    tableBase += alignedMainTableSize + UInt32(main.imports.count(where: { $0.module == "GOT.func" }))
                    break
                }
            }

            if let indirectFunctionTable, indirectFunctionTable.handle.elementCount < Int(totalTableSize) {
                _ = try indirectFunctionTable.handle.withValue {
                    try $0.grow(by: UInt64(Int(totalTableSize)-indirectFunctionTable.handle.elementCount), value: .function(nil), resourceLimiter: DefaultResourceLimiter())
                }
            }

            // Grow memory if needed

            if let memory, memory.byteCount < Int(memoryBase) {
                let additionalBytes = Int(memoryBase)-memory.byteCount
                let additionalPages = Int((Double(additionalBytes) / Double(65536)).rounded(.up))
                _ = try memory.handle.withValue {
                    try $0.grow(by: additionalPages, resourceLimiter: DefaultResourceLimiter())
                }
            }

            // Export missing imported symbols from previously loaded modules

            for imported in modules.flatMap({ $0.imports }) {
                guard imported.module == "env" && imports.lookup(module: imported.module, name: imported.name) == nil else {
                    continue
                }
                for loadedInstance in loaded {
                    if let export = loadedInstance.export(imported.name) {
                        imports.define(module: "env", name: imported.name, export.externalValue)
                        break
                    }
                }
            }

            // Load dependencies

            for module in modules {
                var moduleMemorySize: UInt32 = 0
                var moduleMemoryAlignment: UInt32 = 1
                var moduleTableSize: UInt32 = 0
                var moduleTableAlignment: UInt32 = 1
                var moduleLocalImports = imports 
                if let bytes = module.customSections.first(where: { $0.name == "dylink.0" })?.bytes {
                    var bytesArray = Array(bytes)
                    for subsection in Self.parseDylink(bytes: &bytesArray) {
                        if case .memInfo(memorySize: let memorySize, memoryAlignment: let memoryAlignment, tableSize: let tableSize, tableAlignment: let tableAlignment) = subsection {
                            moduleMemorySize = UInt32(bitPattern: memorySize)
                            moduleTableSize = UInt32(bitPattern: tableSize)
                            // dylink.0 encodes the alignment as log2(bytes).
                            precondition(memoryAlignment >= 0 && memoryAlignment < 32)
                            precondition(tableAlignment >= 0 && tableAlignment < 32)
                            moduleMemoryAlignment = UInt32(1) << UInt32(memoryAlignment)
                            moduleTableAlignment = UInt32(1) << UInt32(tableAlignment)
                            break
                        }
                    }
                } else {
                    throw Error.missingDylinkSection(moduleName: parsedModulePaths[module.id]?.lastComponent ?? "<module>")
                }
                moduleTableSize = alignUp(byteCount: moduleTableSize, alignment: moduleTableAlignment)
                    + UInt32(module.imports.count(where: { $0.module == "GOT.func" }))

                // Compute __memory_base for modules linked at runtime
                if !isLoadingMain {
                    memoryBase -= moduleMemorySize
                }

                memoryBase = alignUp(byteCount: memoryBase, alignment: moduleMemoryAlignment)
                memoryBase -= 1 // FIXME:

                // __stack_pointer
                if let stackPointerGlobal = mainInstance.export("__stack_pointer") {
                    moduleLocalImports.define(module: "env", name: "__stack_pointer", stackPointerGlobal)
                }
     
                // __table_base
                let tableBaseGlobal = try Global(store: store, type: .init(mutability: .constant, valueType: .i32), value: .i32(tableBase))
                moduleLocalImports.define(module: "env", name: "__table_base", tableBaseGlobal)

                // __memory_base
                let memoryBaseGlobal = try Global(store: store, type: .init(mutability: .constant, valueType: .i32), value: .i32(memoryBase))
                moduleLocalImports.define(module: "env", name: "__memory_base", memoryBaseGlobal)

                // __indirect_function_table
                if let indirectFunctionTable {
                    moduleLocalImports.define(module: "env", name: "__indirect_function_table", indirectFunctionTable)
                }

                // Grow memory if needed
                if let memory, memory.byteCount < (Int(memoryBase) + Int(moduleMemorySize)) {
                    let additionalBytes = (Int(memoryBase) + Int(moduleMemorySize))-memory.byteCount
                    let additionalPages = Int((Double(additionalBytes) / Double(65536)).rounded(.up))
                    _ = try memory.handle.withValue {
                        try $0.grow(by: additionalPages, resourceLimiter: DefaultResourceLimiter())
                    }
                }

                // Instantiate
                let instance = try module.instantiate(store: store, imports: moduleLocalImports)
                instance.handle.withValue {
                    $0.dynamicLinker = WeakBox(linker: self)
                }
                memoryBases.append(memoryBase)
                tableBases.append(tableBase)
                loaded.append(instance)
                loadedInstances.append((handle: instance.handle, filePath: parsedModulePaths[module.id]))
                nowLoaded.append(instance)
                Self.instances.withLock {
                    $0[InstanceBox(handle: instance.handle)] = id
                }

                // Compute next __memory_base for modules linked at startup
                if isLoadingMain {
                    let (nextMemoryBase, memoryOverflow) = memoryBase.addingReportingOverflow(moduleMemorySize)
                    precondition(!memoryOverflow)
                    memoryBase = nextMemoryBase
                }

                // Compute next __table_base
                let (nextTableBase, tableOverflow) = tableBase.addingReportingOverflow(moduleTableSize)
                precondition(!tableOverflow)
                tableBase = nextTableBase
            }
            loadedModules.append(contentsOf: loadingModules)
            if isLoadingMain {
                startupLoadedModules.append(contentsOf: loadingModules)
            } else {
                runtimeLoadedModules.append(contentsOf: loadingModules)
            }

            // Imports resolutions

            while let handler = resolutionHandlers.popLast() {
                try handler()
            }

            // Thread local storage

            if let threadLocalStorage, tid != 0 {
                for loadedModule in nowLoaded {
                    guard loadedModule.export("wasi_thread_start") == nil else { continue /* manages its own tls */ }
                    guard case .global(let tlsSize) = loadedModule.export("__tls_size") else { continue }
                    if tlsSize.value.i32 > 0 {
                        try _tls.withLock { _tls in
                            let tlsBase = try threadLocalStorage.reserve(size: tlsSize.value.i32)
                            _tls.append(tlsBase)
                            if let initTls = loadedModule.exportedFunction(name: "__wasm_init_tls") {
                                try initTls.invoke([.i32(UInt32(tlsBase.startIndex)+tlsBegin)])
                            }
                        }
                    }
                }
            }

            // Data relocations

            if tid == 0 {
                for loadedModule in nowLoaded {
                    if let applyRelocs = loadedModule.exportedFunction(name: "__wasm_apply_data_relocs") {
                        try applyRelocs.invoke()
                    }
                }
            }

            // Initialize all libraries

            if tid == 0 {
                for loadedModule in nowLoaded {
                    if let initialize = loadedModule.exportedFunction(name: "_initialize") {
                        try initialize.invoke()
                    }
                }
            }

            // Modules loaded at runtime will have their memory bases start from the end of the memory
            
            if let memory, isLoadingMain {
                memoryBase = UInt32(((Int(memory.type.max ?? 65536) * 65536))-1)
            }

            return nowLoaded
        }

        // MARK: - Dlopen / Dlsym

        /// Host import implementation of `dlopen` for loading libraries at runtime.
        ///
        /// ## Expected Parameters
        ///
        /// - `path` *i32*: Address of the library's path as a string.
        /// - `path_len` *i32*: Length of the path string.
        /// - `flags` *i32*: Dlopen flags. Ignored for now.
        /// - `error_buf` *i32*: Address of a string where an error message can be written.
        /// - `error_buf_len` *i32*: Maximum length of the error string.
        /// - `ld_library_path` *i32*: Address of a colon separated list of directory paths used to search the library if it does not have a slash.
        /// - `ld_library_path_len` *i32*: Length of the library path string.
        /// - `handle` *i32*: Address of the library handle written by this function to use with `dlsym`.
        ///
        /// ## Return Value
        ///
        /// Returns `0` on success and an error code otherwise.
        public static func dlopen(caller: borrowing Caller, params: [Value]) throws -> [Value] {
            linkers.withLock { linkers in
                guard let mainLinkerId = caller.instance?.dynamicLinker?.mainLinkerId, let mainLinker = linkers[mainLinkerId]?() else { return [] }
                guard let memory = caller.instance?.memory else { return [] }

                // path
                let pathPtr = params[0].i32
                let pathLen = params[1].i32
                let path: String? = (pathPtr == 0 ? nil : memory.withUnsafeBufferPointer(offset: UInt(pathPtr), count: Int(pathLen)) {
                    String(decoding: $0.split(separator: 0)[0], as: UTF8.self)
                })
                guard let path else {
                    return [.i32(1)] // handle of the main module
                }

                // TODO: flags
                //let flags = params[2].i32

                // error buf
                let errBufPtr = params[3].i32
                let errBufLen = params[4].i32
                
                // ld library path
                let ldLibraryPathPtr = params[5].i32
                let ldLibraryPathLen = params[6].i32
                let ldLibraryPath = (ldLibraryPathPtr == 0 ? nil : memory.withUnsafeBufferPointer(offset: UInt(ldLibraryPathPtr), count: Int(ldLibraryPathLen)) {
                    String(decoding: $0.split(separator: 0)[0], as: UTF8.self)
                })?.split(separator: ":").map({ String($0) }) ?? []

                // handle
                let handlePtr = params[7].i32

                // Find library
                var mergedLibraryPath = [String]()
                for path in ldLibraryPath+mainLinker.runtimePath+mainLinker.mainModuleRuntimePaths {
                    if !mergedLibraryPath.contains(path) {
                        mergedLibraryPath.append(path)
                    }
                }
                let libraryFilePath: String
                var fileHandle: Int32 = -1
                if path.hasPrefix("/") {
                    libraryFilePath = path
                    fileHandle = open("\(path)", O_RDONLY)
                } else {
                    var _libraryFilePath: String?
                    for runtimePath in mergedLibraryPath {
                        let filePath: String
                        // Resolve runtime path relative to the executable's path
                        if let executablePath = mainLinker.executablePath, !runtimePath.hasPrefix("/") {
                            let executableDir = executablePath.deletingLastComponent()
                            filePath = executableDir + "/" + runtimePath + "/" + path
                        } else {
                            filePath = runtimePath + "/" + path
                        }
                        fileHandle = open("\(filePath)", O_RDONLY)
                        if fileHandle != -1 {
                            _libraryFilePath = filePath
                            break
                        }
                    }
                    if let _libraryFilePath {
                        libraryFilePath = _libraryFilePath
                    } else {
                        var errorString = "\(path): library not found.\nSearched in: \(mergedLibraryPath.description)"
                        memory.withUnsafeMutableBufferPointer(offset: UInt(errBufPtr), count: Int(errBufLen)) { buffer in
                            errorString.withUTF8 { error in
                                buffer.copyBytes(from: error.prefix(Int(errBufLen)))
                            }
                        }
                        return [.i32(44)] // __WASI_ERRNO_NOENT
                    }
                }

                // Return early if module was already loaded
                let resolvedPath = resolve(path: libraryFilePath)
                let instanceHandle = mainLinker.loadedInstances.first(where: { $0.filePath == resolvedPath })?.handle
                if let instanceHandle, let moduleIndex = mainLinker.loaded.firstIndex(where: { $0.handle == instanceHandle }) {
                    memory.withUnsafeMutableBufferPointer(offset: UInt(handlePtr), count: 4) { buffer in
                        buffer.storeBytes(of: UInt32(moduleIndex+1), as: UInt32.self)
                    }
                    return [.i32(0)]
                }

                // Load in all threads
                let subLinkers = Self.subLinkers.withLock { subLinkers in
                    subLinkers[mainLinkerId]?.compactMap({ linkers[$0]?() }) ?? []
                }
                for linker in [mainLinker]+subLinkers { 
                    do {
                        let features = caller.instance?.handle.features ?? .all
                        let module = try parseWasm(fileHandle: fileHandle, features: features) 
                        linker.parsedModulePaths[module.id] = resolvedPath

                        let originalSearchPath = linker.runtimePath
                        linker.runtimePath = Array(mergedLibraryPath)
                        defer { linker.runtimePath = originalSearchPath }

                        let linkedInstance = try linker.link(module: module)
                        let handle = (linker.loaded.firstIndex(where: { $0.handle == linkedInstance.handle }) ?? 0)+1 // 0 = invalid
                        memory.withUnsafeMutableBufferPointer(offset: UInt(handlePtr), count: 4) { buffer in
                            buffer.storeBytes(of: UInt32(handle), as: UInt32.self)
                        }
                    } catch {
                        // Write error

                        var errorString: String
                        let errorCode: UInt32
                        
                        switch error as? Error {
                        case .libraryNotFound(name: let name, searchPath: let searchPath):
                            errorString = "\(path): dependency \(name) not found.\nSearched in: \(searchPath.description)"
                            errorCode = 44 // __WASI_ERRNO_NOENT
                        case .undefinedSymbol(name: let symbol):
                            errorString = "\(path): undefined symbol: \(symbol)"
                            errorCode = 28 // __WASI_ERRNO_INVAL
                        case .missingDylinkSection(moduleName: let module):
                           errorString = "\(path): module '\(module)' does not have a dylink.0 section"
                           errorCode = 45 // __WASI_ERRNO_NOEXEC
                        case .tlsOutOfSpace:
                            errorString = "\(path): out of space for thread local storage"
                            errorCode = 48 // __WASI_ERRNO_NOMEM
                        default:
                            errorString = "\(path): \(error)"
                            errorCode = 28 // __WASI_ERRNO_INVAL
                        }
                        memory.withUnsafeMutableBufferPointer(offset: UInt(errBufPtr), count: Int(errBufLen)) { buffer in
                            errorString.withUTF8 { error in
                                buffer.copyBytes(from: error.prefix(Int(errBufLen)))
                            }
                        }
                        return [.i32(errorCode)]
                    }
                }
                return [.i32(0)]
            }
        }

        /// Host import implementation of `dlsym` for retrieving exported symbols from a dynamically loaded library.
        ///
        /// ## Supported Exports
        ///
        /// If the symbol is a function, its index in `__indirect_function_table` is given. If it's not registered in the table, this function will try to grow the table and register the function.
        ///
        /// If the symbol is a global, its value as *i32* is given.
        ///
        /// Tags, tables and memories are not supported and retrieving them will result in an error.
        ///
        /// ## Expected Parameters
        ///
        /// - `handle` (i32): Library handle given by `dlsym`.
        /// - `symbol` (i32): Address of the name of the symbol as a string.
        /// - `symbol_len` (i32): Length of the symbol string.
        /// - `error_buf` *i32*: Address of a string where an error message can be written.
        /// - `error_buf_len` *i32*: Maximum length of the error string.
        /// - `retptr` *i32*: The address where the value of the symbol is written.
        ///
        /// ## Return Value
        ///
        /// Returns `0` on success and an error code otherwise.
        public static func dlsym(caller: borrowing Caller, params: [Value]) throws -> [Value] {
            try linkers.withLock { linkers in
                guard let mainLinkerId = caller.instance?.dynamicLinker?.mainLinkerId, let mainLinker = linkers[mainLinkerId]?() else { return [.i32(0)] }
                guard let memory = caller.instance?.memory else { return [.i32(0)] }

                // handle
                let handle = params[0].i32
                 
                // symbol
                let symbolPtr = params[1].i32
                let symbolLen = params[2].i32
                let symbol = memory.withUnsafeBufferPointer(offset: UInt(symbolPtr), count: Int(symbolLen)) { // TODO: Check if not null first
                    String(decoding: $0.split(separator: 0)[0], as: UTF8.self)
                }
                
                // errBuf
                let errBufPtr = params[3].i32
                let errBufLen = params[4].i32
                var errorString: String

                // retptr
                let retptr = params[5].i32

                // Get instance
                let instance = mainLinker.loaded[Int(handle)-1] // TODO: Validate index first

                // Find symbol
                switch instance.export(symbol) {
                case .function(let function):
                    if let indirectFunctionTable = mainLinker.indirectFunctionTable {
                        // Find index of function in table
                        for i in (0..<indirectFunctionTable.handle.elementCount) {
                            if case .function(let tableFunctionAddress)  = indirectFunctionTable[i] {
                                if tableFunctionAddress == function.handle.bitPattern {
                                    _ = memory.withUnsafeMutableBufferPointer(offset: UInt(retptr), count: 4) {
                                        $0.bindMemory(to: UInt32.self).initialize(from: [UInt32(i)])
                                    }
                                    return [.i32(0)]
                                }
                            }
                        }

                        // Not found, add it
                        let newIndex = mainLinker.tableBase
                        let subLinkers = Self.subLinkers.withLock {
                            $0[mainLinkerId]?.compactMap({ id in
                                Self.linkers.withLock {
                                    $0[id]?()
                                }
                            }) ?? []
                        }
                        for linker in [mainLinker]+subLinkers {
                            linker.tableBase += 1
                            linker.totalTableSize += 1
                            _ = try linker.indirectFunctionTable?.handle.withValue {
                                try $0.grow(by: 1, value: .function(nil), resourceLimiter: DefaultResourceLimiter())
                            }
                            linker.indirectFunctionTable?[Int(newIndex)] = .function(function.handle.bitPattern)
                        }
                        _ = memory.withUnsafeMutableBufferPointer(offset: UInt(retptr), count: 4) {
                            $0.bindMemory(to: UInt32.self).initialize(from: [newIndex])
                        }
                        return [.i32(0)]
                    } else {
                         errorString = "\(symbol): main module does not import nor export '__indirect_function_table'"
                    }
                case .global(let global):
                    _ = memory.withUnsafeMutableBufferPointer(offset: UInt(retptr), count: 4) {
                        $0.bindMemory(to: UInt32.self).initialize(from: [global.value.i32])
                    }
                    return [.i32(0)]
                
                // TODO: We should be able to expose this types as opaque handles usable with clang wasm apis.
                //       I just don't know how they are represented.
                case .table(_):
                    errorString = "\(symbol): unsupported symbol type: table"
                case .memory(_):
                    errorString = "\(symbol): unsupported symbol type: memory"
                case .tag(_):
                    errorString = "\(symbol): unsupported symbol type: tag"
                default:
                    errorString = "\(symbol): undefined symbol"
                }

                memory.withUnsafeMutableBufferPointer(offset: UInt(errBufPtr), count: Int(errBufLen)) { buffer in
                    errorString.withUTF8 { error in
                        buffer.copyBytes(from: error.prefix(Int(errBufLen)))
                    }
                }

                return [.i32(28)] // __WASI_ERRNO_INVAL
            }
        }

        /// Registers the `dlopen` and `dlsym` host imports.
        ///
        /// - Parameters:
        ///     - imports: The imports to mutate.
        ///     - module: The module name of the imports. Defaults to *wasmkit*.
        ///     - store: The `Store` to allocate the instances in. 
        public static func registerLinkerImports(in imports: inout Imports, module: String = "wasmkit", store: Store) {
            let dlopenFunctionType = FunctionType(parameters: [.i32, .i32, .i32, .i32, .i32, .i32, .i32, .i32], results: [.i32])
            imports.define(module: module, name: "dlopen", Function(store: store, type: dlopenFunctionType, body: Self.dlopen(caller:params:)))

            let dlsymFunctionType = FunctionType(parameters: [.i32, .i32, .i32, .i32, .i32, .i32], results: [.i32])
            imports.define(module: module, name: "dlsym", Function(store: store, type: dlsymFunctionType, body: Self.dlsym(caller:params:)))
        }

        // MARK: - Weak box

        internal class WeakBox: @unchecked Sendable {
            weak var linker: DynamicLinker?
            init(linker: DynamicLinker) { self.linker = linker }
            func callAsFunction() -> DynamicLinker? { linker }
        }

        internal class InstanceBox: @unchecked Sendable, Hashable, Equatable {
            let handle: InternalInstance
            init(handle: InternalInstance) { self.handle = handle }
            func hash(into hasher: inout Hasher) {
                hasher.combine(handle)
            }
            static func == (_ rhs: InstanceBox, _ lhs: InstanceBox) -> Bool {
                rhs.handle == lhs.handle
            }
        }

        // MARK: - Instance

        nonisolated(unsafe) internal static var linkers = PlatformMutex([Identifier:WeakBox]())

        nonisolated(unsafe) internal static var instances = PlatformMutex([InstanceBox:Identifier]())

        nonisolated(unsafe) internal static var subLinkers = PlatformMutex([Identifier:[Identifier]]())

        // MARK: - Thread local storage

        /// Thread local storage registry for modules that have their TLS managed by the linker.
        ///
        /// The module that exports `wasi_thread_start` manages its own TLS with malloc.
        /// For other modules, it is the linker that manages it and calls `__wasm_init_tls`.
        public final class ThreadLocalStorage: Sendable {

            nonisolated(unsafe) private var region: PlatformMutex<UnsafeRawBufferPointer>

            nonisolated(unsafe) private var free: PlatformMutex<[UnsafeRawBufferPointer.SubSequence]>

            /// Initializes the thread local storage.
            ///
            /// - Parameters:
            ///     - start: First index in memory.
            ///     - count: Number of reserved bytes.
            public init(start: Int, count: Int) {
                self.region = PlatformMutex(UnsafeRawBufferPointer(start: .init(bitPattern: start), count: count))
                free = PlatformMutex(self.region.withLock { region in
                    [region[0..<region.count]] 
                })
            }

            /// Reserves a amount of bytes for a new thread's local storage of a module.
            ///
            /// - Parameters:
            ///     - size: The amount of bytes to reserve.
            ///
            /// - Throws: `DynamicLinker.Error.tlsOutOfSpace` when no contiguous free space is available.
            /// - Returns: A slice of the `region` buffer.
            public func reserve(size: UInt32) throws -> UnsafeRawBufferPointer.SubSequence {
                try free.withLock { free in
                    assert(size > 0, "Tried to reserve 0 bytes in tls")
                    var reserved: UnsafeRawBufferPointer.SubSequence?
                    var newFree = [UnsafeRawBufferPointer.SubSequence]()
                    for freeRange in free {
                        if reserved == nil, Int(size) <= freeRange.count {
                            reserved = freeRange[freeRange.startIndex..<freeRange.startIndex+Int(size)]
                            let remaining = freeRange[freeRange.startIndex+Int(size)..<freeRange.startIndex+freeRange.count]
                            if remaining.count > 0 {
                                newFree.append(remaining)
                            }
                        } else {
                            newFree.append(freeRange)
                        }
                    }

                    if let reserved {
                        free = newFree
                        return reserved
                    } else {
                        throw Error.tlsOutOfSpace
                    }
                }
            }

            /// Frees the passed range of memory for later use.
            ///
            /// This function must be called when a thread exits, for all the modules.
            ///
            /// - Parameters:
            ///     - range: Range of memory to free.
            public func free(range: borrowing UnsafeRawBufferPointer.SubSequence) {
                let rangeBounds = Range(uncheckedBounds: (lower: range.startIndex, upper: range.startIndex))

                free.withLock { free in
                    let buffer = UnsafeRawBufferPointer(region.withLock { $0 })
                    let range = UnsafeRawBufferPointer.SubSequence(base: buffer, bounds: rangeBounds)

                    let sorted = (free + [range]).sorted { $0.startIndex < $1.startIndex }
                    var joinedRanges = [UnsafeRawBufferPointer.SubSequence]()

                    for current in sorted {
                        if let last = joinedRanges.last, current.startIndex == last.endIndex - 1 {
                            joinedRanges.removeLast()
                            joinedRanges.append(buffer[last.startIndex...current.endIndex])
                        } else {
                            joinedRanges.append(current)
                        }
                    }

                    free = joinedRanges
                }
            }
        }

        // MARK: - Info

        /// Creates a new dynamic linker object from the given information, and instantiates its modules.
        ///
        /// This function is used to copy a dynamic linker when creating a new thread.
        ///
        /// - Parameters:
        ///     - info: The `Info` value created from the copied linker.
        ///     - tid: Thread ID owning the new linker.
        ///     - store: The `Store` to allocate the instances in.
        ///     - imports: Imports used for instantiation.
        ///
        /// - Returns: A new linker and the main instance.
        public static func copying(with info: Info, tid: Int, store: Store, imports: Imports) throws -> (linker: DynamicLinker, mainInstance: Instance) {
            let linker = Self(
                main: info.main,
                executablePath: info.executablePath,
                runtimePath: info.runtimePath,
                store: store,
                imports: imports
            )
            linker.threadLocalStorage = info.threadLocalStorage
            linker.tid = tid
            linker.mainLinkerId = info.mainLinkerId

            Self.subLinkers.withLock {
                $0[info.mainLinkerId] = ($0[info.mainLinkerId] ?? [])+[linker.id]
            }
            
            let mainInstance = try linker.instantiate(linking: info.startupLinkedModules)
            _ = try linker.instantiate(linking: info.runtimeLinkedModules)
            return (linker: linker, mainInstance: mainInstance)
        }

        /// A sendable type holding information about a dynamic linker to copy it when creating a new thread.
        public struct Info: Sendable {

            /// The main module.
            public let main: Module

            /// Executable path.
            public let executablePath: String?

            /// The library search path.
            public let runtimePath: [String]

            /// The thread local storage information.
            public let threadLocalStorage: DynamicLinker.ThreadLocalStorage?

            /// Dependencies linked at startup.
            public let startupLinkedModules: [Module]

            /// Dependencies linked at runtime.
            public let runtimeLinkedModules: [Module]

            /// The id of the copied linker.
            public let id: Identifier

            /// The id of the main linker.
            public let mainLinkerId: Identifier

            /// Initializes the type.
            ///
            /// - Parameters:
            ///     - dynamicLinker: The dynamic linker to copy.
            public init?(_ dynamicLinker: DynamicLinker?) {
                guard let dynamicLinker else {
                    return nil
                }
                main = dynamicLinker.main
                executablePath = dynamicLinker.executablePath
                runtimePath = dynamicLinker.runtimePath
                threadLocalStorage = dynamicLinker.threadLocalStorage
                id = dynamicLinker.id
                mainLinkerId = dynamicLinker.mainLinkerId ?? dynamicLinker.id
                runtimeLinkedModules = dynamicLinker.runtimeLoadedModules

                var startupLinkedModules = dynamicLinker.startupLoadedModules
                if startupLinkedModules.count > 0 {
                    startupLinkedModules.removeFirst()
                }
                self.startupLinkedModules = startupLinkedModules

            }
        }

        // MARK: - Identifiable

       public typealias Identifier = UInt64

        public let id: Identifier

        nonisolated(unsafe) private static var linkerCount = PlatformMutex<Identifier>(0)
    }
#else
    @available(*, unavailable)
    public class DynamicLinker {}
#endif
