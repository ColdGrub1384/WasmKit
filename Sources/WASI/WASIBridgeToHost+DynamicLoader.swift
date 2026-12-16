import WasmKitDynamicLoader
import WasmKit
import WasmParser
import WAT

extension WASIBridgeToHost {

    private func findPreopen(for path: String) -> (entry: DirEntry, relativePath: String)? {
        underlying.fdTable.withLock {
            for (_, entry) in $0 {
                guard case .directory(let dirEntry) = entry, let preopenPath = dirEntry.preopenPath else { continue }
                guard let dirEntry = dirEntry as? DirEntry else { continue }
                if path.hasPrefix(preopenPath) {
                    var relativePath = path
                    relativePath.removeFirst(preopenPath.count)
                    if relativePath.hasPrefix("/") { relativePath.removeFirst() }
                    return (entry: dirEntry, relativePath: relativePath)
                }
            }
            return nil
        }
    }

    private func parse(
        needed: inout [String], features: WasmFeatureSet,
        module: Module, dylink dylinkSection: DylinkSection? = nil, 
        searchPath: [String]
    ) throws -> [Module] {
        let dylink: DylinkSection
        if let dylinkSection {
            dylink = dylinkSection
        } else if let dylinkBytes = module.customSections.first(where: { $0.name == "dylink.0" })?.bytes {
            dylink = try DylinkSection(bytes: dylinkBytes)
        } else {
            return []
        }

        var modules = [Module]()
        for dependency in dylink.neededLibraries {
            var fd: FileDescriptor?
            guard !needed.contains(dependency) else { continue }
            for directory in searchPath {
                guard let (preopen, relativePath) = findPreopen(for: directory) else { continue }
                let libraryPath: String
                if relativePath.split(separator: "/").count > 0 {
                    libraryPath = relativePath + "/" + dependency
                } else {
                    libraryPath = dependency
                }
                do {
                    fd = try preopen.openFile(symlinkFollow: true, path: libraryPath, oflags: [], accessMode: .read, fdflags: [])
                    break
                } catch {}
            }
            guard let fd else { throw WasmKitError(message: .init("needed library not found: \(dependency)")) }
            let size = try fd.attributes().size
            var bytes = try withUnsafeTemporaryAllocation(byteCount: Int(size), alignment: 2) { buffer in
                _ = try fd.read(into: buffer)
                return Array(buffer.bindMemory(to: UInt8.self))
            }
            if dependency.lowercased().hasSuffix(".wat") {
                while bytes.last == 0 { bytes.removeLast() }
                let wat = String(decoding: bytes, as: UTF8.self)
                bytes = try wat2wasm(wat, features: features)
            }
            let module = try parseWasm(bytes: bytes, features: features)
            needed.append(dependency)
            modules.append(module)
            modules.append(contentsOf: try parse(needed: &needed, features: features, module: module, searchPath: searchPath))
            
        }
        return modules
    }

    /// Creates a `WasmKitDynamicLoader.DynamicLoader` with the main module and its needed modules.
    ///
    /// This function fetches needed modules from each module's `dylink.0` section recursively and tries to find them in the WASI file system
    /// to parse them, as either binary or WAT.
    ///
    /// Modules are searched in the paths of the `WASM_DYLINK_RUNTIME_PATH` subsection of `dylink.0` and
    /// in the colon separated path list of the  `LD_LIBRARY_PATH` environment variable passed to the initializer of `WASI.WASIBridgeToHost`.
    ///
    /// - Note:
    /// Both runtime paths in `dylink.0` and `LD_LIBRARY_PATH correspond to guest paths and not host paths.
    /// They must be accessible within the WASI's bridge preopens.
    ///
    /// - Parameters:
    ///     - mainModule: The main module being instantiated.
    ///     - store: The store to allocate instances in.
    ///     - imports: The imports to use for instantiation. This function does not link WASI functions.
    ///
    /// - Throws: A `WasmKit.WasmKitError` if a needed module was not found, could not be read or parsing failed.
    /// - Returns: A dynamic loader, with all modules instantiated.
    public func dynamicLoader(mainModule: Module, store: Store, imports: Imports) throws -> DynamicLoader {
        let dylink: DylinkSection?
        if let dylinkBytes = mainModule.customSections.first(where: { $0.name == "dylink.0" })?.bytes {
            dylink = try DylinkSection(bytes: dylinkBytes)
        } else {
            dylink = nil
        }
        let searchPath = underlying.environment["LD_LIBRARY_PATH"]?.split(separator: ":").map({ String($0) }) ?? []
        var needed = [String]()
        let sideModules = try parse(
            needed: &needed, features: store.engine.configuration.features,
            module: mainModule, searchPath: (dylink?.runtimePath ?? [])+searchPath
        )
        return try DynamicLoader(store: store, mainModule: mainModule, sideModules: sideModules, imports: imports)
    }
}
