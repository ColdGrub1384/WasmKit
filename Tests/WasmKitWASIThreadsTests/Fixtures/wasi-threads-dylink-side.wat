(module
  (@custom "dylink.0" "\01\04\0c\02\00\00")
  (import "env" "memory" (memory (;0;) 1 65536 shared))
  (import "env" "__stack_pointer" (global $__stack_pointer (;0;) (mut i32)))
  (import "env" "__memory_base" (global $__memory_base (;1;) i32))
  (import "env" "__table_base" (global $__table_base (;2;) i32))
  (import "env" "log_int" (func $log_int (param i32)))
  (global $__tls_base (;3;) (mut i32) i32.const 0)
  (global $__tls_size (;4;) i32 i32.const 4)
  (export "__tls_base" (global $__tls_base))
  (export "__tls_size" (global $__tls_size))
  (export "set_flag" (func $set_flag))
  (export "set_global_flag" (func $set_global_flag))
  (export "log_global_flag" (func $log_global_flag))
  (export "log_flag" (func $log_flag))
  (start $__wasm_init_memory)
  (func $__wasm_call_ctors)
  (func $__wasm_init_memory
    (local i32 i32)
    global.get $__memory_base
    i32.const 8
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
        memory.init $.data
        i32.const 4
        global.get $__memory_base
        i32.add
        local.tee 1
        global.set $__tls_base
        local.get 1
        i32.const 0
        i32.const 4
        memory.init $.tdata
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
    data.drop $.data
  )
  (func $set_flag (param i32)
    (local i32 i32)
    global.get $__stack_pointer
    i32.const 16
    i32.sub
    local.set 1
    local.get 1
    local.get 0
    i32.store offset=12
    local.get 1
    i32.load offset=12
    local.set 2
    i32.const 0
    global.get $__tls_base
    i32.add
    local.get 2
    i32.store
    return
  )
  (func $set_global_flag (param i32)
    (local i32 i32)
    global.get $__stack_pointer
    i32.const 16
    i32.sub
    local.set 1
    local.get 1
    local.get 0
    i32.store offset=12
    local.get 1
    i32.load offset=12
    local.set 2
    i32.const 0
    global.get $__memory_base
    i32.add
    local.get 2
    i32.store
    return
  )
  (func $log_global_flag
    i32.const 0
    global.get $__memory_base
    i32.add
    i32.load
    call $log_int
    return
  )
  (func $log_flag
    i32.const 0
    global.get $__tls_base
    i32.add
    i32.load
    call $log_int
    return
  )
  (data $.data (;0;) "\02\00\00\00")
  (data $.tdata (;1;) "\00\00\00\00")
)
