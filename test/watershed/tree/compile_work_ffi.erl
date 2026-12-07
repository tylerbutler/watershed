-module(compile_work_ffi).
-export([new/0, increment/1, value/1]).

new() -> atomics:new(1, []).
increment(Counter) -> atomics:add(Counter, 1, 1), nil.
value(Counter) -> atomics:get(Counter, 1).
