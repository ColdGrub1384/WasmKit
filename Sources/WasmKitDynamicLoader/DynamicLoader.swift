import WasmKit
import WasmParser

/// Loads side modules that `wasm-ld -shared` produced into the store of a main module.
///
/// Side modules share the main module's memory and function table. Each side module's data goes into a space reserved
/// by `DynamicLoader` if loaded from the initializer or in the memory any module's `malloc` returns if loaded after.
/// Its table entries go into slots added to the table.
///
/// > Note: <https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md>
public struct DynamicLoader {

    /// List of all instances instantiated by the loader.
    public var instances: [Instance]
    private var modules: [Module]
    private var memoryBases = [UInt32]()

    /// The main instance.
    public var mainInstance: Instance {
        instances[0]
    }

    /// The function table the main module and the side modules share.
    public let table: WasmKit.Table

    private let store: Store

    private var imports: Imports

    private let stackPointer: UInt32?

    private let tid: Int

    /// Instantiates `mainModule` and `sideModules` in `store` with `imports`.
    ///
    /// When `mainModule` imports `env.__indirect_function_table`, the loader creates that table with the
    /// imported type and adds it to `imports`, replacing any table `imports` holds under that name. Otherwise `mainModule` must export `__indirect_function_table`.
    /// The caller runs the main module's constructors.
    public init(store: Store, mainModule: Module, sideModules: [Module] = [], imports: Imports) throws {
        try self.init(store: store, mainModule: mainModule, sideModules: sideModules, runtimeModules: [], imports: imports, tid: 0)
    }

    package init(
        store: Store, mainModule: Module, sideModules: [Module],
        runtimeModules: [DynamicLoaderState.RuntimeAllocatedModule], imports: Imports, tid: Int
    ) throws {
        try self.init(store: store, mainModule: mainModule, sideModules: sideModules, imports: imports, tid: tid)
        for runtimeModule in runtimeModules {
            _ = try load(runtimeModule.module, memoryBase: runtimeModule.memoryBase)
        }
    }

    package init(store: Store, mainModule: Module, sideModules: [Module], imports: Imports, tid: Int) throws {
        var imports = imports
        var dynamicLoader = DynamicLoaderState()

        self.store = store
        self.imports = imports
        self.tid = tid
        dynamicLoader.tid = tid

        let dylink = try? Self.dylinkSection(of: mainModule)
        let modules = [mainModule]+sideModules
        var instances = [Instance]()
        var memoryBase = UInt32(0)
        var memoryBases = [memoryBase]
        var stackPointer: UInt32?
        dynamicLoader.modules = modules

        let importedTableType = mainModule.imports.lazy.compactMap { entry -> TableType? in
            guard entry.module == "env", entry.name == "__indirect_function_table", case .table(let type) = entry.descriptor else {
                return nil
            }
            return type
        }.first

        var otherAddresses = [(got: WasmKit.Global, name: String, flags: UInt32)]()
        var otherFunctions = [(got: WasmKit.Global, name: String, flags: UInt32)]()
        let bindings = try Self.resolveImports(
            of: mainModule, dylink: dylink,
            allModules: modules, instances: [], imports: imports
        )
        var table: WasmKit.Table?
        if let importedTableType {
            table = try WasmKit.Table(store: store, type: importedTableType)
        }

        let mainInstance = try Self.instantiateAndRelocate(
            mainModule, loaded: [], dylink: dylink,
            store: store, imports: &imports, bindings: bindings,
            memoryBase: memoryBase, table: &table, stackPointer: nil,
            exceptionTags: &dynamicLoader.exceptionTags,
            otherAddresses: &otherAddresses, otherFunctions: &otherFunctions
        )

        guard let foundTable = table else {
            throw WasmKitError(message: .missingFunctionTable)
        }
        guard !foundTable.type.limits.isMemory64 else {
            throw WasmKitError(message: .table64FunctionTable)
        }

        memoryBase = try Self.memoryBase(
            after: mainInstance, dylink: dylink, sideModules: sideModules,
            stackPointer: &stackPointer
        )

        if case .global(let stackPointerGlobal) = imports.definitions["env"]?["__stack_pointer"] {
            try stackPointerGlobal.assign(.i32(stackPointer!))
        }

        instances.append(mainInstance)
        dynamicLoader.register(instance: mainInstance)
        dynamicLoader.memory = Self.memory(mainInstance: mainInstance, imports: imports)
        store.withDynamicLoader(for: mainInstance) {
            $0 = dynamicLoader
        }

        if let stackPointer, let memory = dynamicLoader.memory {
            while Int(stackPointer) > memory.byteCount {
                try memory.grow(by: 1, resourceLimiter: DefaultResourceLimiter())
            }
        }

        let sideInstances: [Instance]
        if sideModules.count > 0 {
            sideInstances = try Self.load(
                sideModules, mainModule: mainModule, loaded: &instances,
                store: store, imports: &imports, table: &table,
                memoryBase: &memoryBase, memoryBases: &memoryBases,
                stackPointer: stackPointer, excepetionTags: &dynamicLoader.exceptionTags,
                otherAddresses: &otherAddresses, otherFunctions: &otherFunctions
            )
        } else {
            sideInstances = []
        }
        self.table = foundTable
        self.modules = modules
        self.instances = instances
        self.memoryBases = memoryBases
        self.stackPointer = stackPointer
        try Self.resolve(otherAddresses: otherAddresses, instances: instances, memoryBases: memoryBases)
        try Self.resolve(otherFunctions: otherFunctions, store: store, instances: instances, table: foundTable)

        if tid == 0 {
            for sideInstance in sideInstances {
                if let initialize = sideInstance.exportedFunction(name: "_initialize") {
                    try initialize.invoke()
                }
            }
        }
    }

