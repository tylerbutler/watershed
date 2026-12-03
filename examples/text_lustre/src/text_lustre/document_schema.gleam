//// Typed schema for the collaborative text root document.
////
//// The root map carries one plain value (`title`, the document's display name)
//// and one handle to the nested `body` text channel. Declaring both slots here
//// lets `ensure_field` and `ensure_text_crdt` bootstrap the document from the field
//// alone, with no hand-written key constants in the app — and, crucially,
//// every tab resolves the *same* `body` channel through `ensure_text_crdt`, so
//// joiners converge on one shared document instead of seeding rivals.

import gleam/dynamic/decode
import gleam/json
import watershed/schema.{type ChannelField, type Field, type TextCrdtChannel}

/// Phantom tag scoping every field below to the text-editor root map.
pub type TextDocument

/// The document's display name, shown in the header.
pub fn title() -> Field(TextDocument, String) {
  schema.field("title", json.string, decode.string)
}

/// The collaborative plain-text body — the `TextCrdt` this example exists to
/// demonstrate.
pub fn body() -> ChannelField(TextDocument, TextCrdtChannel) {
  schema.channel_field("body")
}
