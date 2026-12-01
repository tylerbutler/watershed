import gleam/option.{None, Some}
import penlight
import shared_tree_cli
import shared_tree_cli/schema as note
import watershed/tree/schema
import watershed/tree/schema_builder as builder
import watershed/tree/types

pub fn main() -> Nil {
  penlight.main()
}

pub fn initial_tree_matches_view_test() -> Nil {
  let assert Ok(compiled) = builder.compile(note.configuration())
  let initial = note.initial()
  let assert Ok(Some(encoded)) = builder.encode_new(compiled, initial)
  assert encoded
    == types.ObjectValue("shared_tree_cli.Note", [
      #("title", types.StringValue("Created without an SDK seed")),
    ])
  assert builder.decode(compiled, Some(encoded))
    == Ok(note.Note("Created without an SDK seed", None))
  assert schema.validate_root_field(builder.stored(compiled), Some(encoded))
    == Ok(Nil)
  assert schema.can_view(builder.stored(compiled), builder.view(compiled))
    == Ok(Nil)
}

pub fn optional_note_can_be_absent_test() -> Nil {
  let assert Ok(compiled) = builder.compile(note.configuration())
  assert schema.validate_field(
      builder.stored(compiled),
      "shared_tree_cli.Note",
      "note",
      None,
    )
    == Ok(Nil)
}

pub fn compiled_creation_preserves_the_declared_document_test() -> Nil {
  let assert Ok(compiled) = builder.compile(note.configuration())
  let initial = note.Note("Created", Some("Present"))
  let assert Ok(Some(encoded)) = builder.encode_new(compiled, initial)
  assert schema.validate_root_field(builder.stored(compiled), Some(encoded))
    == Ok(Nil)
  assert builder.decode(compiled, Some(encoded)) == Ok(initial)
}

pub fn title_descriptor_matches_schema_test() -> Nil {
  let #(key, _) = builder.property_definition(note.title())
  assert key == "title"
  let assert Ok(compiled) =
    note.title() |> builder.property_root |> builder.compile
  assert builder.encode(compiled, "Edited")
    == Ok(Some(types.StringValue("Edited")))
}

pub fn incompatible_root_is_rejected_test() -> Nil {
  let assert Ok(compiled) = builder.compile(note.configuration())
  let assert Error(_) =
    schema.validate_root(
      builder.stored(compiled),
      types.StringValue("not an object"),
    )
  let assert Error(_) =
    builder.decode(compiled, Some(types.StringValue("not an object")))
  Nil
}

pub fn command_parsing_test() -> Nil {
  assert shared_tree_cli.parse(["create"]) == Ok(shared_tree_cli.Create)
  assert shared_tree_cli.parse(["open", "doc"])
    == Ok(shared_tree_cli.Open("doc"))
  assert shared_tree_cli.parse(["set-title", "doc", "New title"])
    == Ok(shared_tree_cli.SetTitle("doc", "New title"))
  let assert Error(_) = shared_tree_cli.parse([])
  let assert Error(_) = shared_tree_cli.parse(["open"])
  let assert Error(_) = shared_tree_cli.parse(["open", ""])
  let assert Error(_) = shared_tree_cli.parse(["create", "doc"])
  Nil
}