    /// Instantiates the side module `module`, then calls its `__wasm_apply_data_relocs` and
    /// `__wasm_call_ctors` exports, in that order, when it has them.
    ///
    /// When loading fails before `__wasm_call_ctors` starts, the side module's data memory goes back to
    /// the main module's `free` export, if it has one. The table slots stay reserved.
    ///
    /// - Throws: `WasmKitError` when `module` lacks a valid `dylink.0` section, when an import resolves to
    ///   nothing, or when the main module cannot provide memory or table slots; otherwise any error from
    ///   instantiating `module` or running its initializers.
    public mutating func load(_ module: Module) throws -> Instance {
        try load(module, memoryBase: nil)
    }

    private mutating func load(_ module: Module, memoryBase: UInt32?) throws -> Instance {
        var table: WasmKit.Table? = table
        let dylink = try Self.dylinkSection(of: module)
        let bindings = try Self.resolveImports(
            of: module, dylink: dylink,
            allModules: modules, instances: instances, imports: imports
        )
        let allocation: Allocation?
        if memoryBase == nil {
             allocation = try allocateMemory(size: dylink.memorySize, log2Alignment: dylink.memoryAlignment)
        } else {
            allocation = nil
        }
        let memoryBase = allocation?.base ?? memoryBase ?? 0
        let instance: Instance
        var otherAddresses = [(got: WasmKit.Global, name: String, flags: UInt32)]()
        var otherFunctions = [(got: WasmKit.Global, name: String, flags: UInt32)]()
        var exceptionTags = store.withDynamicLoader(for: mainInstance) {
            $0?.exceptionTags ?? [:]
        }
        do {
            instance = try Self.instantiateAndRelocate(
                module, loaded: instances, dylink: dylink,
                store: store, imports: &imports, bindings: bindings,
                memoryBase: memoryBase, table: &table, stackPointer: stackPointer,
                exceptionTags: &exceptionTags,
                otherAddresses: &otherAddresses, otherFunctions: &otherFunctions
            )
        } catch {
            if let allocation {
                try release(allocation, afterFailure: error)
            }
            throw error
        }
        // Keep the data memory allocated from here on. Constructors can register pointers into it with the main module.
        if let construct = instance.exports[function: "__wasm_call_ctors"] {
            try construct()
        }
        instances.append(instance)
        memoryBases.append(memoryBase)
        store.withDynamicLoader(for: mainInstance) {
            $0?.runtimeAllocatedModules.append(.init(module: module, memoryBase: memoryBase))
            $0?.exceptionTags = exceptionTags
        }
        try Self.resolve(otherAddresses: otherAddresses, instances: instances, memoryBases: memoryBases)
        if let table {
            try Self.resolve(otherFunctions: otherFunctions, store: store, instances: instances, table: table)
        }
        return instance
    }

