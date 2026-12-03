//// The splitting iterator that Quill Delta compose and transform use.

import gleam/int
import gleam/result
import watershed/json_ot.{type JsonValue}
import watershed/rich_text_ot/attribute_map.{type Attributes}
import watershed/rich_text_ot/utf16

pub type Operation {
  InsertText(String, Attributes)
  InsertEmbed(JsonValue, Attributes)
  Delete(Int)
  Retain(Int, Attributes)
}

pub type Kind {
  Insert
  DeleteKind
  RetainKind
}

pub type IteratorError {
  SplitBoundary(offset: Int)
}

pub type Iterator {
  Iterator(operations: List(Operation), offset: Int)
}

pub fn new(operations: List(Operation)) -> Iterator {
  Iterator(operations, 0)
}

pub fn has_next(iterator: Iterator) -> Bool {
  let Iterator(operations, _) = iterator
  operations != []
}

pub fn peek_kind(iterator: Iterator) -> Kind {
  let Iterator(operations, _) = iterator
  case operations {
    [Delete(_), ..] -> DeleteKind
    [Retain(_, _), ..] -> RetainKind
    [InsertText(_, _), ..] -> Insert
    [InsertEmbed(_, _), ..] -> Insert
    [] -> RetainKind
  }
}

/// The length that is left in the operation at the front. The result is
/// `Error(Nil)` when the iterator holds no operation.
pub fn peek_length(iterator: Iterator) -> Result(Int, Nil) {
  let Iterator(operations, offset) = iterator
  case operations {
    [] -> Error(Nil)
    [operation, ..] -> Ok(length(operation) - offset)
  }
}

pub fn take(
  iterator: Iterator,
  requested: Int,
) -> Result(#(Operation, Iterator), IteratorError) {
  let Iterator(operations, offset) = iterator
  case operations {
    [] -> Ok(#(Retain(requested, attribute_map.empty()), iterator))
    [operation, ..rest] -> {
      let available = length(operation) - offset
      let amount = int.min(requested, available)
      let next = case amount == available {
        True -> Iterator(rest, 0)
        False -> Iterator(operations, offset + amount)
      }
      split(operation, offset, amount)
      |> result.map(fn(part) { #(part, next) })
    }
  }
}

pub fn length(operation: Operation) -> Int {
  case operation {
    InsertText(text, _) -> utf16.length(text)
    InsertEmbed(_, _) -> 1
    Delete(amount) -> amount
    Retain(amount, _) -> amount
  }
}

pub fn attributes(operation: Operation) -> Attributes {
  case operation {
    InsertText(_, attributes)
    | InsertEmbed(_, attributes)
    | Retain(_, attributes) -> attributes
    Delete(_) -> attribute_map.empty()
  }
}

fn split(
  operation: Operation,
  offset: Int,
  amount: Int,
) -> Result(Operation, IteratorError) {
  case operation {
    InsertText(text, attributes) -> {
      utf16.slice(text, offset, amount)
      |> result.map(InsertText(_, attributes))
      |> result.map_error(fn(_) { SplitBoundary(offset + amount) })
    }
    InsertEmbed(value, attributes) -> Ok(InsertEmbed(value, attributes))
    Delete(_) -> Ok(Delete(amount))
    Retain(_, attributes) -> Ok(Retain(amount, attributes))
  }
}
