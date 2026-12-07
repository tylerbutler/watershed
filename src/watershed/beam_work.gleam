//// Owned BEAM workers and resource cleanup.

@target(erlang)
import gleam/erlang/process

@target(erlang)
@internal
pub opaque type Work {
  Work(worker: process.Pid, guardian: process.Pid)
}

@target(erlang)
@external(erlang, "watershed_beam_work_ffi", "start")
@internal
pub fn start(owner: process.Pid, run: fn() -> Nil) -> Work

@target(erlang)
@external(erlang, "watershed_beam_work_ffi", "cancel")
@internal
pub fn cancel(work: Work) -> Nil

@target(erlang)
@external(erlang, "watershed_beam_work_ffi", "with_cleanup")
@internal
pub fn with_cleanup(cleanup: fn() -> Nil, run: fn() -> a) -> a

@target(erlang)
@external(erlang, "watershed_beam_work_ffi", "notify")
@internal
pub fn notify(callback: fn() -> Nil) -> Nil

@target(erlang)
@external(erlang, "watershed_beam_work_ffi", "report_summary_failure")
@internal
pub fn report_summary_failure(reason: String) -> Nil