    private static func load(
        _ modules: [Module], mainModule: Module, loaded: inout [Instance], store: Store,
        imports: inout Imports, table: inout WasmKit.Table?,
        memoryBase: inout UInt32, memoryBases: inout [UInt32],
        stackPointer: UInt32?,
        excepetionTags: inout [String:WasmKit.Tag],
        otherAddresses: inout [(got: WasmKit.Global, name: String, flags: UInt32)],
        otherFunctions: inout [(got: WasmKit.Global, name: String, flags: UInt32)]
    ) throws -> [Instance] {
        assert(loaded.count == 1, "\(#function) must be called after instantiating only main module.")

        var newInstances = [Instance]()
        for module in modules {
            let dylink = try dylinkSection(of: module)
            let bindings = try resolveImports(
                of: module, dylink: dylink,
                allModules: modules, instances: loaded, imports: imports
            )

            if let memory = loaded.compactMap({ $0.dynamicLoader }).first?.memory {
                while (Int(memoryBase)+Int(dylink.memorySize)) > memory.byteCount {
                    try memory.grow(by: 1, resourceLimiter: DefaultResourceLimiter())
                }
            }

            let instance = try instantiateAndRelocate(
                module, loaded: loaded, dylink: dylink,
                store: store, imports: &imports, bindings: bindings,
                memoryBase: memoryBase, table: &table,
                stackPointer: stackPointer, exceptionTags: &excepetionTags,
                otherAddresses: &otherAddresses, otherFunctions: &otherFunctions
            )
            if let construct = instance.exports[function: "__wasm_call_ctors"] {
                try construct()
            }

            newInstances.append(instance)
            loaded.append(instance)
            memoryBases.append(memoryBase)

            let mask = (UInt32(1) << dylink.memoryAlignment) - 1
            let (alignedBase, overflow) = dylink.memorySize.addingReportingOverflow(mask)
            guard !overflow else {
                throw WasmKitError(message: .allocationTooLarge(size: dylink.memorySize, log2Alignment: dylink.memoryAlignment))
            }

            memoryBase += alignedBase

            store.withDynamicLoader(for: loaded.first) {
                $0?.register(instance: instance)
                $0?.exceptionTags = excepetionTags
            }
        }

        return newInstances
    }

