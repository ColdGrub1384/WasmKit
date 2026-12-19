/// State managed by `WasmKitDynamicLoader.DynamicLoader`.
public struct DynamicLoaderState {

    package struct RuntimeAllocatedModule {
        package let module: Module
        package let memoryBase: UInt32
        package init(module: Module, memoryBase: UInt32) {
            self.module = module
            self.memoryBase = memoryBase
        }
    }

    internal var instanceHandles = [InternalInstance]()

    /// Memory exported or imported by the main module.
    public var memory: WasmKit.Memory?

    /// Searches for an export in all instances managed by the dynamic loader.
    ///
    /// - Parameters:
    ///     - name: Name of the export.
    ///     - store: The store instance.
    ///
    /// - Returns: All found exports.
    public func exports(_ name: String, store: Store) -> [ExternalValue] {
        let exports = instanceHandles.compactMap({ $0.exports[name] })
        return exports.map({ ExternalValue(handle: $0, store: store) })
    }

    package mutating func register(instance: Instance) {
        instanceHandles.append(instance.handle)
    }

    package init() {}

    package var tid: Int = 0

    package var modules = [Module]()

    package var runtimeAllocatedModules = [RuntimeAllocatedModule]()

    package var sideModules: [Module] {
        if modules.count > 0 {
            var modules = modules
            modules.removeFirst()
            return modules
        } else {
            return []
        }
    }
}
