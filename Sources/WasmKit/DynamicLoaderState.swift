public struct DynamicLoaderState {

    public var memory: WasmKit.Memory?

    package var instances = [Instance]()

    package var modules = [Module]()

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