    private static func instantiateAndRelocate(
        _ module: Module, loaded: [Instance], dylink: DylinkSection?,
        store: Store, imports: inout Imports,
        bindings: [Binding], memoryBase: UInt32, table: inout WasmKit.Table?,
        stackPointer: UInt32?,
        exceptionTags: inout [String:WasmKit.Tag],
        otherAddresses: inout [(got: WasmKit.Global, name: String, flags: UInt32)],
        otherFunctions: inout [(got: WasmKit.Global, name: String, flags: UInt32)],
    ) throws -> Instance {
        let tableBase: UInt32
        if let dylink, let table {
            tableBase = try reserveTableSlots(table, store: store, count: dylink.tableSize, log2Alignment: dylink.tableAlignment)
        } else {
            tableBase = 1
        }

        let heapBase: UInt32?
        let heapEnd: UInt32?
        if case .global(let global) = loaded.compactMap({ $0.export("__heap_base") }).first {
            heapBase = global.value.i32
        } else {
            heapBase = nil
        }
        if case .global(let global) = loaded.compactMap({ $0.export("__heap_end") }).first {
            heapEnd = global.value.i32
        } else {
            heapEnd = nil
        }

        var instance: Instance!

        // Not cached across calls: guest or host code can rewrite the table between loads.
        var mainFunctionSlots: [Reference: UInt32]?
        var ownAddresses: [(got: WasmKit.Global, name: String)] = []
        var ownFunctions: [(got: WasmKit.Global, name: String)] = []
        for (entry, binding) in zip(module.imports, bindings) {
            let value: ExternalValue
            switch binding {
            case .functionTable:
                if let table {
                    value = .table(table)
                } else {
                    throw WasmKitError(message: .missingFunctionTable)
                }
            case .memoryBase:
                value = .global(try constant(memoryBase, store: store))
            case .tableBase:
                value = .global(try constant(tableBase, store: store))
            case .stackPointer:
                if loaded.count > 0, case .global(let export) = loaded[0].export("__stack_pointer") ?? imports.definitions["env"]?["__stack_pointer"] {
                    value = export.externalValue
                } else {
                    value = .global(try gotEntry(stackPointer ?? 0, store: store))
                }
            case .heapBase:
                value = .global(try gotEntry(heapBase ?? 0, mutability: entry.module == "GOT.mem" ? .variable : .constant, store: store))
            case .heapEnd:
                value = .global(try gotEntry(heapEnd ?? 0, mutability: entry.module == "GOT.mem" ? .variable : .constant, store: store))
            case .mainExport(let exported):
                value = exported
            case .mainAddress(let address):
                value = .global(try gotEntry(address, store: store))
            case .mainFunction(let function):
                if let table {
                    value = .global(try gotEntry(try slot(of: function, in: table, store: store, slots: &mainFunctionSlots), store: store))
                } else {
                    throw WasmKitError(message: .missingFunctionTable)
                }
            case .ownAddress(let name):
                let got = try gotEntry(0, store: store)
                ownAddresses.append((got, name))
                value = .global(got)
            case .ownFunction(let name):
                let got = try gotEntry(0, store: store)
                ownFunctions.append((got, name))
                value = .global(got)
            case .otherAddress(let name):
                let flags = dylink?.imports.first(where: { $0.module == "env" && $0.field == entry.name })?.flags ?? 0
                let got = try gotEntry(0, store: store)
                value = .global(got)
                otherAddresses.append((got: got, name: name, flags: flags))
            case .otherFunction(let name):
                if entry.module == "env", case .function(let typeIndex) = entry.descriptor {
                    let type = try module.types.functionType(at: typeIndex)
                    value = .function(Function(store: store, type: type, body: { _, params in
                        for export in instance?.dynamicLoader?.exports(name, store: store) ?? [] {
                            guard case .function(let function) = export else { continue }
                            return try function.invoke(params)
                        }
                        throw WasmKitError(message: .unresolvedImports([name]))
                    }))
                } else if entry.module == "GOT.func", case .global(_) = entry.descriptor {
                    let flags = dylink?.imports.first(where: { $0.module == "env" && $0.field == name })?.flags ?? 0
                    let got = try gotEntry(0, store: store)
                    value = .global(got)
                    otherFunctions.append((got: got, name: name, flags: flags))
                } else {
                    throw WasmKitError(message: .unresolvedImports([name]))
                }
            case .otherTag(let name):
                let tag: WasmKit.Tag
                if let previouslyExported = exceptionTags[name] {
                    tag = previouslyExported
                } else if case .tag(let exported) = loaded.map({ $0.export("tag") }).first {
                    tag = exported
                } else if case .tag(let typeIndex) = entry.descriptor {
                    let type = try module.types.functionType(at: typeIndex)
                    tag = Tag(store: store, type: type)
                } else {
                    throw WasmKitError(message: .unresolvedImports([name]))
                }
                exceptionTags[name] = tag
                value = .tag(tag)
            case .undefined(let descriptor):
                switch descriptor {
                case .global(let type):
                    value = .global(try Global(store: store, type: type, value: .i32(0)))
                case .function(let typeIndex):
                    let type = try module.types.functionType(at: typeIndex)
                    value = .function(Function(store: store, type: type, body: { _, _ in
                        return []
                    }))
                default:
                    continue
                }
            case .providedByHost:
                continue
            }
            imports.define(module: entry.module, name: entry.name, value)
        }

        instance = try module.instantiate(store: store, imports: imports)

        if loaded.count == 0 {
            if case .table(let exportedTable) = instance.export("__indirect_function_table") {
                table = exportedTable
            } else if table == nil {
                throw WasmKitError(message: .missingFunctionTable)
            }

            if let table, let dylink {
                _ = try reserveTableSlots(table, store: store, count: dylink.tableSize, log2Alignment: dylink.tableAlignment)
            }
        }
        for (got, name) in ownAddresses {
            guard case .i32(let offset)? = instance.exports[global: name]?.value else {
                throw WasmKitError(message: .ownDataNotI32(name))
            }
            try got.assign(.i32(memoryBase &+ offset))
        }
        var ownFunctionSlots: [Reference: UInt32]?
        for (got, name) in ownFunctions {
            guard let function = instance.exports[function: name] else {
                throw WasmKitError(message: .unresolvedImports(["GOT.func.\(name)"]))
            }
            if let table {
                try got.assign(.i32(try slot(of: function, in: table, store: store, slots: &ownFunctionSlots)))
            } else {
                throw WasmKitError(message: .missingFunctionTable)
            }
        }
        if let relocate = instance.exports[function: "__wasm_apply_data_relocs"] {
            try relocate()
        }
        return instance
    }

