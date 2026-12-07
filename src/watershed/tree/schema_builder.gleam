//// Typed declarations and snapshot codecs for native SharedTree schemas.
////
//// Snapshots are values, not live references. The stored schema validator
//// checks declarations and content before codecs return a value.

import gleam/dict.{type Dict}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import watershed/handle
import watershed/tree/schema
import watershed/tree/types.{type TreeError, type TreeValue}

pub opaque type Factory {
  Factory(scope: String)
}

pub fn factory(scope scope: String) -> Factory {
  Factory(scope)
}

fn name_errors(factory: Factory, name: String) -> List(TreeError) {
  case factory.scope, name {
    "", _ | _, "" -> [
      types.InvalidSchema("Schema scope and name must not be empty"),
    ]
    _, _ -> []
  }
}

type Definition {
  Concrete(
    identifier: String,
    schema: schema.NodeSchema,
    children: List(Definition),
  )
}

type SelfIdentity

@external(erlang, "schema_builder_identity_ffi", "new")
@external(javascript, "./schema_builder_identity_ffi.mjs", "newIdentity")
fn self_identity() -> SelfIdentity

fn binding_errors(
  references: List(SelfIdentity),
  identity: SelfIdentity,
) -> List(TreeError) {
  case list.all(references, fn(reference) { reference == identity }) {
    True -> []
    False -> [
      types.InvalidSchema(
        "Recursive template captures a foreign self reference",
      ),
    ]
  }
}

type EncodeMode {
  Snapshot
  Construction
}

pub type Identifier {
  Generate
  Assigned(String)
}

pub opaque type Node(a) {
  Node(
    named_container: Bool,
    identifiers: List(String),
    definitions: List(Definition),
    errors: List(TreeError),
    encode: fn(EncodeMode, a) -> Result(TreeValue, TreeError),
    decode: fn(TreeValue) -> Result(a, TreeError),
  )
}

pub opaque type Root(a) {
  Root(
    field: schema.FieldSchema,
    definitions: List(Definition),
    errors: List(TreeError),
    encode: fn(EncodeMode, a) -> Result(Option(TreeValue), TreeError),
    decode: fn(Option(TreeValue)) -> Result(a, TreeError),
  )
}

pub opaque type Compiled(a) {
  Compiled(
    stored: schema.StoredSchema,
    view: schema.ViewSchema,
    context: Context,
    encode: fn(EncodeMode, a) -> Result(Option(TreeValue), TreeError),
    decode: fn(Option(TreeValue)) -> Result(a, TreeError),
  )
}

@internal
pub opaque type Context {
  Context(
    stored: schema.StoredSchema,
    declarations: Dict(String, List(Definition)),
  )
}

@internal
pub opaque type FieldCodec(a) {
  FieldCodec(
    encode: fn(EncodeMode, a) -> Result(Option(TreeValue), TreeError),
    decode: fn(Option(TreeValue)) -> Result(a, TreeError),
  )
}

pub opaque type Property(record, a) {
  Property(
    key: String,
    root: Root(a),
    encode: fn(EncodeMode, record) -> Result(Option(TreeValue), TreeError),
  )
}

pub opaque type ObjectProperty(record) {
  ObjectProperty(
    key: String,
    field: schema.FieldSchema,
    definitions: List(Definition),
    errors: List(TreeError),
    encode: fn(EncodeMode, record) -> Result(Option(TreeValue), TreeError),
  )
}

