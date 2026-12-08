#if !$Embedded
    import WasmParser

    // Source - https://stackoverflow.com/a/60357763
    // Posted by Senseful
    // Retrieved 2026-11-04, License - CC BY-SA 4.0

    fileprivate extension Array {
        mutating func popFirst() -> Element? {
            if isEmpty {
                return nil
            } else {
                return removeFirst()
            }
        }
    }

    // https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md

    public extension DynamicLinker {

        /// An entry in the `dylink.0` section of a module.
        ///
        /// From [https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md](https://github.com/WebAssembly/tool-conventions/blob/main/DynamicLinking.md):
        ///
        /// > The "dylink.0" is a custom section, the existence of which signals that the module conforms the dynaminc linking ABI described in this document. This section is expected to be the very first section in the module. 
        enum Dylink {

            /// An entry in the `WASM_DYLINK_EXPORT_INFO` subsection.
            public struct ExportInfo {

                /// The name of the export
                var name: String

                /// Symbol flags for the export.
                var flags: Int32
            }

            /// An entry in the `WASM_DYLINK_IMPORT_INFO` subsection.
            public struct ImportInfo {

                /// The module name of the import.
                var module: String

                /// The field name of the import.
                var field: String

                /// Symbol flags for the export.
                var flags: Int32
            }

            /// The `WASM_DYLINK_MEM_INFO` subsection.
            case memInfo(memorySize: Int32, memoryAlignment: Int32, tableSize: Int32, tableAlignment: Int32)

            /// The `WASM_DYLINK_NEEDED` subsection.
            case needed(entries: [String])

            /// The `WASM_DYLINK_EXPORT_INFO` subsection.
            case export(info: [ExportInfo])

            /// The `WASM_DYLINK_IMPORT_INFO` subsection.
            case `import`(info: [ImportInfo])

            /// The `WASM_DYLINK_RUNTIME_PATH` subsection.
            case runtimePath([String])

            /// The `WASM_DYLINK_TARGET_ARCH` subsection.
            case targetArch(String)
        }

        private static func parseString(bytes: inout [UInt8]) -> String? {
            guard let length = bytes.popFirst() else {
                return nil
            }

            var payloadData = [UInt8]()
            for _ in 0..<length {
                guard let byte = bytes.popFirst() else {
                    return nil
                }
                payloadData.append(byte)
            }

            return String(decoding: payloadData, as: UTF8.self)
        }

        private static func parseInt32(bytes: inout [UInt8]) -> Int32? {
            var value: UInt32 = 0

            for index in 0..<5 {
                guard let byte = bytes.popFirst() else {
                    return nil
                }

                if index == 4 && byte & 0xF0 != 0 {
                    return nil
                }

                value |= UInt32(byte & 0x7F) << (index * 7)

                if byte & 0x80 == 0 {
                    return Int32(bitPattern: value)
                }
            }

            return nil
        }

        /// Parses a `dylink.0` custom section from the given bytes.
        ///
        /// - Parameters:
        ///     - bytes: Bytes to parse.
        ///
        /// - Returns: A list of entries in the section.
        static func parseDylink(bytes: inout [UInt8]) -> [Dylink] {
            var content = [Dylink]()

            while let type = bytes.popFirst() {
                guard let length = parseInt32(bytes: &bytes) else {
                    break
                }

                var payloadData = [UInt8]()
                for _ in 0..<length {
                    guard let byte = bytes.popFirst() else {
                        break
                    }
                    payloadData.append(byte)
                }

                switch type {
                case 1: // WASM_DYLINK_MEM_INFO
                    guard let memorySize = parseInt32(bytes: &payloadData),
                          let memoryAlignment = parseInt32(bytes: &payloadData),
                          let tableSize = parseInt32(bytes: &payloadData),
                          let tableAlignment = parseInt32(bytes: &payloadData) else {
                        continue
                    }
                    content.append(
                        Dylink.memInfo(
                            memorySize: memorySize,
                            memoryAlignment: memoryAlignment,
                            tableSize: tableSize,
                            tableAlignment: tableAlignment)
                    )
                case 2: // WASM_DYLINK_NEEDED
                    guard let neededCount = payloadData.popFirst() else {
                        continue
                    }
                    var needed = [String]()

                    for _ in 0..<neededCount {
                        guard let string = parseString(bytes: &payloadData) else {
                            continue
                        }
                        needed.append(string)
                    }

                    content.append(
                        Dylink.needed(entries: needed)
                    )
                case 3: // WASM_DYLINK_EXPORT_INFO
                    guard let exportInfoCount = payloadData.popFirst() else {
                        continue
                    }

                    var entries = [Dylink.ExportInfo]()

                    for _ in 0..<exportInfoCount {
                        guard let name = parseString(bytes: &payloadData) else {
                            continue
                        }

                        guard let flags = payloadData.popFirst() else {
                            continue
                        }

                        entries.append(Dylink.ExportInfo(name: name, flags: Int32(flags)))
                    }

                    content.append(
                        Dylink.export(info: entries)
                    )

                case 4: // WASM_DYLINK_IMPORT_INFO
                    guard let importInfoCount = payloadData.popFirst() else {
                        continue
                    }

                    var entries = [Dylink.ImportInfo]()

                    for _ in 0..<importInfoCount {
                        guard let module = parseString(bytes: &payloadData) else {
                            continue
                        }

                        guard let field = parseString(bytes: &payloadData) else {
                            continue
                        }

                        guard let flags = payloadData.popFirst() else {
                            continue
                        }

                        entries.append(Dylink.ImportInfo(module: module, field: field, flags: Int32(flags)))
                    }

                    content.append(
                        Dylink.import(info: entries)
                    )
                case 5: // WASM_DYLINK_RUNTIME_PATH
                    guard let runtimePathCount = payloadData.popFirst() else {
                        continue
                    }

                    var runtimePaths = [String]()

                    for _ in 0..<runtimePathCount {
                        guard let runtimePath = parseString(bytes: &payloadData) else {
                            continue
                        }

                        runtimePaths.append(runtimePath)
                    }

                    content.append(
                        Dylink.runtimePath(runtimePaths)
                    )
                case 6: // WASM_DYLINK_TARGET_ARCH
                    guard let targetArch = parseString(bytes: &payloadData) else {
                        continue
                    }

                    content.append(
                        Dylink.targetArch(targetArch)
                    )
                default:
                    break
                }
            }

            return content
        }

    }
#endif