    private enum Binding {
        case functionTable
        case memoryBase
        case tableBase
        case stackPointer
        case heapBase
        case heapEnd
        case mainExport(ExternalValue)
        case mainAddress(UInt32)
        case mainFunction(Function)
        case ownAddress(String)
        case ownFunction(String)
        case otherAddress(String)
        case otherFunction(String)
        case otherTag(String)
        case undefined(ImportDescriptor)
        case providedByHost
    }

    private static func memory(mainInstance: Instance, imports: Imports) -> WasmKit.Memory? {
        if case .memory(let memory) = mainInstance.export("memory") ?? imports.definitions["env"]?["memory"] {
            memory
        } else { nil }
    }

    private static func memoryBase(
        after instance: Instance, dylink: DylinkSection?, sideModules: [Module],
        stackPointer: inout UInt32?
    ) throws -> UInt32 {
        if case .global(let global) = instance.export("__heap_end") {
            return global.value.i32 // Use end of heap as memory base
        }

        var memoryBase: UInt32
        if let memorySize = dylink?.memorySize {
            memoryBase = memorySize
        } else if case .global(let global) = instance.export("__data_end") {
            memoryBase = global.value.i32
        } else {
            memoryBase = 0
        }

        if case .global(let global) = instance.export("__stack_pointer") { stackPointer = global.value.i32 }

        // Assign stack pointer if not exported, 16KiB at the begining
        if stackPointer == nil {
            stackPointer = memoryBase + 65536
            memoryBase = stackPointer!
        }

        return memoryBase
    }

    private static func resolve(
        otherAddresses: [(got: WasmKit.Global, name: String, flags: UInt32)],
        instances: [Instance], memoryBases: [UInt32]
    ) throws {
        var unresolved = [String]()
        for (got, name, flags) in otherAddresses {
            var value: UInt32?
            for (i, instance) in instances.enumerated() {
                guard case .global(let exported) = instance.export(name) else { continue }
                value = (memoryBases[i] &+ exported.value.i32)
                break
            }
            guard let value else {
                if (flags & 1) == 0 { // WASM_SYM_BINDING_WEAK = 1
                    unresolved.append(name)
                }
                continue
            }
            try got.assign(.i32(value))
        }
        if !unresolved.isEmpty {
            throw WasmKitError(message: .unresolvedImports(unresolved))
        }
    }

