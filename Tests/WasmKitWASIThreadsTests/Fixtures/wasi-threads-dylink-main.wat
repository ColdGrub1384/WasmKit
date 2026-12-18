(module $main
  (@custom "dylink.0" "\01\04\00\02\00\00\02\25\01\23\77\61\73\69\2d\74\68\72\65\61\64\73\2d\64\79\6c\69\6e\6b\2d\73\69\64\65\2d\6d\6f\64\75\6c\65\2e\77\61\74")
  (import "env" "memory" (memory (;0;) 2 65536 shared))
  (import "env" "log_flag" (func $log_flag))
  (import "env" "log_int" (func $log_int (param i32)))
  (import "env" "set_flag" (func $set_flag (param i32)))
  (import "env" "thread_done" (func $thread_done (param i32)))
  (import "wasi" "thread-spawn" (func $wasi_thread_spawn (param i32) (result i32)))
  (import "env" "wait_thread" (func $wait_thread (param i32)))
  (table (;0;) 1 funcref)
  (global $__stack_pointer (;0;) (mut i32) i32.const 65536)
  (global $__tls_base (;1;) (mut i32) i32.const 0)
  (global $__memory_base (;2;) i32 i32.const 0)
  (global (;3;) i32 i32.const 65548)
  (export "__stack_pointer" (global $__stack_pointer))
  (export "malloc" (func $malloc))
  (export "wasi_thread_start" (func $wasi_thread_start))
  (export "main_function" (global 3))
  (export "__indirect_function_table" (table 0))
  (export "_start" (func $_start))
  (start $__wasm_init_memory)
  (func $__wasm_init_memory
    block ;; label = @1
      block ;; label = @2
        block ;; label = @3
          i32.const 65552
          i32.const 0
          i32.const 1
          i32.atomic.rmw.cmpxchg
          br_table 0 (;@3;) 1 (;@2;) 2 (;@1;)
        end
        i32.const 65536
        i32.const 0
        i32.const 8
        memory.init $.data
        i32.const 65544
        i32.const 0
        i32.const 8
        memory.fill
        i32.const 65552
        i32.const 2
        i32.atomic.store
        i32.const 65552
        i32.const -1
        memory.atomic.notify
        drop
        br 1 (;@1;)
      end
      i32.const 65552
      i32.const 1
      i64.const -1
      memory.atomic.wait32
      drop
    end
    data.drop $.data
  )
  (func $malloc (param i32) (result i32)
    (local i32 i32 i32 i32 i32 i32)
    global.get $__stack_pointer
    i32.const 16
    i32.sub
    local.set 1
    local.get 1
    local.get 0
    i32.store offset=12
    i32.const 1
    local.set 2
    local.get 2
    memory.grow
    drop
    i32.const 65544
    local.set 3
    global.get $__memory_base
    local.set 4
    local.get 4
    local.get 3
    i32.add
    local.set 5
    local.get 5
    i32.load
    local.set 6
    local.get 1
    local.get 4
    i32.const 65536
    i32.add
    local.get 6
    i32.const 2
    i32.shl
    i32.add
    i32.load
    i32.store offset=8
    local.get 5
    local.get 2
    local.get 5
    i32.load
    i32.add
    i32.store
    local.get 1
    i32.load offset=8
    return
  )
  (func $wasi_thread_start (param i32 i32)
    (local i32)
    global.get $__stack_pointer
    i32.const 16
    i32.sub
    local.set 2
    local.get 2
    global.set $__stack_pointer
    local.get 2
    local.get 0
    i32.store offset=12
    local.get 2
    local.get 1
    i32.store offset=8
    call $log_flag
    i32.const 65548
    global.get $__memory_base
    i32.add
    i32.load
    call_indirect (result i32)
    call $log_int
    i32.const 3
    call $set_flag
    local.get 2
    i32.load offset=12
    call $thread_done
    local.get 2
    i32.const 16
    i32.add
    global.set $__stack_pointer
    return
  )
  (func $_start
    (local i32)
    global.get $__stack_pointer
    i32.const 16
    i32.sub
    local.set 0
    local.get 0
    global.set $__stack_pointer
    i32.const 65548
    global.get $__memory_base
    i32.add
    i32.load
    call_indirect (result i32)
    call $log_int
    i32.const 1
    call $set_flag
    call $log_flag
    local.get 0
    i32.const 0
    call $wasi_thread_spawn
    i32.store offset=12
    local.get 0
    i32.load offset=12
    call $wait_thread
    call $log_flag
    local.get 0
    i32.const 16
    i32.add
    global.set $__stack_pointer
    return
  )
  (data $.data (;0;) "\10\00\00\00\18\00\00\00")
)
