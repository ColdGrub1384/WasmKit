(module $dylink
  (@custom "dylink.0" "\02\16\01\14\77\61\73\69\2D\64\79\6C\69\6E\6B\2D\73\69\64\65\2E\77\61\74\05\06\01\04\2F\6C\69\62")
  (import "env" "external_symbol" (func $external_symbol (;0;) (result i32)))
  (import "wasi_snapshot_preview1" "proc_exit" (func $proc_exit (;1;) (param i32)))
  (table (;0;) 1 1 funcref)
  (memory (;0;) 1)
  (export "memory" (memory 0))
  (export "_start" (func $_start))
  (export "__indirect_function_table" (table 0))
  (func $_start (;2;)
    call $external_symbol
    call $proc_exit
    unreachable
  )
)