    private static func resolve(
        otherFunctions: [(got: WasmKit.Global, name: String, flags: UInt32)],
        store: Store, instances: [Instance], table: WasmKit.Table
    ) throws {
        var unresolved = [String]()
        var slots: [Reference:UInt32]?
        for (got, name, flags) in otherFunctions {
            var function: Function?
            for instance in instances {
                guard let exported = instance.exportedFunction(name: name) else { continue }
                function = exported
            }
            guard let function else {
                if (flags & 1) == 0 { // WASM_SYM_BINDING_WEAK = 1
                    unresolved.append(name)
                }
                continue
            }
            try got.assign(.i32(try slot(of: function, in: table, store: store, slots: &slots)))
        }
        if !unresolved.isEmpty {
            throw WasmKitError(message: .unresolvedImports(unresolved))
        }
    }

    private static func resolveImports(
        of module: Module, dylink: DylinkSection?,
        allModules: [Module], instances: [Instance], imports: Imports
    ) throws -> [Binding] {
        precondition(allModules.count > 0, "allModules must to contain at least the main module.")
        let ownExports = Dictionary(module.exports.map { ($0.name, $0.descriptor) }, uniquingKeysWith: { first, _ in first })
        var bindings: [Binding] = []
        var unresolved = [String]()
        for entry in module.imports {
            if let binding = resolve(
                entry, ownExports: ownExports,
                modules: allModules, instances: instances
            ) {
                bindings.append(binding)
            } else {
                let flags = dylink?.imports.first(where: { $0.module == "env" && $0.field == entry.name })?.flags ?? 0
                if imports.definitions[entry.module]?[entry.name] != nil {
                    bindings.append(.providedByHost)
                } else if (flags & 1) != 0 { // WASM_SYM_BINDING_WEAK = 1
                    bindings.append(.undefined(entry.descriptor))
                } else {
                    unresolved.append("\(entry.module).\(entry.name)")
                }
            }
        }
        if unresolved.count > 0 {
            throw WasmKitError(message: .unresolvedImports(unresolved))
        }
        return bindings
    }

    private static func resolve(
        _ entry: Import, ownExports: [String: ExportDescriptor],
        modules: [Module], instances: [Instance]
    ) -> Binding? {
        precondition(modules.count > 0, "modules must not be empty.")
        switch (entry.module, entry.name) {
        case ("env", "__indirect_function_table"):
            return .functionTable
        case ("env", "__memory_base"):
            return .memoryBase
        case ("env", "__table_base"):
            return .tableBase
        case ("env", "__stack_pointer"):
            return .stackPointer
        case (_, "__heap_base"):
            return .heapBase
        case (_, "__heap_end"):
            return .heapEnd
        case ("env", _):
            if instances.count > 0, let mainExport = instances[0].export(entry.name).map(Binding.mainExport) {
                return mainExport
            } else if modules.contains(where: { $0.exports.contains(where: { $0.name == entry.name }) }) {
                switch entry.descriptor {
                case .function(_):
                    return .otherFunction(entry.name)
                case .tag(_):
                    return .otherTag(entry.name)
                default:
                    return nil
                }
            } else {
                return nil
            }
        case ("GOT.mem", _):
            if instances.count > 0, case .global(let global)? = instances[0].export(entry.name), case .i32(let address) = global.value {
                return .mainAddress(address)
            } else if case .global? = ownExports[entry.name] {
                return .ownAddress(entry.name)
            } else if modules.contains(where: { $0.exports.contains(where: { $0.name == entry.name }) }) {
                return .otherAddress(entry.name)
            } else {
                return nil
            }
        case ("GOT.func", _):
            if instances.count > 0, let function = instances[0].exports[function: entry.name] {
                return .mainFunction(function)
            } else if case .function? = ownExports[entry.name] {
                return .ownFunction(entry.name)
            } else if modules.contains(where: { $0.exports.contains(where: { $0.name == entry.name }) }) {
                return .otherFunction(entry.name)
            } else {
                return nil
            }
        default:
            return nil
        }
    }

    private static func dylinkSection(of module: Module) throws -> DylinkSection {
        guard let section = module.customSections.first(where: { $0.name == "dylink.0" }) else {
            throw WasmKitError(message: .missingDylinkSection)
        }
        let dylink: DylinkSection
        do {
            dylink = try DylinkSection(bytes: section.bytes)
        } catch {
            throw WasmKitError(error)
        }
        return dylink
    }

