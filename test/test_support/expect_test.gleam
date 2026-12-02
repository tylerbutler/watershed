import gleam/list
import gleam/option.{None, Some}
import penlight/testing
import test_support/expect

pub fn pipeline_assertions_preserve_unwrapped_values_test() -> Nil {
  42 |> expect.to_equal(expected: 42)
  42 |> expect.to_not_equal(expected: 0)
  True |> expect.to_be_true()
  False |> expect.to_be_false()
  assert expect.to_be_ok(Ok(42)) == 42
  assert expect.to_be_error(Error("rejected")) == "rejected"
  assert expect.to_be_some(Some(42)) == 42
}

pub fn pipeline_assertions_reject_mismatches_test() -> Nil {
  list.each(
    [
      fn() { expect.to_equal(1, 2) },
      fn() { expect.to_not_equal(1, 1) },
      fn() { expect.to_be_true(False) },
      fn() { expect.to_be_false(True) },
      fn() { expect.to_be_ok(Error("rejected")) },
      fn() { expect.to_be_error(Ok(Nil)) },
      fn() { expect.to_be_some(None) },
    ],
    fn(check) {
      let assert Error(_) = testing.capture(check)
      Nil
    },
  )
}