pub opaque type ObjectReader(record) {
  ObjectReader(
    fields: List(#(String, TreeValue)),
    properties: List(#(String, schema.FieldSchema)),
  )
}

pub fn required(
  key key: String,
  node node: Node(a),
  get get: fn(record) -> a,
) -> Property(record, a) {
  let root = root(node)
  Property(key, root, fn(mode, record) { root.encode(mode, get(record)) })
}

pub fn optional(
  key key: String,
  node node: Node(a),
  get get: fn(record) -> Option(a),
) -> Property(record, Option(a)) {
  let root = optional_root(node)
  Property(key, root, fn(mode, record) { root.encode(mode, get(record)) })
}

pub fn identifier(
  key key: String,
  get get: fn(record) -> Identifier,
) -> Property(record, Identifier) {
  let node = string()
  let root =
    Root(
      schema.FieldSchema(schema.Identifier, node.identifiers),
      node.definitions,
      [],
      fn(mode, value) {
        case mode, value {
          _, Assigned(value) -> Ok(Some(types.StringValue(value)))
          Construction, Generate -> Ok(None)
          Snapshot, Generate ->
            Error(types.InvalidEdit(
              [key],
              "Snapshot identifier must be assigned",
            ))
        }
      },
      fn(value) {
        case value {
          Some(types.StringValue(value)) -> Ok(Assigned(value))
          _ -> mismatch()
        }
      },
    )
  Property(key, root, fn(mode, record) { root.encode(mode, get(record)) })
}

fn object_property(property: Property(record, a)) -> ObjectProperty(record) {
  ObjectProperty(
    property.key,
    property.root.field,
    property.root.definitions,
    property.root.errors,
    property.encode,
  )
}

pub fn property(property: Property(record, a)) -> ObjectProperty(record) {
  object_property(property)
}

pub fn read_property(
  reader reader: ObjectReader(record),
  property property: Property(record, a),
) -> Result(a, TreeError) {
  use definition <- result.try(
    list.key_find(reader.properties, property.key)
    |> result.map_error(fn(_) {
      types.InvalidSchema("Undeclared object property: " <> property.key)
    }),
  )
  case definition == property.root.field {
    True -> decode_property(property, reader.fields)
    False ->
      Error(types.InvalidSchema(
        "Object property definition does not match: " <> property.key,
      ))
  }
}

fn decode_property(
  property: Property(record, a),
  fields: List(#(String, TreeValue)),
) -> Result(a, TreeError) {
  let value = case list.key_find(fields, property.key) {
    Ok(value) -> Some(value)
    Error(Nil) -> None
  }
  property.root.decode(value)
}

pub fn object(
  factory factory: Factory,
  name name: String,
  properties properties: List(ObjectProperty(record)),
  construct construct: fn(ObjectReader(record)) -> Result(record, TreeError),
) -> Node(record) {
  object_codec(factory, name, properties, fn(fields) {
    construct(ObjectReader(
      fields,
      list.map(properties, fn(property) { #(property.key, property.field) }),
    ))
  })
}

fn object_codec(
  factory: Factory,
  name: String,
  properties: List(ObjectProperty(record)),
  decode: fn(List(#(String, TreeValue))) -> Result(record, TreeError),
) -> Node(record) {
  let identifier = factory.scope <> "." <> name
  let fields = list.map(properties, fn(p) { #(p.key, p.field) }) |> sort_entries
  let duplicate_errors = case
    list.length(list.unique(list.map(fields, fn(f) { f.0 })))
    == list.length(fields)
  {
    True -> []
    False -> [types.InvalidSchema("Duplicate object property")]
  }
  Node(
    True,
    [identifier],
    [
      Concrete(
        identifier,
        schema.Object(fields),
        list.flat_map(properties, fn(p) { p.definitions }),
      ),
    ],
    list.flatten([
      name_errors(factory, name),
      duplicate_errors,
      list.flat_map(properties, fn(p) { p.errors }),
    ]),
    fn(mode, value) {
      use fields <- result.try(
        properties
        |> list.try_map(fn(p) {
          result.map(p.encode(mode, value), fn(encoded) {
            option.map(encoded, fn(encoded) { #(p.key, encoded) })
          })
        }),
      )
      Ok(types.ObjectValue(
        identifier,
        fields |> list.filter_map(option.to_result(_, Nil)) |> sort_entries,
      ))
    },
    fn(value) {
      case value {
        types.ObjectValue(actual, fields) if actual == identifier ->
          decode(fields)
        _ -> mismatch()
      }
    },
  )
}

pub fn object0(factory factory: Factory, name name: String) -> Node(Nil) {
  object_codec(factory, name, [], fn(fields) {
    case fields {
      [] -> Ok(Nil)
      _ -> mismatch()
    }
  })
}

pub fn object1(
  factory: Factory,
  name: String,
  construct: fn(a) -> record,
  p1: Property(record, a),
) -> Node(record) {
  object_codec(factory, name, [object_property(p1)], fn(fields) {
    use a <- result.try(decode_property(p1, fields))
    Ok(construct(a))
  })
}

pub fn object2(
  factory: Factory,
  name: String,
  construct: fn(a, b) -> record,
  p1: Property(record, a),
  p2: Property(record, b),
) -> Node(record) {
  object_codec(
    factory,
    name,
    [object_property(p1), object_property(p2)],
    fn(fields) {
      use a <- result.try(decode_property(p1, fields))
      use b <- result.try(decode_property(p2, fields))
      Ok(construct(a, b))
    },
  )
}

pub fn object3(
  factory: Factory,
  name: String,
  construct: fn(a, b, c) -> record,
  p1: Property(record, a),
  p2: Property(record, b),
  p3: Property(record, c),
) -> Node(record) {
  object_codec(
    factory,
    name,
    [object_property(p1), object_property(p2), object_property(p3)],
    fn(fields) {
      use a <- result.try(decode_property(p1, fields))
      use b <- result.try(decode_property(p2, fields))
      use c <- result.try(decode_property(p3, fields))
      Ok(construct(a, b, c))
    },
  )
}

pub fn object4(
  factory: Factory,
  name: String,
  construct: fn(a, b, c, d) -> record,
  p1: Property(record, a),
  p2: Property(record, b),
  p3: Property(record, c),
  p4: Property(record, d),
) -> Node(record) {
  object_codec(
    factory,
    name,
    [
      object_property(p1),
      object_property(p2),
      object_property(p3),
      object_property(p4),
    ],
    fn(fields) {
      use a <- result.try(decode_property(p1, fields))
      use b <- result.try(decode_property(p2, fields))
      use c <- result.try(decode_property(p3, fields))
      use d <- result.try(decode_property(p4, fields))
      Ok(construct(a, b, c, d))
    },
  )
}

pub fn object5(
  factory: Factory,
  name: String,
  construct: fn(a, b, c, d, e) -> record,
  p1: Property(record, a),
  p2: Property(record, b),
  p3: Property(record, c),
  p4: Property(record, d),
  p5: Property(record, e),
) -> Node(record) {
  object_codec(
    factory,
    name,
    [
      object_property(p1),
      object_property(p2),
      object_property(p3),
      object_property(p4),
      object_property(p5),
    ],
    fn(fields) {
      use a <- result.try(decode_property(p1, fields))
      use b <- result.try(decode_property(p2, fields))
      use c <- result.try(decode_property(p3, fields))
      use d <- result.try(decode_property(p4, fields))
      use e <- result.try(decode_property(p5, fields))
      Ok(construct(a, b, c, d, e))
    },
  )
}

pub fn object6(
  factory: Factory,
  name: String,
  construct: fn(a, b, c, d, e, f) -> record,
  p1: Property(record, a),
  p2: Property(record, b),
  p3: Property(record, c),
  p4: Property(record, d),
  p5: Property(record, e),
  p6: Property(record, f),
) -> Node(record) {
  object_codec(
    factory,
    name,
    [
      object_property(p1),
      object_property(p2),
      object_property(p3),
      object_property(p4),
      object_property(p5),
      object_property(p6),
    ],
    fn(fields) {
      use a <- result.try(decode_property(p1, fields))
      use b <- result.try(decode_property(p2, fields))
      use c <- result.try(decode_property(p3, fields))
      use d <- result.try(decode_property(p4, fields))
      use e <- result.try(decode_property(p5, fields))
      use f <- result.try(decode_property(p6, fields))
      Ok(construct(a, b, c, d, e, f))
    },
  )
}

pub fn object7(
  factory: Factory,
  name: String,
  construct: fn(a, b, c, d, e, f, g) -> record,
  p1: Property(record, a),
  p2: Property(record, b),
  p3: Property(record, c),
  p4: Property(record, d),
  p5: Property(record, e),
  p6: Property(record, f),
  p7: Property(record, g),
) -> Node(record) {
  object_codec(
    factory,
    name,
    [
      object_property(p1),
      object_property(p2),
      object_property(p3),
      object_property(p4),
      object_property(p5),
      object_property(p6),
      object_property(p7),
    ],
    fn(fields) {
      use a <- result.try(decode_property(p1, fields))
      use b <- result.try(decode_property(p2, fields))
      use c <- result.try(decode_property(p3, fields))
      use d <- result.try(decode_property(p4, fields))
      use e <- result.try(decode_property(p5, fields))
      use f <- result.try(decode_property(p6, fields))
      use g <- result.try(decode_property(p7, fields))
      Ok(construct(a, b, c, d, e, f, g))
    },
  )
}

pub fn object8(
  factory: Factory,
  name: String,
  construct: fn(a, b, c, d, e, f, g, h) -> record,
  p1: Property(record, a),
  p2: Property(record, b),
  p3: Property(record, c),
  p4: Property(record, d),
  p5: Property(record, e),
  p6: Property(record, f),
  p7: Property(record, g),
  p8: Property(record, h),
) -> Node(record) {
  object_codec(
    factory,
    name,
    [
      object_property(p1),
      object_property(p2),
      object_property(p3),
      object_property(p4),
      object_property(p5),
      object_property(p6),
      object_property(p7),
      object_property(p8),
    ],
    fn(fields) {
      use a <- result.try(decode_property(p1, fields))
      use b <- result.try(decode_property(p2, fields))
      use c <- result.try(decode_property(p3, fields))
      use d <- result.try(decode_property(p4, fields))
      use e <- result.try(decode_property(p5, fields))
      use f <- result.try(decode_property(p6, fields))
      use g <- result.try(decode_property(p7, fields))
      use h <- result.try(decode_property(p8, fields))
      Ok(construct(a, b, c, d, e, f, g, h))
    },
  )
}

fn mismatch() -> Result(a, TreeError) {
  Error(types.CorruptData("typed snapshot", "Unexpected node value"))
}

fn leaf(
  name: String,
  kind: schema.LeafKind,
  encode: fn(a) -> TreeValue,
  decode: fn(TreeValue) -> Result(a, TreeError),
) -> Node(a) {
  let identifier = "com.fluidframework.leaf." <> name
  Node(
    False,
    [identifier],
    [Concrete(identifier, schema.Leaf(kind), [])],
    [],
    fn(_, value) { Ok(encode(value)) },
    decode,
  )
}

pub opaque type Variant(sum) {
  Variant(
    identifiers: List(String),
    definitions: List(Definition),
    errors: List(TreeError),
    encode: fn(EncodeMode, sum) -> Result(Option(TreeValue), TreeError),
    decode: fn(TreeValue) -> Result(sum, TreeError),
  )
}

pub fn variant(
  node node: Node(a),
  inject inject: fn(a) -> sum,
  project project: fn(sum) -> Option(a),
) -> Variant(sum) {
  Variant(
    node.identifiers,
    node.definitions,
    node.errors,
    fn(mode, value) {
      case project(value) {
        None -> Ok(None)
        Some(value) -> result.map(node.encode(mode, value), Some)
      }
    },
    fn(value) { result.map(node.decode(value), inject) },
  )
}

pub fn union(variants variants: List(Variant(sum))) -> Node(sum) {
  let identifiers = list.flat_map(variants, fn(v) { v.identifiers })
  let errors = case variants {
    [] -> [types.InvalidSchema("Union must have at least one variant")]
    _ ->
      case list.length(identifiers) == list.length(list.unique(identifiers)) {
        True -> []
        False -> [types.InvalidSchema("Union variants have overlapping types")]
      }
  }
  Node(
    False,
    list.sort(identifiers, string.compare),
    list.flat_map(variants, fn(v) { v.definitions }),
    list.append(errors, list.flat_map(variants, fn(v) { v.errors })),
    fn(mode, value) {
      use matches <- result.try(
        list.try_map(variants, fn(v) { v.encode(mode, value) }),
      )
      case list.filter_map(matches, option.to_result(_, Nil)) {
        [value] -> Ok(value)
        _ ->
          Error(types.InvalidEdit(
            [],
            "Union value must match exactly one variant",
          ))
      }
    },
    fn(value) {
      let identifier = schema.value_identifier(value)
      use variant <- result.try(
        list.find(variants, fn(v) { list.contains(v.identifiers, identifier) })
        |> result.map_error(fn(_) {
          types.CorruptData("typed snapshot", "Unknown union variant")
        }),
      )
      variant.decode(value)
    },
  )
}

/// Define a finite recursive schema. The callback runs once at declaration.
/// Declaration errors are returned by `compile`.
pub fn recursive(
  factory factory: Factory,
  name name: String,
  define define: fn(Template(a, a)) -> Template(a, a),
) -> Node(a) {
  let identifier = factory.scope <> "." <> name
  let identity = self_identity()
  let template = define(self_template([identifier], identity))
  let errors = case
    template.named_container,
    template.identifiers,
    template.definitions
  {
    True, [actual], [Concrete(named, node, _)]
      if actual == identifier && named == identifier
    ->
      case node {
        schema.Leaf(_) -> [
          types.InvalidSchema("Recursive schema must define a named container"),
        ]
        _ -> []
      }
    _, _, _ -> [
      types.InvalidSchema(
        "Recursive schema must define its declared named container: "
        <> identifier,
      ),
    ]
  }
  Node(
    template.named_container,
    [identifier],
    template.definitions,
    list.flatten([
      name_errors(factory, name),
      errors,
      binding_errors(template.references, identity),
      template.errors,
    ]),
    fn(mode, value) { encode_recursive(template, mode, value) },
    fn(value) { decode_recursive(template, value) },
  )
}

fn encode_recursive(
  template: Template(a, a),
  mode: EncodeMode,
  value: a,
) -> Result(TreeValue, TreeError) {
  template.encode(
    fn(mode, child) { encode_recursive(template, mode, child) },
    mode,
    value,
  )
}

fn decode_recursive(
  template: Template(a, a),
  value: TreeValue,
) -> Result(a, TreeError) {
  template.decode(decode_recursive(template, _), value)
}

/// A finite declaration with a typed recursive edge.
pub opaque type Template(self, a) {
  Template(
    named_container: Bool,
    references: List(SelfIdentity),
    identifiers: List(String),
    definitions: List(Definition),
    errors: List(TreeError),
    encode: fn(
      fn(EncodeMode, self) -> Result(TreeValue, TreeError),
      EncodeMode,
      a,
    ) -> Result(TreeValue, TreeError),
    decode: fn(fn(TreeValue) -> Result(self, TreeError), TreeValue) ->
      Result(a, TreeError),
  )
}

/// Lift a nonrecursive node into a recursive declaration.
pub fn template(node: Node(a)) -> Template(self, a) {
  Template(
    node.named_container,
    [],
    node.identifiers,
    node.definitions,
    node.errors,
    fn(_, mode, value) { node.encode(mode, value) },
    fn(_, value) { node.decode(value) },
  )
}

/// Bind a child declaration to its recursive node for live property access.
pub fn bind(
  node: Node(self),
  define: fn(Template(self, self)) -> Template(self, a),
) -> Node(a) {
  let identity = self_identity()
  let template = define(self_template(node.identifiers, identity))
  Node(
    template.named_container,
    template.identifiers,
    list.append(template.definitions, node.definitions),
    list.flatten([
      binding_errors(template.references, identity),
      template.errors,
      node.errors,
    ]),
    fn(mode, value) { template.encode(node.encode, mode, value) },
    template.decode(node.decode, _),
  )
}

fn self_template(
  identifiers: List(String),
  identity: SelfIdentity,
) -> Template(a, a) {
  Template(
    False,
    [identity],
    identifiers,
    [],
    [],
    fn(recur, mode, value) { recur(mode, value) },
    fn(recur, value) { recur(value) },
  )
}

pub opaque type TemplateProperty(self, record, a) {
  TemplateProperty(
    key: String,
    field: schema.FieldSchema,
    references: List(SelfIdentity),
    definitions: List(Definition),
    errors: List(TreeError),
    encode: fn(
      fn(EncodeMode, self) -> Result(TreeValue, TreeError),
      EncodeMode,
      record,
    ) -> Result(Option(TreeValue), TreeError),
    decode: fn(fn(TreeValue) -> Result(self, TreeError), Option(TreeValue)) ->
      Result(a, TreeError),
  )
}

pub opaque type TemplateObjectProperty(self, record) {
  TemplateObjectProperty(
    key: String,
    field: schema.FieldSchema,
    references: List(SelfIdentity),
    definitions: List(Definition),
    errors: List(TreeError),
    encode: fn(
      fn(EncodeMode, self) -> Result(TreeValue, TreeError),
      EncodeMode,
      record,
    ) -> Result(Option(TreeValue), TreeError),
  )
}

pub opaque type TemplateReader(self, record) {
  TemplateReader(
    reader: ObjectReader(record),
    references: List(SelfIdentity),
    recur: fn(TreeValue) -> Result(self, TreeError),
  )
}

pub fn template_required(
  key: String,
  node: Template(self, a),
  get: fn(record) -> a,
) -> TemplateProperty(self, record, a) {
  TemplateProperty(
    key,
    schema.FieldSchema(schema.Required, node.identifiers),
    node.references,
    node.definitions,
    node.errors,
    fn(recur, mode, value) {
      result.map(node.encode(recur, mode, get(value)), Some)
    },
    fn(recur, value) {
      case value {
        Some(value) -> node.decode(recur, value)
        None -> mismatch()
      }
    },
  )
}

pub fn template_optional(
  key: String,
  node: Template(self, a),
  get: fn(record) -> Option(a),
) -> TemplateProperty(self, record, Option(a)) {
  TemplateProperty(
    key,
    schema.FieldSchema(schema.Optional, node.identifiers),
    node.references,
    node.definitions,
    node.errors,
    fn(recur, mode, value) {
      case get(value) {
        None -> Ok(None)
        Some(value) -> result.map(node.encode(recur, mode, value), Some)
      }
    },
    fn(recur, value) {
      case value {
        None -> Ok(None)
        Some(value) -> result.map(node.decode(recur, value), Some)
      }
    },
  )
}

/// Lift a property, including identifier construction behavior.
pub fn template_field(
  property: Property(record, a),
) -> TemplateProperty(self, record, a) {
  TemplateProperty(
    property.key,
    property.root.field,
    [],
    property.root.definitions,
    property.root.errors,
    fn(_, mode, value) { property.encode(mode, value) },
    fn(_, value) { property.root.decode(value) },
  )
}

pub fn template_property(
  property: TemplateProperty(self, record, a),
) -> TemplateObjectProperty(self, record) {
  TemplateObjectProperty(
    property.key,
    property.field,
    property.references,
    property.definitions,
    property.errors,
    property.encode,
  )
}

pub fn template_read_property(
  reader: TemplateReader(self, record),
  property: TemplateProperty(self, record, a),
) -> Result(a, TreeError) {
  use field <- result.try(
    list.key_find(reader.reader.properties, property.key)
    |> result.map_error(fn(_) {
      types.InvalidSchema("Undeclared object property: " <> property.key)
    }),
  )
  case
    field == property.field
    && list.all(property.references, fn(reference) {
      list.contains(reader.references, reference)
    })
  {
    False ->
      Error(types.InvalidSchema(
        "Object property definition does not match: " <> property.key,
      ))
    True -> {
      let value = case list.key_find(reader.reader.fields, property.key) {
        Ok(value) -> Some(value)
        Error(Nil) -> None
      }
      property.decode(reader.recur, value)
    }
  }
}

pub fn template_object(
  factory: Factory,
  name: String,
  properties: List(TemplateObjectProperty(self, record)),
  construct: fn(TemplateReader(self, record)) -> Result(record, TreeError),
) -> Template(self, record) {
  let identifier = factory.scope <> "." <> name
  let fields = list.map(properties, fn(p) { #(p.key, p.field) }) |> sort_entries
  let errors = case
    list.length(list.unique(list.map(fields, fn(f) { f.0 })))
    == list.length(fields)
  {
    True -> []
    False -> [types.InvalidSchema("Duplicate object property")]
  }
  Template(
    True,
    list.flat_map(properties, fn(p) { p.references }),
    [identifier],
    [
      Concrete(
        identifier,
        schema.Object(fields),
        list.flat_map(properties, fn(p) { p.definitions }),
      ),
    ],
    list.flatten([
      name_errors(factory, name),
      errors,
      list.flat_map(properties, fn(p) { p.errors }),
    ]),
    fn(recur, mode, value) {
      use fields <- result.try(
        list.try_map(properties, fn(p) {
          result.map(p.encode(recur, mode, value), fn(encoded) {
            option.map(encoded, fn(encoded) { #(p.key, encoded) })
          })
        }),
      )
      Ok(types.ObjectValue(
        identifier,
        fields |> list.filter_map(option.to_result(_, Nil)) |> sort_entries,
      ))
    },
    fn(recur, value) {
      case value {
        types.ObjectValue(actual, fields) if actual == identifier ->
          construct(TemplateReader(
            ObjectReader(
              fields,
              list.map(properties, fn(p) { #(p.key, p.field) }),
            ),
            list.flat_map(properties, fn(p) { p.references }),
            recur,
          ))
        _ -> mismatch()
      }
    },
  )
}

pub fn template_object1(
  factory: Factory,
  name: String,
  construct: fn(a) -> record,
  p1: TemplateProperty(self, record, a),
) -> Template(self, record) {
  template_object(factory, name, [template_property(p1)], fn(reader) {
    use a <- result.try(template_read_property(reader, p1))
    Ok(construct(a))
  })
}

pub fn template_object2(
  factory: Factory,
  name: String,
  construct: fn(a, b) -> record,
  p1: TemplateProperty(self, record, a),
  p2: TemplateProperty(self, record, b),
) -> Template(self, record) {
  template_object(
    factory,
    name,
    [
      template_property(p1),
      template_property(p2),
    ],
    fn(reader) {
      use a <- result.try(template_read_property(reader, p1))
      use b <- result.try(template_read_property(reader, p2))
      Ok(construct(a, b))
    },
  )
}

pub fn template_array(
  factory: Factory,
  name: String,
  element: Template(self, a),
) -> Template(self, List(a)) {
  let identifier = factory.scope <> "." <> name
  Template(
    True,
    element.references,
    [identifier],
    [
      Concrete(
        identifier,
        schema.Array(schema.FieldSchema(schema.Sequence, element.identifiers)),
        element.definitions,
      ),
    ],
    list.append(name_errors(factory, name), element.errors),
    fn(recur, mode, values) {
      result.map(
        list.try_map(values, element.encode(recur, mode, _)),
        types.ArrayValue(identifier, _),
      )
    },
    fn(recur, value) {
      case value {
        types.ArrayValue(actual, values) if actual == identifier ->
          list.try_map(values, element.decode(recur, _))
        _ -> mismatch()
      }
    },
  )
}

pub fn template_map(
  factory: Factory,
  name: String,
  value: Template(self, a),
) -> Template(self, Dict(String, a)) {
  let identifier = factory.scope <> "." <> name
  Template(
    True,
    value.references,
    [identifier],
    [
      Concrete(
        identifier,
        schema.Map(schema.FieldSchema(schema.Optional, value.identifiers)),
        value.definitions,
      ),
    ],
    list.append(name_errors(factory, name), value.errors),
    fn(recur, mode, values) {
      use entries <- result.try(
        values
        |> dict.to_list
        |> sort_entries
        |> list.try_map(fn(entry) {
          result.map(value.encode(recur, mode, entry.1), fn(value) {
            #(entry.0, value)
          })
        }),
      )
      Ok(types.MapValue(identifier, entries))
    },
    fn(recur, snapshot) {
      case snapshot {
        types.MapValue(actual, entries) if actual == identifier -> {
          use entries <- result.try(
            list.try_map(entries, fn(entry) {
              result.map(value.decode(recur, entry.1), fn(value) {
                #(entry.0, value)
              })
            }),
          )
          Ok(dict.from_list(entries))
        }
        _ -> mismatch()
      }
    },
  )
}

pub opaque type TemplateVariant(self, sum) {
  TemplateVariant(
    identifiers: List(String),
    references: List(SelfIdentity),
    definitions: List(Definition),
    errors: List(TreeError),
    encode: fn(
      fn(EncodeMode, self) -> Result(TreeValue, TreeError),
      EncodeMode,
      sum,
    ) -> Result(Option(TreeValue), TreeError),
    decode: fn(fn(TreeValue) -> Result(self, TreeError), TreeValue) ->
      Result(sum, TreeError),
  )
}

pub fn template_variant(
  node: Template(self, a),
  inject: fn(a) -> sum,
  project: fn(sum) -> Option(a),
) -> TemplateVariant(self, sum) {
  TemplateVariant(
    node.identifiers,
    node.references,
    node.definitions,
    node.errors,
    fn(recur, mode, value) {
      case project(value) {
        None -> Ok(None)
        Some(value) -> result.map(node.encode(recur, mode, value), Some)
      }
    },
    fn(recur, value) { result.map(node.decode(recur, value), inject) },
  )
}

pub fn template_union(
  variants: List(TemplateVariant(self, sum)),
) -> Template(self, sum) {
  let identifiers = list.flat_map(variants, fn(v) { v.identifiers })
  let errors = case variants {
    [] -> [types.InvalidSchema("Union must have at least one variant")]
    _ ->
      case list.length(identifiers) == list.length(list.unique(identifiers)) {
        True -> []
        False -> [types.InvalidSchema("Union variants have overlapping types")]
      }
  }
  Template(
    False,
    list.flat_map(variants, fn(v) { v.references }),
    list.sort(identifiers, string.compare),
    list.flat_map(variants, fn(v) { v.definitions }),
    list.append(errors, list.flat_map(variants, fn(v) { v.errors })),
    fn(recur, mode, value) {
      use matches <- result.try(
        list.try_map(variants, fn(v) { v.encode(recur, mode, value) }),
      )
      case list.filter_map(matches, option.to_result(_, Nil)) {
        [value] -> Ok(value)
        _ ->
          Error(types.InvalidEdit(
            [],
            "Union value must match exactly one variant",
          ))
      }
    },
    fn(recur, value) {
      use variant <- result.try(
        list.find(variants, fn(v) {
          list.contains(v.identifiers, schema.value_identifier(value))
        })
        |> result.map_error(fn(_) {
          types.CorruptData("typed snapshot", "Unknown union variant")
        }),
      )
      variant.decode(recur, value)
    },
  )
}

pub fn string() -> Node(String) {
  leaf("string", schema.StringLeaf, types.StringValue, fn(value) {
    case value {
      types.StringValue(value) -> Ok(value)
      _ -> mismatch()
    }
  })
}

pub fn number() -> Node(Float) {
  leaf("number", schema.NumberLeaf, types.NumberValue, fn(value) {
    case value {
      types.NumberValue(value) -> Ok(value)
      _ -> mismatch()
    }
  })
}

pub fn boolean() -> Node(Bool) {
  leaf("boolean", schema.BooleanLeaf, types.BooleanValue, fn(value) {
    case value {
      types.BooleanValue(value) -> Ok(value)
      _ -> mismatch()
    }
  })
}

pub fn null() -> Node(Nil) {
  leaf("null", schema.NullLeaf, fn(_) { types.NullValue }, fn(value) {
    case value {
      types.NullValue -> Ok(Nil)
      _ -> mismatch()
    }
  })
}

pub fn handle() -> Node(handle.Reference) {
  leaf("handle", schema.HandleLeaf, types.HandleValue, fn(value) {
    case value {
      types.HandleValue(value) -> Ok(value)
      _ -> mismatch()
    }
  })
}

pub fn array(
  factory factory: Factory,
  name name: String,
  element element: Node(a),
) -> Node(List(a)) {
  let identifier = factory.scope <> "." <> name
  Node(
    True,
    [identifier],
    [
      Concrete(
        identifier,
        schema.Array(schema.FieldSchema(schema.Sequence, element.identifiers)),
        element.definitions,
      ),
    ],
    list.append(name_errors(factory, name), element.errors),
    fn(mode, values) {
      result.map(
        list.try_map(values, element.encode(mode, _)),
        types.ArrayValue(identifier, _),
      )
    },
    fn(value) {
      case value {
        types.ArrayValue(actual, values) if actual == identifier ->
          list.try_map(values, element.decode)
        _ -> mismatch()
      }
    },
  )
}

pub fn map(
  factory factory: Factory,
  name name: String,
  value value: Node(a),
) -> Node(Dict(String, a)) {
  let identifier = factory.scope <> "." <> name
  Node(
    True,
    [identifier],
    [
      Concrete(
        identifier,
        schema.Map(schema.FieldSchema(schema.Optional, value.identifiers)),
        value.definitions,
      ),
    ],
    list.append(name_errors(factory, name), value.errors),
    fn(mode, values) {
      use entries <- result.try(
        values
        |> dict.to_list
        |> sort_entries
        |> list.try_map(fn(entry) {
          result.map(value.encode(mode, entry.1), fn(value) {
            #(entry.0, value)
          })
        }),
      )
      Ok(types.MapValue(identifier, entries))
    },
    fn(snapshot) {
      case snapshot {
        types.MapValue(actual, entries) if actual == identifier -> {
          use entries <- result.try(
            list.try_map(entries, fn(entry) {
              result.map(value.decode(entry.1), fn(value) { #(entry.0, value) })
            }),
          )
          Ok(dict.from_list(entries))
        }
        _ -> mismatch()
      }
    },
  )
}

pub fn root(node node: Node(a)) -> Root(a) {
  Root(
    schema.FieldSchema(schema.Required, node.identifiers),
    node.definitions,
    node.errors,
    fn(mode, value) { result.map(node.encode(mode, value), Some) },
    fn(value) {
      case value {
        Some(value) -> node.decode(value)
        None -> mismatch()
      }
    },
  )
}

pub fn optional_root(node node: Node(a)) -> Root(Option(a)) {
  Root(
    schema.FieldSchema(schema.Optional, node.identifiers),
    node.definitions,
    node.errors,
    fn(mode, value) {
      case value {
        None -> Ok(None)
        Some(value) -> result.map(node.encode(mode, value), Some)
      }
    },
    fn(value) {
      case value {
        Some(value) -> result.map(node.decode(value), Some)
        None -> Ok(None)
      }
    },
  )
}

pub fn compile(root: Root(a)) -> Result(Compiled(a), TreeError) {
  use _ <- result.try(case root.errors {
    [error, ..] -> Error(error)
    [] -> Ok(Nil)
  })
  use graph <- result.try(collect_definitions(
    root.definitions,
    Graph(dict.new(), dict.new()),
  ))
  let document =
    json.object([
      #("version", json.int(2)),
      #(
        "nodes",
        json.object(
          graph.definitions
          |> dict.to_list
          |> sort_entries
          |> list.map(fn(entry) { #(entry.0, render_node(entry.1)) }),
        ),
      ),
      #("root", render_field(root.field)),
    ])
  use stored <- result.try(schema.stored_from_json(document))
  use view <- result.try(schema.view_from_json(document))
  Ok(Compiled(
    stored,
    view,
    Context(stored, graph.declarations),
    root.encode,
    root.decode,
  ))
}

type Graph {
  Graph(
    definitions: Dict(String, schema.NodeSchema),
    declarations: Dict(String, List(Definition)),
  )
}

fn collect_definitions(
  definitions: List(Definition),
  graph: Graph,
) -> Result(Graph, TreeError) {
  list.try_fold(definitions, graph, collect_definition)
}

fn collect_definition(
  graph: Graph,
  definition: Definition,
) -> Result(Graph, TreeError) {
  let Concrete(identifier, node, children) = definition
  use graph <- result.try(check_definition(graph, identifier, node))
  use graph <- result.try(collect_definitions(children, graph))
  Ok(remember_definition(graph, definition))
}

fn definition_identifier(definition: Definition) -> String {
  case definition {
    Concrete(identifier, _, _) -> identifier
  }
}

fn remember_definition(graph: Graph, definition: Definition) -> Graph {
  let identifier = definition_identifier(definition)
  let existing = dict.get(graph.declarations, identifier) |> result.unwrap([])
  case list.contains(existing, definition) {
    True -> graph
    False ->
      Graph(
        ..graph,
        declarations: dict.insert(graph.declarations, identifier, [
          definition,
          ..existing
        ]),
      )
  }
}

fn check_definition(
  graph: Graph,
  identifier: String,
  node: schema.NodeSchema,
) -> Result(Graph, TreeError) {
  let node = normalize(node)
  case dict.get(graph.definitions, identifier) {
    Ok(existing) if existing != node ->
      Error(types.InvalidSchema("Conflicting node definition: " <> identifier))
    Ok(_) | Error(Nil) ->
      Ok(
        Graph(
          ..graph,
          definitions: dict.insert(graph.definitions, identifier, node),
        ),
      )
  }
}

pub fn stored(compiled: Compiled(a)) -> schema.StoredSchema {
  compiled.stored
}

pub fn view(compiled: Compiled(a)) -> schema.ViewSchema {
  compiled.view
}

@internal
pub fn context(compiled: Compiled(a)) -> Context {
  compiled.context
}

/// Reuse complete declarations only. Other descriptors retain compilation.
/// Codecs remain owned by their typed descriptor.
@internal
pub fn compile_field(
  context: Context,
  root: Root(a),
) -> Result(FieldCodec(a), TreeError) {
  case
    root.errors == []
    && list.all(root.definitions, fn(definition) {
      // Names select a bucket. Membership checks the complete finite declaration.
      context.declarations
      |> dict.get(definition_identifier(definition))
      |> result.map(list.contains(_, definition))
      |> result.unwrap(False)
    })
  {
    False -> {
      use compiled <- result.try(compile(root))
      Ok(
        FieldCodec(
          fn(mode, value) {
            case mode {
              Snapshot -> encode(compiled, value)
              Construction -> encode_new(compiled, value)
            }
          },
          decode(compiled, _),
        ),
      )
    }
    True ->
      Ok(
        FieldCodec(
          fn(mode, value) {
            use encoded <- result.try(root.encode(mode, value))
            use _ <- result.try(schema.validate_field_value(
              context.stored,
              root.field,
              encoded,
              mode == Construction,
            ))
            Ok(encoded)
          },
          fn(value) {
            use _ <- result.try(schema.validate_field_value(
              context.stored,
              root.field,
              value,
              False,
            ))
            root.decode(value)
          },
        ),
      )
  }
}

@internal
pub fn encode_field(
  codec: FieldCodec(a),
  value: a,
) -> Result(Option(TreeValue), TreeError) {
  codec.encode(Snapshot, value)
}

@internal
pub fn encode_field_new(
  codec: FieldCodec(a),
  value: a,
) -> Result(Option(TreeValue), TreeError) {
  codec.encode(Construction, value)
}

@internal
pub fn decode_field(
  codec: FieldCodec(a),
  value: Option(TreeValue),
) -> Result(a, TreeError) {
  codec.decode(value)
}

@internal
pub fn property_root(property: Property(record, a)) -> Root(a) {
  let root = property.root
  case root.field.cardinality {
    schema.Identifier ->
      Root(
        ..root,
        field: schema.FieldSchema(schema.Required, root.field.allowed_types),
      )
    _ -> root
  }
}

@internal
pub fn property_definition(
  property: Property(record, a),
) -> #(String, schema.FieldSchema) {
  #(property.key, property.root.field)
}

@internal
pub fn allowed_types(node: Node(a)) -> List(String) {
  node.identifiers
}

@internal
pub fn root_cardinality(compiled: Compiled(a)) -> schema.Cardinality {
  schema.root_field_schema(compiled.stored).cardinality
}

pub fn encode(
  compiled: Compiled(a),
  value: a,
) -> Result(Option(TreeValue), TreeError) {
  use encoded <- result.try(compiled.encode(Snapshot, value))
  use _ <- result.try(schema.validate_root_field(compiled.stored, encoded))
  Ok(encoded)
}

pub fn encode_new(
  compiled: Compiled(a),
  value: a,
) -> Result(Option(TreeValue), TreeError) {
  use encoded <- result.try(compiled.encode(Construction, value))
  use _ <- result.try(schema.validate_root_construction(
    compiled.stored,
    encoded,
  ))
  Ok(encoded)
}

pub fn decode(
  compiled: Compiled(a),
  value: Option(TreeValue),
) -> Result(a, TreeError) {
  use _ <- result.try(schema.validate_root_field(compiled.stored, value))
  compiled.decode(value)
}

fn sort_entries(entries: List(#(String, a))) -> List(#(String, a)) {
  list.sort(entries, fn(a, b) { string.compare(a.0, b.0) })
}

fn normalize(node: schema.NodeSchema) -> schema.NodeSchema {
  case node {
    schema.Object(fields) -> schema.Object(sort_entries(fields))
    _ -> node
  }
}

fn render_field(field: schema.FieldSchema) -> json.Json {
  let kind = case field.cardinality {
    schema.Required -> "Value"
    schema.Optional -> "Optional"
    schema.Sequence -> "Sequence"
    schema.Identifier -> "Identifier"
  }
  json.object([
    #("kind", json.string(kind)),
    #("types", json.array(field.allowed_types, json.string)),
  ])
}

fn render_node(node: schema.NodeSchema) -> json.Json {
  let kind = case node {
    schema.Leaf(kind) -> {
      let code = case kind {
        schema.NumberLeaf -> 0
        schema.StringLeaf -> 1
        schema.BooleanLeaf -> 2
        schema.HandleLeaf -> 3
        schema.NullLeaf -> 4
      }
      json.object([#("leaf", json.int(code))])
    }
    schema.Object(fields) ->
      json.object([
        #(
          "object",
          json.object(
            list.map(fields, fn(entry) { #(entry.0, render_field(entry.1)) }),
          ),
        ),
      ])
    schema.Array(elements) ->
      json.object([#("object", json.object([#("", render_field(elements))]))])
    schema.Map(entries) -> json.object([#("map", render_field(entries))])
  }
  json.object([#("kind", kind)])
}
