# watershed changelog

## Unreleased

- **Breaking:** Rename `SharedRichText` to `RichTextOt`. Use `rich_text_ot`
  and the `*_rich_text_ot` APIs. The `richTextOt` channel tag replaces
  `richText`, so old clients and saved rich-text channels are not compatible.

- **Breaking:** Rename `SharedSequence` to `SequenceCrdt` and `SharedText` to
  `TextCrdt`. Use `sequence_crdt_*` and `text_crdt_*` for their operations.
  The new `sequenceCrdt` and `textCrdt` channel and operation tags are not
  compatible with old clients or saved channels.

- **Breaking:** Rename `RegisterCollection` to `RegisterMap` on both targets
  and in the Lustre adapter. Use `register_map_*` for register operations.
  The new `registerMap` and `registerMapWrite` wire tags are not compatible
  with old clients or saved register maps.

- **Breaking:** Rename `OrderedCollection` to `FifoWorkQueue` on both targets
  and in the Lustre adapter. Use `fifo_work_queue_*` for queue operations,
  including `fifo_work_queue_items` to read queued items. The channel and
  operation wire tags change; old clients and saved queues are not compatible.

- Add optional argument labels to SharedTree schema-authoring builders, so
  declarations can name their factory, type, element, property, and projection
  functions at call sites. Existing positional calls remain supported.

- **Breaking:** High-level SharedTree creation, opening, inspection, and
  resolution APIs accept `schema_builder.Root(a)` instead of `Compiled(a)`.
  Pass the root declaration directly; the API compiles it and reports
  declaration failures as `tree/error.InvalidSchema`. Explicit compilation
  remains available for snapshot codecs and low-level runtime APIs.
