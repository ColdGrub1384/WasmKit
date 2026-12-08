#if !$Embedded
    public extension DynamicLinker {

        /// Errors thrown by the dynamic linker.
        enum Error: Swift.Error {

            /// A needed library was not found.
            case libraryNotFound(name: String, searchPath: [String])

            /// A symbol could not be resolved.
            case undefinedSymbol(name: String)

            /// The module does not have a `dylink.0` section.
            case missingDylinkSection(moduleName: String)

            /// There is no more space for thread local storage in memory.
            case tlsOutOfSpace
        }
    }
#endif