    private struct Allocation {
        /// The address the main module's `malloc` returned.
        var address: UInt32
        /// `address` rounded up to the side module's alignment.
        var base: UInt32
    }

    private func allocateMemory(size: UInt32, log2Alignment: UInt32) throws -> Allocation? {
        guard size > 0 else { return nil }
        guard log2Alignment < 32 else {
            throw WasmKitError(message: .alignmentTooLarge(log2Alignment))
        }
        guard let malloc = instances.compactMap({ $0.exportedFunction(name: "malloc") }).first else {
            throw WasmKitError(message: .missingMalloc)
        }
        guard malloc.type == FunctionType(parameters: [.i32], results: [.i32]) else {
            throw WasmKitError(message: .mallocTypeMismatch)
        }
        if let free = instances.compactMap({ $0.exportedFunction(name: "free") }).first, free.type != FunctionType(parameters: [.i32], results: []) {
            throw WasmKitError(message: .freeTypeMismatch)
        }
        let mask = (UInt32(1) << log2Alignment) - 1
        let (request, overflow) = size.addingReportingOverflow(mask)
        guard !overflow else {
            throw WasmKitError(message: .allocationTooLarge(size: size, log2Alignment: log2Alignment))
        }
        let results = try malloc([.i32(request)])
        guard case .i32(let address) = results[0], address != 0 else {
            throw WasmKitError(message: .allocationFailed(bytes: request))
        }
        return Allocation(address: address, base: (address &+ mask) & ~mask)
    }

    private func release(_ allocation: Allocation, afterFailure failure: any Error) throws {
        guard let free = instances.compactMap({ $0.exports[function: "free"] }).first else { return }
        do {
            try free([.i32(allocation.address)])
        } catch {
            throw WasmKitError(message: .releaseFailed(loadFailure: "\(failure)", freeFailure: "\(error)"))
        }
    }

    private static func reserveTableSlots(_ table: WasmKit.Table, store: Store, count: UInt32, log2Alignment: UInt32) throws -> UInt32 {
        guard count > 0 else { return UInt32(table.count) }
        guard log2Alignment < 32 else {
            throw WasmKitError(message: .alignmentTooLarge(log2Alignment))
        }
        let mask = (UInt64(1) << log2Alignment) - 1
        let current = UInt64(table.count)
        let base = (current + mask) & ~mask
        let growth = base - current + UInt64(count)
        if try !table.grow(by: growth, value: .function(nil), store: store) {
            throw WasmKitError(message: .tableGrowthRefused(by: growth))
        }
        return UInt32(base)
    }

    private static func slot(of function: Function, in table: WasmKit.Table, store: Store, slots: inout [Reference: UInt32]?) throws -> UInt32 {
        let reference = function.reference
        if slots == nil {
            var firstSlots: [Reference: UInt32] = [:]
            for index in 0..<table.count {
                let element = table[index]
                if element != .function(nil), firstSlots[element] == nil {
                    firstSlots[element] = UInt32(index)
                }
            }
            slots = firstSlots
        }
        if let slot = slots?[reference] {
            return slot
        }
        let slot = try appendSlot(holding: reference, in: table, store: store)
        slots?[reference] = slot
        return slot
    }

    private static func appendSlot(holding reference: Reference, in table: WasmKit.Table, store: Store) throws -> UInt32 {
        let slot = UInt32(table.count)
        guard try table.grow(by: 1, value: reference, store: store) else {
            throw WasmKitError(message: .tableGrowthRefused(by: 1))
        }
        return slot
    }

    private static func constant(_ value: UInt32, store: Store) throws -> WasmKit.Global {
        try WasmKit.Global(store: store, type: GlobalType(mutability: .constant, valueType: .i32), value: .i32(value))
    }

    private static func gotEntry(_ value: UInt32, mutability: Mutability = .variable, store: Store) throws -> WasmKit.Global {
        try WasmKit.Global(store: store, type: GlobalType(mutability: mutability, valueType: .i32), value: .i32(value))
    }
}
