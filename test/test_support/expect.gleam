//// Pipeline assertions shared by the kernel and runtime suites.
//// Native assertions retain operand diagnostics in Penlight.

import gleam/option.{type Option, Some}

pub fn to_equal(actual: a, expected expected: a) -> Nil {
  assert actual == expected
}

pub fn to_not_equal(actual: a, expected expected: a) -> Nil {
  assert actual != expected
}

pub fn to_be_true(actual: Bool) -> Nil {
  assert actual
}

pub fn to_be_false(actual: Bool) -> Nil {
  assert !actual
}

pub fn to_be_ok(actual: Result(a, error)) -> a {
  let assert Ok(value) = actual
  value
}

pub fn to_be_error(actual: Result(a, error)) -> error {
  let assert Error(error) = actual
  error
}

pub fn to_be_some(actual: Option(a)) -> a {
  let assert Some(value) = actual
  value
}
