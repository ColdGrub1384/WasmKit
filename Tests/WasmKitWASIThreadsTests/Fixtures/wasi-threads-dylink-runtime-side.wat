(module
  (@custom "dylink.0" "\01\04\08\02\01\00")
  (import "env" "memory" (memory (;0;) 1 65536 shared))
  (import "env" "__indirect_function_table" (table (;0;) 1 funcref))
  (import "env" "__stack_pointer" (global $__stack_pointer (;0;) (mut i32)))
  (import "env" "__memory_base" (global $__memory_base (;1;) i32))
  (import "env" "__table_base" (global $__table_base (;2;) i32))
  (import "GOT.mem" "main_function" (global $main_function (;3;) (mut i32)))
  (global $__tls_base (;4;) (mut i32) i32.const 0)
  (global $__tls_size (;5;) i32 i32.const 0)
  (export "__tls_base" (global $__tls_base))
  (export "__tls_size" (global $__tls_size))
  (export "get_main_address" (func $get_main_address))
  (export "__wasm_call_ctors" (func $__wasm_call_ctors))
  (start $__wasm_init_memory)
  (elem (;0;) (global.get $__table_base) func $__original_main)
  (func $__wasm_call_ctors
    (local i32)
    i32.const 0
    global.get $__table_base
    i32.add
    local.set 0
    global.get $main_function
    local.get 0
    i32.store
    return
  )
  (func $__wasm_init_memory
    (local i32)
    global.get $__memory_base
    i32.const 4
    i32.add
    local.set 0
    block ;; label = @1
      block ;; label = @2
        block ;; label = @3
          local.get 0
          i32.const 0
          i32.const 1
          i32.atomic.rmw.cmpxchg
          br_table 0 (;@3;) 1 (;@2;) 2 (;@1;)
        end
        i32.const 0
        global.get $__memory_base
        i32.add
        i32.const 0
        i32.const 4
        memory.fill
        local.get 0
        i32.const 2
        i32.atomic.store
        local.get 0
        i32.const -1
        memory.atomic.notify
        drop
        br 1 (;@1;)
      end
      local.get 0
      i32.const 1
      i64.const -1
      memory.atomic.wait32
      drop
    end
  )
  (func $get_main_address (result i32)
    global.get $main_function
    return
  )
  (func $__original_main (result i32)
    (local i32 i32)
    global.get $__stack_pointer
    i32.const 16
    i32.sub
    local.set 0
    local.get 0
    i32.const 0
    i32.store offset=12
    i32.const 0
    global.get $__memory_base
    i32.add
    local.set 1
    local.get 1
    local.get 1
    i32.load
    i32.const 1
    i32.add
    i32.store
    local.get 1
    i32.load
    return
  )
)
