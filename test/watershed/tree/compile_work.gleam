pub type Counter

@external(erlang, "compile_work_ffi", "new")
@external(javascript, "./compile_work_ffi.mjs", "newCounter")
pub fn new() -> Counter

@external(erlang, "compile_work_ffi", "increment")
@external(javascript, "./compile_work_ffi.mjs", "increment")
pub fn increment(counter: Counter) -> Nil

@external(erlang, "compile_work_ffi", "value")
@external(javascript, "./compile_work_ffi.mjs", "value")
pub fn value(counter: Counter) -> Int
