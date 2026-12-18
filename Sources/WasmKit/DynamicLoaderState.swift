public struct DynamicLoaderState {

    package struct RuntimeAllocatedModule {
        package let module: Module
        package let memoryBase: UInt32
        package init(module: Module, memoryBase: UInt32) {
            self.module = module
            self.memoryBase = memoryBase
        }
    }

    public var memory: WasmKit.Memory?

    package var tid: Int = 0

    package var instances = [Instance]()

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
