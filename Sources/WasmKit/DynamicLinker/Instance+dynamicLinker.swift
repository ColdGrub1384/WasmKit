public extension Instance {

    var memory: Memory? {
        #if $Embedded
            if case .memory(let memory) = export("memory") {
                memory
            } else {
                nil
            }
        #else
            if let memory = dynamicLinker?.memory {
                memory
            } else if case .memory(let memory) = export("memory") {
                memory
            } else {
                nil
            }
        #endif
    }
}
