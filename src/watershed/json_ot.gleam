//// A supported subset of `ottypes/json0` (`lib/json0.js`), the JSON operational
//// transform (OT) algebra. It contains an inspectable JSON value model with
//// `apply`, `transform` (TP1), `compose`, and `invert`. There is no process
//// and no state. The stateful client kernel that runs on the watershed
//// sequencer is in `json_ot_kernel`.
////
//// A note on the model: the reference type stores a component as a JavaScript
//// object with independent optional fields (`oi`, `od`, `li`, `ld`, `lm`,
//// `na`, and `t` with `o`). Its transform matrix branches on the fields that
//// are present: a replace is `oi` with `od`, and a list replace is `li` with
//// `ld`. This port uses a `Component` record with the same fields under full
//// names (`object_insert`, `object_delete`, `list_insert`, `list_delete`,
//// `list_move`), and not a sum type of one edit each, so that the port stays
//// mechanical and correct for TP1.
////
//// The members of an object stay sorted by key, so structural equality (`==`)
//// is a valid convergence oracle. This port does not model the old `si` and
//// `sd` string operations. Use the `text0` subtype (`t` with `o`) instead, the
//// same as current json0 usage.
////
//// Numeric-add (`na`) instructions are unsupported. Replace numeric values
//// with object, list, or root replacement operations instead. Text0 offsets
//// use UTF-16 code units. An edit must not split a surrogate pair.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode.{type Decoder}
import gleam/float
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import watershed/rich_text_ot/utf16

// ─────────────────────────────────────────────────────────────────────────────
// JSON value model
// ─────────────────────────────────────────────────────────────────────────────

