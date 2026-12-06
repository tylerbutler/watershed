//// Internal synchronization and channel resolution waits.
////
//// The facades and workspace adapters use the same bounded retry policy.

@target(erlang)
import gleam/erlang/process
import gleam/option.{type Option, None, Some}

const retry_milliseconds = 200

const attempts = 25

@target(javascript)
@internal
pub fn await_synced_js(
  is_synced: fn() -> Bool,
  schedule: fn(fn() -> Nil, Int) -> Nil,
  next: fn(Result(Nil, String)) -> Nil,
) -> Nil {
  wait_js(is_synced, schedule, attempts, next)
}

@target(javascript)
fn wait_js(
  is_synced: fn() -> Bool,
  schedule: fn(fn() -> Nil, Int) -> Nil,
  remaining: Int,
  next: fn(Result(Nil, String)) -> Nil,
) -> Nil {
  case is_synced(), remaining <= 0 {
    True, _ -> next(Ok(Nil))
    False, True ->
      next(Error("ensure: timed out waiting for document synchronization"))
    False, False ->
      schedule(
        fn() { wait_js(is_synced, schedule, remaining - 1, next) },
        retry_milliseconds,
      )
  }
}

@target(javascript)
@internal
pub fn resolve_with_retry_js(
  resolve: fn() -> Result(Option(shared), String),
  schedule: fn(fn() -> Nil, Int) -> Nil,
  done: fn(Result(shared, String)) -> Nil,
) -> Nil {
  resolve_js(resolve, schedule, attempts, done)
}

@target(javascript)
fn resolve_js(
  resolve: fn() -> Result(Option(shared), String),
  schedule: fn(fn() -> Nil, Int) -> Nil,
  remaining: Int,
  done: fn(Result(shared, String)) -> Nil,
) -> Nil {
  case resolve(), remaining {
    Ok(Some(shared)), _ -> done(Ok(shared))
    Ok(None), n if n <= 1 ->
      done(Error("ensure: no channel handle appeared under the field"))
    Error(reason), n if n <= 1 -> done(Error(reason))
    _, _ ->
      schedule(
        fn() { resolve_js(resolve, schedule, remaining - 1, done) },
        retry_milliseconds,
      )
  }
}

@target(erlang)
@internal
pub fn await_synced_beam(is_synced: fn() -> Bool) -> Result(Nil, String) {
  wait_beam(is_synced, attempts)
}

@target(erlang)
fn wait_beam(is_synced: fn() -> Bool, remaining: Int) -> Result(Nil, String) {
  case is_synced(), remaining <= 0 {
    True, _ -> Ok(Nil)
    False, True ->
      Error("ensure: timed out waiting for document synchronization")
    False, False -> {
      process.sleep(retry_milliseconds)
      wait_beam(is_synced, remaining - 1)
    }
  }
}

@target(erlang)
@internal
pub fn resolve_with_retry_beam(
  resolve: fn() -> Result(Option(shared), String),
) -> Result(shared, String) {
  resolve_beam(resolve, attempts)
}

@target(erlang)
fn resolve_beam(
  resolve: fn() -> Result(Option(shared), String),
  remaining: Int,
) -> Result(shared, String) {
  case resolve(), remaining {
    Ok(Some(shared)), _ -> Ok(shared)
    Ok(None), n if n <= 1 ->
      Error("ensure: no channel handle appeared under the field")
    Error(reason), n if n <= 1 -> Error(reason)
    _, _ -> {
      process.sleep(retry_milliseconds)
      resolve_beam(resolve, remaining - 1)
    }
  }
}