/// An inspectable JSON value. The members of a `VObject` value always stay
/// sorted by key, so `==` is canonical equality, which does not depend on the
/// order.
pub type JsonValue {
  VNull
  VBool(Bool)
  VNumber(Number)
  VString(String)
  VArray(List(JsonValue))
  VObject(List(#(String, JsonValue)))
}

/// A JSON number keeps the difference between an integer and a float that the
/// wire codec makes.
pub type Number {
  NInt(Int)
  NFloat(Float)
}

/// One step of a JSON pointer: an object member or an array position.
pub type PathKey {
  Key(String)
  Index(Int)
}

/// One component of a json0 operation: a path with the edit fields that are
/// set. A component sets one family of fields at most. There are two deliberate
/// exceptions: `object_insert` with `object_delete` is an object replace, and
/// `list_insert` with `list_delete` is a list replace.
pub type Component {
  Component(
    path: List(PathKey),
    object_insert: Option(JsonValue),
    object_delete: Option(JsonValue),
    list_insert: Option(JsonValue),
    list_delete: Option(JsonValue),
    list_move: Option(Int),
    /// Retained to identify unsupported direct or saved numeric-add instructions.
    na: Option(Number),
    subtype: Option(#(String, JsonValue)),
  )
}

/// An operation is an ordered list of components.
pub type Operation =
  List(Component)

pub type Side {
  Lft
  Rgt
}

pub type OtError {
  BadPath(detail: String)
  BadValue(detail: String)
  UnknownSubtype(name: String)
  UnsupportedInstruction(name: String)
  MalformedComponent(detail: String)
}

// ─────────────────────────────────────────────────────────────────────────────
// Component constructors (keep call sites readable)
// ─────────────────────────────────────────────────────────────────────────────

fn empty(path: List(PathKey)) -> Component {
  Component(
    path: path,
    object_insert: None,
    object_delete: None,
    list_insert: None,
    list_delete: None,
    list_move: None,
    na: None,
    subtype: None,
  )
}

pub fn object_insert(path: List(PathKey), value: JsonValue) -> Component {
  Component(..empty(path), object_insert: Some(value))
}

pub fn object_delete(path: List(PathKey), value: JsonValue) -> Component {
  Component(..empty(path), object_delete: Some(value))
}

pub fn object_replace(
  path: List(PathKey),
  old: JsonValue,
  new: JsonValue,
) -> Component {
  Component(..empty(path), object_delete: Some(old), object_insert: Some(new))
}

pub fn list_insert(path: List(PathKey), value: JsonValue) -> Component {
  Component(..empty(path), list_insert: Some(value))
}

pub fn list_delete(path: List(PathKey), value: JsonValue) -> Component {
  Component(..empty(path), list_delete: Some(value))
}

pub fn list_replace(
  path: List(PathKey),
  old: JsonValue,
  new: JsonValue,
) -> Component {
  Component(..empty(path), list_delete: Some(old), list_insert: Some(new))
}

pub fn list_move(path: List(PathKey), to: Int) -> Component {
  Component(..empty(path), list_move: Some(to))
}

pub fn subtype_component(
  path: List(PathKey),
  name: String,
  operation: JsonValue,
) -> Component {
  Component(..empty(path), subtype: Some(#(name, operation)))
}

// ─────────────────────────────────────────────────────────────────────────────
// Object helpers (maintain sorted-by-key invariant)
// ─────────────────────────────────────────────────────────────────────────────

fn object_set(
  members: List(#(String, JsonValue)),
  key: String,
  value: JsonValue,
) -> List(#(String, JsonValue)) {
  let without = list.filter(members, fn(pair) { pair.0 != key })
  insert_sorted(without, key, value)
}

// canonical_json imports this module, so its comparator cannot be imported here.
fn compare_keys(left: String, right: String) -> order.Order {
  bit_array.compare(<<left:utf8>>, <<right:utf8>>)
}

fn insert_sorted(
  members: List(#(String, JsonValue)),
  key: String,
  value: JsonValue,
) -> List(#(String, JsonValue)) {
  case members {
    [] -> [#(key, value)]
    [first, ..rest] ->
      case compare_keys(key, first.0) {
        order.Lt -> [#(key, value), first, ..rest]
        _ -> [first, ..insert_sorted(rest, key, value)]
      }
  }
}

fn object_remove(
  members: List(#(String, JsonValue)),
  key: String,
) -> List(#(String, JsonValue)) {
  list.filter(members, fn(pair) { pair.0 != key })
}

// ─────────────────────────────────────────────────────────────────────────────
// Operation validation
// ─────────────────────────────────────────────────────────────────────────────

/// Validate instructions without a document snapshot. Numeric-add instructions
/// are unsupported, including zero. Document values can still be numbers.
pub fn validate_operation(operation: Operation) -> Result(Nil, OtError) {
  use _ <- result.try(list.try_map(operation, validate_component))
  Ok(Nil)
}

fn validate_component(c: Component) -> Result(Nil, OtError) {
  let families =
    [
      c.object_insert != None || c.object_delete != None,
      c.list_insert != None || c.list_delete != None,
      c.list_move != None,
      c.na != None,
      c.subtype != None,
    ]
    |> list.filter(fn(present) { present })
    |> list.length
  use _ <- result.try(case families == 1 {
    True -> Ok(Nil)
    False ->
      Error(MalformedComponent("component must set one instruction family"))
  })
  use _ <- result.try(case c.na {
    Some(_) -> Error(UnsupportedInstruction("na"))
    None -> Ok(Nil)
  })
  use _ <- result.try(
    case
      list.any(c.path, fn(key) {
        case key {
          Index(index) -> index < 0
          Key(_) -> False
        }
      })
    {
      True -> Error(BadPath("list index cannot be negative"))
      False -> Ok(Nil)
    },
  )
  use _ <- result.try(
    case c.list_insert != None || c.list_delete != None || c.list_move != None {
      True ->
        case list.last(c.path) {
          Ok(Index(_)) -> Ok(Nil)
          _ ->
            Error(MalformedComponent("list instruction requires an index path"))
        }
      False -> Ok(Nil)
    },
  )
  use _ <- result.try(case c.list_move {
    Some(to) if to < 0 ->
      Error(BadPath("list move destination cannot be negative"))
    _ -> Ok(Nil)
  })
  case c.subtype {
    Some(#("text0", operation)) -> {
      use _ <- result.try(text0_parse_operation(operation))
      Ok(Nil)
    }
    Some(#(name, _)) -> Error(UnknownSubtype(name))
    None -> Ok(Nil)
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// apply
// ─────────────────────────────────────────────────────────────────────────────

/// Apply a full operation to a document, one component at a time. This is the
/// `apply` function of json0.
pub fn apply(
  document: JsonValue,
  operation: Operation,
) -> Result(JsonValue, OtError) {
  use _ <- result.try(validate_operation(operation))
  list.try_fold(operation, document, apply_component)
}

fn apply_component(
  document: JsonValue,
  component: Component,
) -> Result(JsonValue, OtError) {
  case split_last(component.path) {
    // An empty path names the document itself.
    Error(Nil) -> edit_root(document, component)
    Ok(#(parent_path, last)) ->
      update_at(document, parent_path, fn(container) {
        edit_in_container(container, last, component)
      })
  }
}

/// Split the last key from a path. The result is `Error(Nil)` for an empty
/// path, because an empty path has no last key.
fn split_last(path: List(PathKey)) -> Result(#(List(PathKey), PathKey), Nil) {
  case list.reverse(path) {
    [] -> Error(Nil)
    [last, ..reversed_init] -> Ok(#(list.reverse(reversed_init), last))
  }
}

/// A functional update. Follow `path` into `document`, and replace the
/// sub-value at the end of that path with `f(sub)`.
fn update_at(
  document: JsonValue,
  path: List(PathKey),
  f: fn(JsonValue) -> Result(JsonValue, OtError),
) -> Result(JsonValue, OtError) {
  case path {
    [] -> f(document)
    [Key(key), ..rest] ->
      case document {
        VObject(members) ->
          case list.key_find(members, key) {
            Ok(child) ->
              update_at(child, rest, f)
              |> result.map(fn(updated) {
                VObject(object_set(members, key, updated))
              })
            Error(Nil) -> Error(BadPath("object key not found: " <> key))
          }
        VNull | VBool(_) | VNumber(_) | VString(_) | VArray(_) ->
          Error(BadPath("expected object at path step " <> key))
      }
    [Index(index), ..rest] ->
      case document {
        VArray(items) ->
          case element_at(items, index) {
            Ok(child) ->
              update_at(child, rest, f)
              |> result.map(fn(updated) {
                VArray(list_set(items, index, updated))
              })
            Error(_) ->
              Error(BadPath("list index out of range: " <> int.to_string(index)))
          }
        VNull | VBool(_) | VNumber(_) | VString(_) | VObject(_) ->
          Error(BadPath("expected array at path step " <> int.to_string(index)))
      }
  }
}

/// Apply an edit whose path is empty. Such an edit targets the root of the
/// document.
fn edit_root(document: JsonValue, c: Component) -> Result(JsonValue, OtError) {
  use _ <- result.try(check_preimage(document, c.object_delete))
  case c {
    Component(object_insert: Some(value), ..) -> Ok(value)
    Component(na: Some(_), ..) -> Error(UnsupportedInstruction("na"))
    Component(subtype: Some(#(name, sub_operation)), ..) ->
      apply_subtype(name, document, sub_operation)
    Component(object_delete: Some(_), ..) -> Ok(VNull)
    Component(
      object_insert: None,
      na: None,
      subtype: None,
      object_delete: None,
      ..,
    ) -> Error(BadValue("invalid or missing instruction at root"))
  }
}

fn check_preimage(
  actual: JsonValue,
  preimage: Option(JsonValue),
) -> Result(Nil, OtError) {
  case preimage {
    None -> Ok(Nil)
    Some(expected) ->
      case preimages_equal(actual, expected) {
        True -> Ok(Nil)
        False ->
          Error(BadValue("delete preimage does not match the document value"))
      }
  }
}

fn preimages_equal(actual: JsonValue, expected: JsonValue) -> Bool {
  case actual, expected {
    VNumber(NInt(integer)), VNumber(NFloat(number))
    | VNumber(NFloat(number)), VNumber(NInt(integer))
    ->
      // Convert the float to an exact integer. Do not round the integer.
      float.floor(number) == number && float.truncate(number) == integer
    VArray(left), VArray(right) ->
      list.length(left) == list.length(right)
      && list.all(list.zip(left, right), fn(pair) {
        preimages_equal(pair.0, pair.1)
      })
    VObject(left), VObject(right) -> {
      case list.length(left) == list.length(right) {
        False -> False
        True -> {
          // Keep the first value for a key, as list.key_find does.
          let right = dict.from_list(list.reverse(right))
          list.all(left, fn(member) {
            case dict.get(right, member.0) {
              Ok(value) -> preimages_equal(member.1, value)
              Error(_) -> False
            }
          })
        }
      }
    }
    _, _ -> actual == expected
  }
}

/// Apply an edit at `key` in `container`, which is the parent of the edit.
fn edit_in_container(
  container: JsonValue,
  key: PathKey,
  c: Component,
) -> Result(JsonValue, OtError) {
  case key {
    Key(member_key) -> edit_object_member(container, member_key, c)
    Index(index) -> edit_list_element(container, index, c)
  }
}

fn edit_object_member(
  container: JsonValue,
  key: String,
  c: Component,
) -> Result(JsonValue, OtError) {
  case container {
    VObject(members) -> {
      use _ <- result.try(case c.object_delete {
        None -> Ok(Nil)
        Some(_) ->
          case list.key_find(members, key) {
            Ok(actual) -> check_preimage(actual, c.object_delete)
            Error(_) -> Error(BadPath("object key not found: " <> key))
          }
      })
      case c {
        Component(object_insert: Some(value), ..) ->
          Ok(VObject(object_set(members, key, value)))
        Component(object_delete: Some(_), ..) ->
          Ok(VObject(object_remove(members, key)))
        Component(na: Some(_), ..) -> Error(UnsupportedInstruction("na"))
        Component(subtype: Some(#(name, sub_operation)), ..) ->
          edit_member_value(members, key, fn(v) {
            apply_subtype(name, v, sub_operation)
          })
        Component(
          object_insert: None,
          object_delete: None,
          na: None,
          subtype: None,
          ..,
        ) -> Error(BadValue("invalid object edit at key " <> key))
      }
    }
    VNull | VBool(_) | VNumber(_) | VString(_) | VArray(_) ->
      Error(BadPath("expected object for key " <> key))
  }
}

fn edit_member_value(
  members: List(#(String, JsonValue)),
  key: String,
  f: fn(JsonValue) -> Result(JsonValue, OtError),
) -> Result(JsonValue, OtError) {
  case list.key_find(members, key) {
    Ok(value) ->
      f(value)
      |> result.map(fn(updated) { VObject(object_set(members, key, updated)) })
    Error(Nil) -> Error(BadPath("object key not found: " <> key))
  }
}

fn edit_list_element(
  container: JsonValue,
  index: Int,
  c: Component,
) -> Result(JsonValue, OtError) {
  case container {
    VArray(items) -> {
      use _ <- result.try(case c.list_delete {
        None -> Ok(Nil)
        Some(_) ->
          case element_at(items, index) {
            Ok(actual) -> check_preimage(actual, c.list_delete)
            Error(_) -> Error(BadPath("list index out of range"))
          }
      })
      case c {
        // List replace
        Component(list_insert: Some(value), list_delete: Some(_), ..) ->
          case element_at(items, index) {
            Ok(_) -> Ok(VArray(list_set(items, index, value)))
            Error(_) -> Error(BadPath("list replace out of range"))
          }
        // List insert
        Component(list_insert: Some(value), ..) ->
          case index >= 0 && index <= list.length(items) {
            True -> Ok(VArray(list_insert_at(items, index, value)))
            False -> Error(BadPath("list insert out of range"))
          }
        // List delete
        Component(list_delete: Some(_), ..) ->
          case list_delete_at(items, index) {
            Ok(updated) -> Ok(VArray(updated))
            Error(_) -> Error(BadPath("list delete out of range"))
          }
        // List move
        Component(list_move: Some(to), ..) ->
          case list_move_element(items, index, to) {
            Ok(updated) -> Ok(VArray(updated))
            Error(_) -> Error(BadPath("list move out of range"))
          }
        Component(na: Some(_), ..) -> Error(UnsupportedInstruction("na"))
        Component(subtype: Some(#(name, sub_operation)), ..) ->
          edit_element_value(items, index, fn(v) {
            apply_subtype(name, v, sub_operation)
          })
        Component(
          list_insert: None,
          list_delete: None,
          list_move: None,
          na: None,
          subtype: None,
          ..,
        ) -> Error(BadValue("invalid list edit"))
      }
    }
    VNull | VBool(_) | VNumber(_) | VString(_) | VObject(_) ->
      Error(BadPath("expected array for index"))
  }
}

fn edit_element_value(
  items: List(JsonValue),
  index: Int,
  f: fn(JsonValue) -> Result(JsonValue, OtError),
) -> Result(JsonValue, OtError) {
  case element_at(items, index) {
    Ok(value) ->
      f(value)
      |> result.map(fn(updated) { VArray(list_set(items, index, updated)) })
    Error(_) -> Error(BadPath("list index out of range"))
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// List helpers
// ─────────────────────────────────────────────────────────────────────────────

fn list_set(
  items: List(JsonValue),
  index: Int,
  value: JsonValue,
) -> List(JsonValue) {
  list.index_map(items, fn(item, i) {
    case i == index {
      True -> value
      False -> item
    }
  })
}

fn list_insert_at(
  items: List(JsonValue),
  index: Int,
  value: JsonValue,
) -> List(JsonValue) {
  let #(before, after) = list.split(items, index)
  list.append(before, [value, ..after])
}

fn list_delete_at(
  items: List(JsonValue),
  index: Int,
) -> Result(List(JsonValue), Nil) {
  case element_at(items, index) {
    Ok(_) -> {
      let #(before, after) = list.split(items, index)
      case after {
        [_, ..rest] -> Ok(list.append(before, rest))
        [] -> Error(Nil)
      }
    }
    Error(_) -> Error(Nil)
  }
}

fn list_move_element(
  items: List(JsonValue),
  from: Int,
  to: Int,
) -> Result(List(JsonValue), Nil) {
  use _ <- result.try(
    case
      from >= 0
      && from < list.length(items)
      && to >= 0
      && to < list.length(items)
    {
      True -> Ok(Nil)
      False -> Error(Nil)
    },
  )
  case from == to {
    True -> Ok(items)
    False ->
      case element_at(items, from) {
        Ok(element) ->
          case list_delete_at(items, from) {
            Ok(without) -> Ok(list_insert_at(without, to, element))
            Error(_) -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Path arithmetic (transform helpers)
// ─────────────────────────────────────────────────────────────────────────────

/// A subtype operation reaches one step deeper than its explicit path.
fn adjusted_length(c: Component) -> Int {
  let extra = case c.subtype {
    None -> 0
    Some(_) -> 1
  }
  list.length(c.path) + extra
}

/// The `commonLengthForOps(a, b)` function of json0. The result is the length
/// of the shared operand prefix, or `Error(Nil)`, which is `null` in json0.
/// `Ok(-1)` is the case where `a` reaches the root.
fn common_length(a: Component, b: Component) -> Result(Int, Nil) {
  let a_length = adjusted_length(a)
  let b_length = adjusted_length(b)
  case a_length == 0 {
    True -> Ok(-1)
    False ->
      case b_length == 0 {
        True -> Error(Nil)
        False -> common_loop(a.path, b.path, 0, a_length - 1, b_length - 1)
      }
  }
}

fn common_loop(
  a_path: List(PathKey),
  b_path: List(PathKey),
  index: Int,
  a_length: Int,
  b_length: Int,
) -> Result(Int, Nil) {
  case index >= a_length {
    True -> Ok(a_length)
    False ->
      case index >= b_length {
        True -> Error(Nil)
        False ->
          case path_key_at(a_path, index) == path_key_at(b_path, index) {
            True -> common_loop(a_path, b_path, index + 1, a_length, b_length)
            False -> Error(Nil)
          }
      }
  }
}

/// The path key at `index`. The result is `Error(Nil)` for a negative index
/// and for an index past the end of the path.
fn path_key_at(path: List(PathKey), index: Int) -> Result(PathKey, Nil) {
  element_at(path, index)
}

/// The element at `index`. `gleam/list` has no indexed read, so this module
/// walks the list. The result is `Error(Nil)` for a negative index and for an
/// index past the end of the list.
fn element_at(items: List(a), index: Int) -> Result(a, Nil) {
  case items, index {
    _, _ if index < 0 -> Error(Nil)
    [], _ -> Error(Nil)
    [first, ..], 0 -> Ok(first)
    [_, ..rest], _ -> element_at(rest, index - 1)
  }
}

/// The numeric index value at position `i`. The list branches use this
/// function only. It returns a sentinel value for a position that is not an
/// index or is out of range. Those branches never read that sentinel.
fn index_at(path: List(PathKey), i: Int) -> Int {
  case path_key_at(path, i) {
    Ok(Index(n)) -> n
    Ok(Key(_)) | Error(Nil) -> -999_999
  }
}

fn map_path_at(
  path: List(PathKey),
  i: Int,
  f: fn(PathKey) -> PathKey,
) -> List(PathKey) {
  list.index_map(path, fn(pk, j) {
    case j == i {
      True -> f(pk)
      False -> pk
    }
  })
}

fn bump_index_at(path: List(PathKey), i: Int, delta: Int) -> List(PathKey) {
  map_path_at(path, i, fn(pk) {
    case pk {
      Index(n) -> Index(n + delta)
      Key(_) -> pk
    }
  })
}

fn set_index_at(path: List(PathKey), i: Int, value: Int) -> List(PathKey) {
  map_path_at(path, i, fn(_) { Index(value) })
}

// ─────────────────────────────────────────────────────────────────────────────
// compose-append (json0 `append`): merges adjacent same-path components
// ─────────────────────────────────────────────────────────────────────────────

fn append(dest: Operation, c: Component) -> Operation {
  case split_last_component(dest) {
    Error(Nil) -> [c]
    Ok(#(init, last)) ->
      case last.path == c.path {
        False -> list.append(dest, [c])
        True ->
          case merge_pair(last, c) {
            MergeReplace(new_last) -> list.append(init, [new_last])
            MergeDropBoth -> init
            KeepDest -> dest
            NoMerge -> list.append(dest, [c])
          }
      }
  }
}

type Merge {
  MergeReplace(Component)
  MergeDropBoth
  KeepDest
  NoMerge
}

fn merge_pair(last: Component, c: Component) -> Merge {
  case last, c {
    // list insert immediately followed by its delete → noop / drop the insert
    Component(list_insert: Some(last_value), ..),
      Component(list_insert: None, list_delete: Some(component_delete), ..)
      if component_delete == last_value
    ->
      case last.list_delete {
        Some(_) -> MergeReplace(Component(..last, list_insert: None))
        None -> MergeDropBoth
      }
    // object delete then insert → replace
    Component(object_delete: Some(_), object_insert: None, ..),
      Component(
        object_insert: Some(component_insert_value),
        object_delete: None,
        ..,
      )
    ->
      MergeReplace(
        Component(..last, object_insert: Some(component_insert_value)),
      )
    // object insert then delete/replace → merge
    Component(object_insert: Some(_), ..), Component(object_delete: Some(_), ..)
    ->
      case c.object_insert, last.object_delete {
        Some(component_insert_value), _ ->
          MergeReplace(
            Component(..last, object_insert: Some(component_insert_value)),
          )
        None, Some(_) -> MergeReplace(Component(..last, object_insert: None))
        None, None -> MergeDropBoth
      }
    // list move onto its own position → drop
    _, Component(list_move: Some(target), ..) ->
      case last_index_of(c.path) == Ok(target) {
        True -> KeepDest
        False -> NoMerge
      }
    _, _ -> NoMerge
  }
}

fn last_index_of(path: List(PathKey)) -> Result(Int, Nil) {
  case list.last(path) {
    Ok(Index(n)) -> Ok(n)
    Ok(Key(_)) | Error(Nil) -> Error(Nil)
  }
}

fn split_last_component(
  operation: Operation,
) -> Result(#(Operation, Component), Nil) {
  case list.reverse(operation) {
    [] -> Error(Nil)
    [last, ..reversed_init] -> Ok(#(list.reverse(reversed_init), last))
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// transform (TP1) — json0 `transformComponent` + `bootstrapTransform`
// ─────────────────────────────────────────────────────────────────────────────

/// Transform `operation` so that it applies after `other`. `side` breaks a tie,
/// and it is the `left` and `right` pair of json0. The TP1 property holds: for
/// any concurrent pair, `apply(apply(d,a), transform(b,a,Rgt)) ==
/// apply(apply(d,b), transform(a,b,Lft))`.
pub fn transform(
  operation: Operation,
  other: Operation,
  side: Side,
) -> Result(Operation, OtError) {
  use _ <- result.try(validate_operation(operation))
  use _ <- result.try(validate_operation(other))
  case other {
    [] -> Ok(operation)
    _ ->
      case operation, other {
        [a], [b] -> transform_component_into([], a, b, side)
        _, _ ->
          case side {
            Lft ->
              transform_x(operation, other) |> result.map(fn(pair) { pair.0 })
            Rgt ->
              transform_x(other, operation) |> result.map(fn(pair) { pair.1 })
          }
      }
  }
}

fn transform_component_into(
  dest: Operation,
  c: Component,
  other: Component,
  side: Side,
) -> Result(Operation, OtError) {
  use to_append <- result.try(transform_component(c, other, side))
  Ok(list.fold(to_append, dest, append))
}

/// The `transformX` function of json0. It cross-transforms two operations in N²
/// steps, and it returns `#(leftOp', rightOp')`.
fn transform_x(
  left_operation: Operation,
  right_operation: Operation,
) -> Result(#(Operation, Operation), OtError) {
  do_transform_x(right_operation, left_operation, [])
}

fn do_transform_x(
  right_operation: Operation,
  left_operation: Operation,
  new_right: Operation,
) -> Result(#(Operation, Operation), OtError) {
  case right_operation {
    [] -> Ok(#(left_operation, new_right))
    [right_c, ..rest_right] -> {
      use #(new_left, new_right2) <- result.try(inner_loop(
        left_operation,
        right_c,
        [],
        new_right,
      ))
      do_transform_x(rest_right, new_left, new_right2)
    }
  }
}

fn inner_loop(
  left_remaining: Operation,
  right_c: Component,
  new_left: Operation,
  new_right: Operation,
) -> Result(#(Operation, Operation), OtError) {
  case left_remaining {
    [] -> Ok(#(new_left, append(new_right, right_c)))
    [l, ..rest] -> {
      use new_left2 <- result.try(transform_component_into(
        new_left,
        l,
        right_c,
        Lft,
      ))
      use next_c <- result.try(transform_component(right_c, l, Rgt))
      case next_c {
        [single] -> inner_loop(rest, single, new_left2, new_right)
        [] -> Ok(#(list.fold(rest, new_left2, append), new_right))
        multi -> {
          use #(p0, p1) <- result.try(transform_x(rest, multi))
          Ok(#(
            list.fold(p0, new_left2, append),
            list.fold(p1, new_right, append),
          ))
        }
      }
    }
  }
}

/// The `transformComponent` function of json0. It transforms one component `c`
/// past one `other` component, and it returns the 0, 1, or 2 components to
/// append to the result.
fn transform_component(
  c: Component,
  other: Component,
  side: Side,
) -> Result(List(Component), OtError) {
  let c_path_length = adjusted_length(c)
  let other_len = adjusted_length(other)
  let common = common_length(other, c)
  let common2 = common_length(c, other)
  use c <- result.try(apply_preimage(
    c,
    other,
    common2,
    c_path_length,
    other_len,
  ))
  case common {
    Error(Nil) -> Ok([c])
    Ok(common) ->
      transform_matrix(c, other, side, common, c_path_length, other_len)
  }
}

/// If `c` deletes a subtree that `other` edits, add the edit of `other` to the
/// stored pre-image. `invert` thus stays exact. This is the `common2` block of
/// json0.
fn apply_preimage(
  c: Component,
  other: Component,
  common2: Result(Int, Nil),
  c_path_length: Int,
  other_len: Int,
) -> Result(Component, OtError) {
  case common2 {
    Error(Nil) -> Ok(c)
    Ok(k) ->
      case
        other_len > c_path_length
        && path_key_at(c.path, k) == path_key_at(other.path, k)
      {
        False -> Ok(c)
        True -> {
          let oc =
            Component(..other, path: list.drop(other.path, c_path_length))
          case c.list_delete, c.object_delete {
            Some(ldv), _ ->
              apply(ldv, [oc])
              |> result.map(fn(v) { Component(..c, list_delete: Some(v)) })
            None, Some(odv) ->
              apply(odv, [oc])
              |> result.map(fn(v) { Component(..c, object_delete: Some(v)) })
            None, None -> Ok(c)
          }
        }
      }
  }
}

fn transform_matrix(
  c: Component,
  other: Component,
  side: Side,
  common: Int,
  c_path_length: Int,
  other_len: Int,
) -> Result(List(Component), OtError) {
  let common_operand = c_path_length == other_len
  case other {
    Component(subtype: Some(#(oname, other_operation)), ..) ->
      transform_other_subtype(c, oname, other_operation, side)
    Component(na: Some(_), ..) -> Error(UnsupportedInstruction("na"))
    Component(list_insert: Some(_), list_delete: Some(_), ..) ->
      Ok(list_replace_branch(c, other, side, common, common_operand))
    Component(list_insert: Some(_), ..) ->
      Ok(other_li_branch(c, other, common, common_operand, side))
    Component(list_delete: Some(_), ..) ->
      Ok(other_ld_branch(
        c,
        other,
        common,
        common_operand,
        c_path_length,
        other_len,
      ))
    Component(list_move: Some(_), ..) ->
      Ok(other_lm_branch(
        c,
        other,
        common,
        common_operand,
        c_path_length,
        other_len,
        side,
      ))
    Component(object_insert: Some(_), object_delete: Some(_), ..) ->
      Ok(other_oreplace_branch(c, other, common, common_operand, side))
    Component(object_insert: Some(_), ..) ->
      Ok(other_oi_branch(c, other, common, common_operand, side))
    Component(object_delete: Some(_), ..) ->
      Ok(other_od_branch(c, other, common, common_operand))
    Component(
      subtype: None,
      na: None,
      list_insert: None,
      list_delete: None,
      list_move: None,
      object_insert: None,
      object_delete: None,
      ..,
    ) -> Ok([c])
  }
}

fn transform_other_subtype(
  c: Component,
  oname: String,
  other_operation: JsonValue,
  side: Side,
) -> Result(List(Component), OtError) {
  case is_known_subtype(oname) {
    False -> Ok([c])
    True ->
      case c.subtype {
        Some(#(cname, component_operation)) if cname == oname -> {
          use transformed <- result.try(subtype_transform(
            oname,
            component_operation,
            other_operation,
            side,
          ))
          case is_empty_subtype_operation(transformed) {
            True -> Ok([])
            False -> Ok([Component(..c, subtype: Some(#(oname, transformed)))])
          }
        }
        Some(#(_, _)) -> Ok([c])
        None -> Ok([c])
      }
  }
}

fn list_replace_branch(
  c: Component,
  other: Component,
  side: Side,
  common: Int,
  common_operand: Bool,
) -> List(Component) {
  case path_key_at(other.path, common) == path_key_at(c.path, common) {
    False -> [c]
    True ->
      case common_operand {
        False -> []
        True ->
          case c.list_delete {
            None -> [c]
            Some(_) ->
              case c.list_insert, side {
                Some(_), Lft -> [Component(..c, list_delete: other.list_insert)]
                _, _ -> []
              }
          }
      }
  }
}

fn other_li_branch(
  c: Component,
  other: Component,
  common: Int,
  common_operand: Bool,
  side: Side,
) -> List(Component) {
  let o_idx = index_at(other.path, common)
  let c_idx = index_at(c.path, common)
  let same = path_key_at(c.path, common) == path_key_at(other.path, common)
  let c1 = case c.list_insert, c.list_delete, common_operand, same {
    Some(_), None, True, True ->
      case side {
        Rgt -> Component(..c, path: bump_index_at(c.path, common, 1))
        Lft -> c
      }
    _, _, _, _ ->
      case o_idx <= c_idx {
        True -> Component(..c, path: bump_index_at(c.path, common, 1))
        False -> c
      }
  }
  let c2 = case c1.list_move, common_operand {
    Some(list_move), True ->
      case o_idx <= list_move {
        True -> Component(..c1, list_move: Some(list_move + 1))
        False -> c1
      }
    _, _ -> c1
  }
  [c2]
}

fn other_ld_branch(
  c: Component,
  other: Component,
  common: Int,
  common_operand: Bool,
  c_path_length: Int,
  other_len: Int,
) -> List(Component) {
  let o_idx = index_at(other.path, common)
  let c_idx = index_at(c.path, common)
  let same = path_key_at(c.path, common) == path_key_at(other.path, common)
  let after_lm = case c.list_move, common_operand {
    Some(list_move), True ->
      case same {
        True -> Error(Nil)
        False -> {
          let decremented = case
            o_idx < list_move || { o_idx == list_move && c_idx < list_move }
          {
            True -> list_move - 1
            False -> list_move
          }
          Ok(Component(..c, list_move: Some(decremented)))
        }
      }
    _, _ -> Ok(c)
  }
  case after_lm {
    Error(_) -> []
    Ok(c) ->
      case o_idx < c_idx {
        True -> [Component(..c, path: bump_index_at(c.path, common, -1))]
        False ->
          case same {
            False -> [c]
            True ->
              case other_len < c_path_length {
                True -> []
                False ->
                  case c.list_delete {
                    None -> [c]
                    Some(_) ->
                      case c.list_insert {
                        Some(_) -> [Component(..c, list_delete: None)]
                        None -> []
                      }
                  }
              }
          }
      }
  }
}

fn other_oreplace_branch(
  c: Component,
  other: Component,
  common: Int,
  common_operand: Bool,
  side: Side,
) -> List(Component) {
  case path_key_at(c.path, common) == path_key_at(other.path, common) {
    False -> [c]
    True ->
      case c.object_insert, common_operand {
        Some(_), True ->
          case side {
            Rgt -> []
            Lft -> [Component(..c, object_delete: other.object_insert)]
          }
        _, _ -> []
      }
  }
}

fn other_oi_branch(
  c: Component,
  other: Component,
  common: Int,
  common_operand: Bool,
  side: Side,
) -> List(Component) {
  case path_key_at(c.path, common) == path_key_at(other.path, common) {
    False -> [c]
    True ->
      // `other` inserts a value at a strictly-shallower path than `c`: it just
      // (re)created an ancestor of `c`'s operand, so `c`'s deeper edit is
      // stale and must be dropped. This mirrors the
      // `object_insert+object_delete` (replace) and `object_delete` branches,
      // which both drop `c` when `!common_operand`. Canonical json0 omits this
      // guard because it never generates a deeper concurrent edit from a
      // shared base; watershed's optimistic clients can, so we converge it
      // here rather than emit an inapplicable operation.
      case common_operand {
        False -> []
        True ->
          case c.object_insert, side, other.object_insert {
            Some(_), Lft, Some(oiv) -> [object_delete(c.path, oiv), c]
            Some(_), Rgt, _ -> []
            _, _, _ -> [c]
          }
      }
  }
}

fn other_od_branch(
  c: Component,
  other: Component,
  common: Int,
  common_operand: Bool,
) -> List(Component) {
  case path_key_at(c.path, common) == path_key_at(other.path, common) {
    False -> [c]
    True ->
      case common_operand {
        False -> []
        True ->
          case c.object_insert {
            Some(_) -> [Component(..c, object_delete: None)]
            None -> []
          }
      }
  }
}

fn other_lm_branch(
  c: Component,
  other: Component,
  common: Int,
  common_operand: Bool,
  c_path_length: Int,
  other_len: Int,
  side: Side,
) -> List(Component) {
  let other_from = index_at(other.path, common)
  let other_to = case other.list_move {
    Some(t) -> t
    None -> -999_999
  }
  case c.list_move, c_path_length == other_len {
    Some(to), True -> {
      let from = index_at(c.path, common)
      case other_from == other_to {
        True -> [c]
        False -> lm_vs_lm(c, common, from, to, other_from, other_to, side)
      }
    }
    _, _ ->
      case c.list_insert, c.list_delete, common_operand {
        Some(_), None, True -> {
          let p = index_at(c.path, common)
          let d1 = case p > other_from {
            True -> -1
            False -> 0
          }
          let d2 = case p > other_to {
            True -> 1
            False -> 0
          }
          [Component(..c, path: bump_index_at(c.path, common, d1 + d2))]
        }
        _, _, _ -> {
          let p = index_at(c.path, common)
          case p == other_from {
            True -> [
              Component(..c, path: set_index_at(c.path, common, other_to)),
            ]
            False -> {
              let d1 = case p > other_from {
                True -> -1
                False -> 0
              }
              let d2 = case p > other_to {
                True -> 1
                False ->
                  case p == other_to && other_from > other_to {
                    True -> 1
                    False -> 0
                  }
              }
              [Component(..c, path: bump_index_at(c.path, common, d1 + d2))]
            }
          }
        }
      }
  }
}

fn lm_vs_lm(
  c: Component,
  common: Int,
  from: Int,
  to: Int,
  other_from: Int,
  other_to: Int,
  side: Side,
) -> List(Component) {
  case from == other_from {
    True ->
      case side {
        Rgt -> []
        Lft -> {
          let c1 = Component(..c, path: set_index_at(c.path, common, other_to))
          case from == to {
            True -> [Component(..c1, list_move: Some(other_to))]
            False -> [c1]
          }
        }
      }
    False -> {
      // Step 1: adjust the source index (c.p[common]).
      let a = case from > other_from {
        True -> -1
        False -> 0
      }
      let #(b, lm_from_p) = case from > other_to {
        True -> #(1, 0)
        False ->
          case from == other_to && other_from > other_to {
            True ->
              case from == to {
                True -> #(1, 1)
                False -> #(1, 0)
              }
            False -> #(0, 0)
          }
      }
      let p_delta = a + b
      // Step 2: adjust the destination index (c.list_move).
      let s1 = case to > other_from {
        True -> -1
        False ->
          case to == other_from && to > from {
            True -> -1
            False -> 0
          }
      }
      let s2 = case to > other_to {
        True -> 1
        False ->
          case to == other_to {
            True -> {
              let cond_a = other_to > other_from && to > from
              let cond_b = other_to < other_from && to < from
              case cond_a || cond_b {
                True ->
                  case side {
                    Rgt -> 1
                    Lft -> 0
                  }
                False ->
                  case to > from {
                    True -> 1
                    False ->
                      case to == other_from {
                        True -> -1
                        False -> 0
                      }
                  }
              }
            }
            False -> 0
          }
      }
      let lm_delta = lm_from_p + s1 + s2
      [
        Component(
          ..c,
          path: bump_index_at(c.path, common, p_delta),
          list_move: Some(to + lm_delta),
        ),
      ]
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// invert (json0 `invert`) — powers rollback
// ─────────────────────────────────────────────────────────────────────────────

/// Invert a valid operation. Handle the result before applying the inverse.
/// Apply validates delete preimages, so a valid inverse restores the document.
pub fn invert(operation: Operation) -> Result(Operation, OtError) {
  use _ <- result.try(validate_operation(operation))
  Ok(list.reverse(operation) |> list.map(invert_component))
}

fn invert_component(c: Component) -> Component {
  let base =
    Component(
      ..empty(c.path),
      object_insert: c.object_delete,
      object_delete: c.object_insert,
      list_insert: c.list_delete,
      list_delete: c.list_insert,
      subtype: option.map(c.subtype, fn(pair) {
        #(pair.0, invert_subtype(pair.0, pair.1))
      }),
    )
  case c.list_move {
    None -> base
    Some(target) ->
      case split_last(c.path) {
        // A list move always names a position, so its path is never empty.
        // The arm keeps the base component, because a pure module must not
        // panic.
        Error(Nil) -> base
        Ok(#(parent, last)) -> {
          let last_index = case last {
            Index(index) -> index
            Key(_) -> 0
          }
          Component(
            ..base,
            path: list.append(parent, [Index(target)]),
            list_move: Some(last_index),
          )
        }
      }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Subtype registry (only `text0` ships; container stays name-generic)
// ─────────────────────────────────────────────────────────────────────────────

/// Apply a subtype operation to a value. Rung 4 (`text0`) completes this
/// function. Before that, an unknown subtype gives an error. It does not do
/// nothing.
pub fn apply_subtype(
  name: String,
  value: JsonValue,
  sub_operation: JsonValue,
) -> Result(JsonValue, OtError) {
  case name {
    "text0" -> text0_apply(value, sub_operation)
    _ -> Error(UnknownSubtype(name))
  }
}

fn is_known_subtype(name: String) -> Bool {
  name == "text0"
}

/// Transform the subtype operation `a` past `b`. Rung 4 (`text0`) completes
/// this function.
fn subtype_transform(
  name: String,
  a: JsonValue,
  b: JsonValue,
  side: Side,
) -> Result(JsonValue, OtError) {
  case name {
    "text0" -> text0_transform(a, b, side)
    _ -> Error(UnknownSubtype(name))
  }
}

/// A subtype operation is empty when its operation list is empty. Drop the
/// component in that case.
fn is_empty_subtype_operation(operation: JsonValue) -> Bool {
  operation == VArray([])
}

/// Invert a subtype operation. This is an identity placeholder until rung 4
/// adds text0.
fn invert_subtype(name: String, operation: JsonValue) -> JsonValue {
  case name {
    "text0" -> text0_invert(operation)
    _ -> operation
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// text0 subtype — a full port of ottypes/json0's `lib/text0.js` (+ the
// `bootstrapTransform` N² driver). The document is a `VString`; a text0
// operation is a `VArray` of components, each a `VObject` carrying `p`
// (position) and exactly one of `i` (insert) / `d` (delete). Internally we
// parse to a typed `TextComp` list, run the algebra, and serialize back.
// ─────────────────────────────────────────────────────────────────────────────

type TextComp {
  TextInsert(p: Int, s: String)
  TextDelete(p: Int, s: String)
}

fn text0_parse_operation(
  operation: JsonValue,
) -> Result(List(TextComp), OtError) {
  case operation {
    VArray(items) -> {
      use components <- result.try(list.try_map(items, text0_parse_component))
      list.try_map(components, fn(component) {
        let text = case component {
          TextInsert(_, text) | TextDelete(_, text) -> text
        }
        case utf16.valid(text) {
          True -> Ok(component)
          False ->
            Error(BadValue("text0 component contains an invalid Unicode scalar"))
        }
      })
    }
    VNull | VBool(_) | VNumber(_) | VString(_) | VObject(_) ->
      Error(BadValue("text0 op must be an array"))
  }
}

fn text0_parse_component(component: JsonValue) -> Result(TextComp, OtError) {
  case component {
    VObject(members) -> {
      let position = case list.key_find(members, "p") {
        Ok(VNumber(NInt(n))) -> Ok(n)
        Ok(_) -> Error(BadValue("text0 component missing integer position"))
        Error(Nil) ->
          Error(BadValue("text0 component missing integer position"))
      }
      use p <- result.try(position)
      case p < 0 {
        True -> Error(BadValue("text0 position cannot be negative"))
        False ->
          case list.key_find(members, "i"), list.key_find(members, "d") {
            Ok(VString(s)), Error(_) -> Ok(TextInsert(p, s))
            Error(_), Ok(VString(s)) -> Ok(TextDelete(p, s))
            _, _ -> Error(BadValue("text0 component needs an i or d field"))
          }
      }
    }
    VNull | VBool(_) | VNumber(_) | VString(_) | VArray(_) ->
      Error(BadValue("text0 component must be an object"))
  }
}

fn text0_serialize_operation(operation: List(TextComp)) -> JsonValue {
  VArray(list.map(operation, text0_serialize_component))
}

fn text0_serialize_component(component: TextComp) -> JsonValue {
  // Object members are kept key-sorted for canonical equality; "d"/"i" both
  // sort before "p".
  case component {
    TextInsert(p, s) -> VObject([#("i", VString(s)), #("p", VNumber(NInt(p)))])
    TextDelete(p, s) -> VObject([#("d", VString(s)), #("p", VNumber(NInt(p)))])
  }
}

/// Insert `s2` into `s1` at `position`.
fn string_inject(
  s1: String,
  position: Int,
  s2: String,
) -> Result(String, OtError) {
  use #(before, after) <- result.try(string_split_at(s1, position))
  Ok(before <> s2 <> after)
}

fn text_slice(value: String, start: Int, size: Int) -> Result(String, OtError) {
  utf16.slice(value, start, size)
  |> result.replace_error(BadValue(
    "text0 range must use UTF-16 scalar boundaries",
  ))
}

fn string_split_at(
  value: String,
  position: Int,
) -> Result(#(String, String), OtError) {
  use before <- result.try(text_slice(value, 0, position))
  use after <- result.try(text_slice(
    value,
    position,
    utf16.length(value) - position,
  ))
  Ok(#(before, after))
}

fn text0_is_empty_component(component: TextComp) -> Bool {
  case component {
    TextInsert(_, "") | TextDelete(_, "") -> True
    TextInsert(_, _) | TextDelete(_, _) -> False
  }
}

/// Append `component` to `operation`. The function drops a component that does
/// nothing, and it composes two adjacent inserts or two adjacent deletes, the
/// same as the `text._append` function of json0. `operation` is in the normal
/// order, which is the execution order.
fn text0_append(
  operation: List(TextComp),
  component: TextComp,
) -> Result(List(TextComp), OtError) {
  case text0_is_empty_component(component) {
    True -> Ok(operation)
    False ->
      case text0_split_last(operation) {
        Error(Nil) -> Ok([component])
        Ok(#(leading, last)) -> {
          use merged <- result.try(text0_merge(last, component))
          case merged {
            Some(merged) -> Ok(list.append(leading, [merged]))
            None -> Ok(list.append(operation, [component]))
          }
        }
      }
  }
}

fn text0_split_last(
  operation: List(TextComp),
) -> Result(#(List(TextComp), TextComp), Nil) {
  case list.reverse(operation) {
    [] -> Error(Nil)
    [last, ..rest] -> Ok(#(list.reverse(rest), last))
  }
}

/// Compose `component` onto the last component `last`, when the two are
/// adjacent edits of the same kind. That is two overlapping inserts, or two
/// overlapping deletes.
fn text0_merge(
  last: TextComp,
  component: TextComp,
) -> Result(Option(TextComp), OtError) {
  case last, component {
    TextInsert(last_position, last_insert),
      TextInsert(component_position, component_insert)
    ->
      case
        last_position <= component_position
        && component_position <= last_position + utf16.length(last_insert)
      {
        True -> {
          use merged <- result.try(string_inject(
            last_insert,
            component_position - last_position,
            component_insert,
          ))
          Ok(Some(TextInsert(last_position, merged)))
        }
        False -> Ok(None)
      }
    TextDelete(last_position, last_delete),
      TextDelete(component_position, component_delete)
    ->
      case
        component_position <= last_position
        && last_position <= component_position + utf16.length(component_delete)
      {
        True -> {
          use merged <- result.try(string_inject(
            component_delete,
            last_position - component_position,
            last_delete,
          ))
          Ok(Some(TextDelete(component_position, merged)))
        }
        False -> Ok(None)
      }
    TextInsert(_, _), TextDelete(_, _) -> Ok(None)
    TextDelete(_, _), TextInsert(_, _) -> Ok(None)
  }
}

/// Move `position` for a concurrent `component`. For an insert, `insert_after`
/// decides whether a position exactly at the insert moves past it.
fn text0_transform_position(
  position: Int,
  component: TextComp,
  insert_after: Bool,
) -> Int {
  case component {
    TextInsert(component_position, component_text) ->
      case
        component_position < position
        || { component_position == position && insert_after }
      {
        True -> position + utf16.length(component_text)
        False -> position
      }
    TextDelete(component_position, component_text) -> {
      let component_length = utf16.length(component_text)
      case position <= component_position {
        True -> position
        False ->
          case position <= component_position + component_length {
            True -> component_position
            False -> position - component_length
          }
      }
    }
  }
}

/// Transform `component` by `other`, and append each result to `destination`
/// in the normal order. The function is asymmetric. `side` breaks a tie between
/// two inserts.
fn text0_transform_component(
  destination: List(TextComp),
  component: TextComp,
  other: TextComp,
  side: Side,
) -> Result(List(TextComp), OtError) {
  case component {
    TextInsert(component_position, component_text) ->
      text0_append(
        destination,
        TextInsert(
          text0_transform_position(component_position, other, side == Rgt),
          component_text,
        ),
      )
    TextDelete(component_position, component_text) ->
      case other {
        TextInsert(other_position, other_text) -> {
          // Delete vs insert: split the delete around the inserted text.
          use #(destination, remaining) <- result.try(
            case component_position < other_position {
              True -> {
                use #(before, remaining) <- result.try(string_split_at(
                  component_text,
                  int.min(
                    other_position - component_position,
                    utf16.length(component_text),
                  ),
                ))
                use destination <- result.try(text0_append(
                  destination,
                  TextDelete(component_position, before),
                ))
                Ok(#(destination, remaining))
              }
              False -> Ok(#(destination, component_text))
            },
          )
          case remaining == "" {
            True -> Ok(destination)
            False ->
              text0_append(
                destination,
                TextDelete(
                  component_position + utf16.length(other_text),
                  remaining,
                ),
              )
          }
        }
        TextDelete(other_position, other_text) -> {
          let component_length = utf16.length(component_text)
          let other_length = utf16.length(other_text)
          case component_position >= other_position + other_length {
            True ->
              text0_append(
                destination,
                TextDelete(component_position - other_length, component_text),
              )
            False ->
              case component_position + component_length <= other_position {
                True -> text0_append(destination, component)
                False -> {
                  // The deletes overlap: keep only the portions `other` did not
                  // already remove.
                  use part1 <- result.try(
                    case component_position < other_position {
                      True ->
                        text_slice(
                          component_text,
                          0,
                          other_position - component_position,
                        )
                      False -> Ok("")
                    },
                  )
                  use part2 <- result.try(
                    case
                      component_position + component_length
                      > other_position + other_length
                    {
                      True -> {
                        use #(_, after) <- result.try(string_split_at(
                          component_text,
                          other_position + other_length - component_position,
                        ))
                        Ok(after)
                      }
                      False -> Ok("")
                    },
                  )
                  let new_d = part1 <> part2
                  let intersect_start =
                    int.max(component_position, other_position)
                  let intersect_end =
                    int.min(
                      component_position + component_length,
                      other_position + other_length,
                    )
                  let intersect_len = intersect_end - intersect_start
                  use c_intersect <- result.try(text_slice(
                    component_text,
                    intersect_start - component_position,
                    intersect_len,
                  ))
                  use o_intersect <- result.try(text_slice(
                    other_text,
                    intersect_start - other_position,
                    intersect_len,
                  ))
                  use _ <- result.try(case c_intersect == o_intersect {
                    True -> Ok(Nil)
                    False ->
                      Error(BadValue(
                        "text0 deletes disagree in the overlapping region",
                      ))
                  })
                  case new_d == "" {
                    True -> Ok(destination)
                    False ->
                      text0_append(
                        destination,
                        TextDelete(
                          text0_transform_position(
                            component_position,
                            other,
                            False,
                          ),
                          new_d,
                        ),
                      )
                  }
                }
              }
          }
        }
      }
  }
}

/// The recursive N² transform driver, which is `bootstrapTransform.transformX`
/// in json0. It returns `#(left', right')`, where each operation is transformed
/// past the other.
fn text0_transform_x(
  left_operation: List(TextComp),
  right_operation: List(TextComp),
) -> Result(#(List(TextComp), List(TextComp)), OtError) {
  text0_tx_outer(left_operation, right_operation, [])
}

fn text0_tx_outer(
  left_operation: List(TextComp),
  right_operation: List(TextComp),
  new_right_operation: List(TextComp),
) -> Result(#(List(TextComp), List(TextComp)), OtError) {
  case right_operation {
    [] -> Ok(#(left_operation, new_right_operation))
    [right_component, ..right_rest] -> {
      use #(new_left_operation, new_right_operation) <- result.try(
        text0_tx_inner(left_operation, right_component, [], new_right_operation),
      )
      text0_tx_outer(new_left_operation, right_rest, new_right_operation)
    }
  }
}

/// Compose one `right_component` against the whole remaining left operation.
/// This is the inner `while` loop of `transformX`, with its split-and-recurse
/// branch.
fn text0_tx_inner(
  left: List(TextComp),
  right_component: TextComp,
  new_left_operation: List(TextComp),
  new_right_operation: List(TextComp),
) -> Result(#(List(TextComp), List(TextComp)), OtError) {
  case left {
    [] -> {
      use right <- result.try(text0_append(new_right_operation, right_component))
      Ok(#(new_left_operation, right))
    }
    [lc, ..lrest] -> {
      use new_left_operation <- result.try(text0_transform_component(
        new_left_operation,
        lc,
        right_component,
        Lft,
      ))
      use next_c <- result.try(text0_transform_component(
        [],
        right_component,
        lc,
        Rgt,
      ))
      case next_c {
        [only] ->
          text0_tx_inner(lrest, only, new_left_operation, new_right_operation)
        [] -> {
          use left <- result.try(list.try_fold(
            lrest,
            new_left_operation,
            text0_append,
          ))
          Ok(#(left, new_right_operation))
        }
        _ -> {
          use #(pair_left, pair_right) <- result.try(text0_transform_x(
            lrest,
            next_c,
          ))
          use left <- result.try(list.try_fold(
            pair_left,
            new_left_operation,
            text0_append,
          ))
          use right <- result.try(list.try_fold(
            pair_right,
            new_right_operation,
            text0_append,
          ))
          Ok(#(left, right))
        }
      }
    }
  }
}

fn text0_transform_operations(
  operation: List(TextComp),
  other: List(TextComp),
  side: Side,
) -> Result(List(TextComp), OtError) {
  case other, operation {
    [], _ -> Ok(operation)
    [single_other], [single] ->
      text0_transform_component([], single, single_other, side)
    _, _ ->
      case side {
        Lft -> {
          use #(left, _right) <- result.try(text0_transform_x(operation, other))
          Ok(left)
        }
        Rgt -> {
          use #(_left, right) <- result.try(text0_transform_x(other, operation))
          Ok(right)
        }
      }
  }
}

fn text0_apply(
  value: JsonValue,
  sub_operation: JsonValue,
) -> Result(JsonValue, OtError) {
  case value {
    VString(s) -> {
      use _ <- result.try(case utf16.valid(s) {
        True -> Ok(Nil)
        False ->
          Error(BadValue("text0 document contains an invalid Unicode scalar"))
      })
      use operation <- result.try(text0_parse_operation(sub_operation))
      use result <- result.try(
        list.try_fold(operation, s, fn(snapshot, component) {
          case component {
            TextInsert(p, i) -> string_inject(snapshot, p, i)
            TextDelete(p, d) -> {
              use deleted <- result.try(text_slice(snapshot, p, utf16.length(d)))
              case deleted == d {
                True -> {
                  use before <- result.try(text_slice(snapshot, 0, p))
                  use after <- result.try(text_slice(
                    snapshot,
                    p + utf16.length(d),
                    utf16.length(snapshot) - p - utf16.length(d),
                  ))
                  Ok(before <> after)
                }
                False ->
                  Error(BadValue(
                    "text0 delete does not match the document text",
                  ))
              }
            }
          }
        }),
      )
      Ok(VString(result))
    }
    VNull | VBool(_) | VNumber(_) | VArray(_) | VObject(_) ->
      Error(BadValue("text0 op can only apply to a string"))
  }
}

fn text0_transform(
  a: JsonValue,
  b: JsonValue,
  side: Side,
) -> Result(JsonValue, OtError) {
  use aop <- result.try(text0_parse_operation(a))
  use bop <- result.try(text0_parse_operation(b))
  use result <- result.try(text0_transform_operations(aop, bop, side))
  Ok(text0_serialize_operation(result))
}

fn text0_invert(operation: JsonValue) -> JsonValue {
  case text0_parse_operation(operation) {
    Error(_) -> operation
    Ok(components) ->
      components
      |> list.reverse
      |> list.map(fn(c) {
        case c {
          TextInsert(p, s) -> TextDelete(p, s)
          TextDelete(p, s) -> TextInsert(p, s)
        }
      })
      |> text0_serialize_operation
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// JSON <-> value conversion (wire + tests)
// ─────────────────────────────────────────────────────────────────────────────

/// Encode a value to `gleam/json` for the wire.
pub fn to_json(value: JsonValue) -> Json {
  case value {
    VNull -> json.null()
    VBool(b) -> json.bool(b)
    VNumber(NInt(i)) -> json.int(i)
    VNumber(NFloat(f)) -> json.float(f)
    VString(s) -> json.string(s)
    VArray(items) -> json.array(items, to_json)
    VObject(members) ->
      json.object(list.map(members, fn(pair) { #(pair.0, to_json(pair.1)) }))
  }
}

/// A decoder for a `JsonValue` from parsed JSON.
pub fn decoder() -> Decoder(JsonValue) {
  let non_null =
    decode.one_of(decode.string |> decode.map(VString), or: [
      decode.bool |> decode.map(VBool),
      decode.int |> decode.map(fn(i) { VNumber(NInt(i)) }),
      decode.float |> decode.map(fn(f) { VNumber(NFloat(f)) }),
      decode.list(decode.recursive(decoder)) |> decode.map(VArray),
      decode.dict(decode.string, decode.recursive(decoder))
        |> decode.map(fn(d) { VObject(dict_to_sorted_list(d)) }),
    ])
  decode.optional(non_null)
  |> decode.map(fn(value) {
    case value {
      Some(inner) -> inner
      None -> VNull
    }
  })
}

fn dict_to_sorted_list(
  d: Dict(String, JsonValue),
) -> List(#(String, JsonValue)) {
  dict.to_list(d)
  |> list.sort(fn(a, b) { compare_keys(a.0, b.0) })
}

/// Parse a JSON string into a `JsonValue`. The tests and the summaries use
/// this function.
pub fn parse_json(raw: String) -> Result(JsonValue, Nil) {
  case json.parse(raw, decoder()) {
    Ok(value) -> Ok(value)
    Error(_) -> Error(Nil)
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Operation wire codec (json0's on-the-wire component array)
// ─────────────────────────────────────────────────────────────────────────────

/// Encode an operation as a json0 component array:
/// `[{p, oi?, od?, li?, ld?, lm?, na?, t?/o?}, …]`. A path is an array of
/// strings, which are object keys, or of integers, which are indices. Each
/// value goes through `to_json` and back. The `#(name, operation)` pair of a
/// subtype becomes the `t` and `o` fields.
pub fn operation_to_json(operation: Operation) -> Json {
  json.array(operation, component_to_json)
}

fn component_to_json(c: Component) -> Json {
  let fields = [#("p", json.array(c.path, path_key_to_json))]
  let fields = append_field(fields, "oi", c.object_insert, to_json)
  let fields = append_field(fields, "od", c.object_delete, to_json)
  let fields = append_field(fields, "li", c.list_insert, to_json)
  let fields = append_field(fields, "ld", c.list_delete, to_json)
  let fields = append_field(fields, "lm", c.list_move, json.int)
  let fields = append_field(fields, "na", c.na, num_to_json)
  let fields = case c.subtype {
    None -> fields
    Some(#(name, sub_operation)) ->
      list.append(fields, [
        #("t", json.string(name)),
        #("o", to_json(sub_operation)),
      ])
  }
  json.object(fields)
}

fn append_field(
  fields: List(#(String, Json)),
  key: String,
  value: Option(a),
  encode: fn(a) -> Json,
) -> List(#(String, Json)) {
  case value {
    None -> fields
    Some(v) -> list.append(fields, [#(key, encode(v))])
  }
}

fn path_key_to_json(key: PathKey) -> Json {
  case key {
    Key(s) -> json.string(s)
    Index(i) -> json.int(i)
  }
}

fn num_to_json(n: Number) -> Json {
  case n {
    NInt(i) -> json.int(i)
    NFloat(f) -> json.float(f)
  }
}

/// Decode the supported json0 operation subset. Reject numeric-add and
/// malformed components. The encoder can retain unsupported saved instructions.
pub fn operation_decoder() -> Decoder(Operation) {
  use operation <- decode.then(operation_result_decoder())
  case operation {
    Ok(operation) -> decode.success(operation)
    Error(error) -> decode.failure([], string.inspect(error))
  }
}

/// Preserve validation errors when a caller must distinguish unsupported
/// instructions from malformed wire input.
pub fn operation_result_decoder() -> Decoder(Result(Operation, OtError)) {
  use operation <- decode.then(decode.list(component_decoder()))
  decode.success(
    validate_operation(operation) |> result.map(fn(_) { operation }),
  )
}

fn component_decoder() -> Decoder(Component) {
  use path <- decode.field("p", decode.list(path_key_decoder()))
  use object_insert <- decode.optional_field("oi", None, value_opt_decoder())
  use object_delete <- decode.optional_field("od", None, value_opt_decoder())
  use list_insert <- decode.optional_field("li", None, value_opt_decoder())
  use list_delete <- decode.optional_field("ld", None, value_opt_decoder())
  use list_move <- decode.optional_field(
    "lm",
    None,
    decode.map(decode.int, Some),
  )
  use na <- decode.optional_field("na", None, num_opt_decoder())
  use subtype <- decode.optional_field("t", None, subtype_name_opt_decoder())
  use sub_operation <- decode.optional_field("o", VNull, decoder())
  let subtype = case subtype {
    Some(name) -> Some(#(name, sub_operation))
    None -> None
  }
  decode.success(Component(
    path: path,
    object_insert: object_insert,
    object_delete: object_delete,
    list_insert: list_insert,
    list_delete: list_delete,
    list_move: list_move,
    na: na,
    subtype: subtype,
  ))
}

fn value_opt_decoder() -> Decoder(Option(JsonValue)) {
  decode.map(decoder(), Some)
}

fn num_opt_decoder() -> Decoder(Option(Number)) {
  decode.one_of(decode.map(decode.int, fn(i) { Some(NInt(i)) }), or: [
    decode.map(decode.float, fn(f) { Some(NFloat(f)) }),
  ])
}

fn subtype_name_opt_decoder() -> Decoder(Option(String)) {
  decode.map(decode.string, Some)
}

fn path_key_decoder() -> Decoder(PathKey) {
  decode.one_of(decode.map(decode.int, Index), or: [
    decode.map(decode.string, Key),
  ])
}
