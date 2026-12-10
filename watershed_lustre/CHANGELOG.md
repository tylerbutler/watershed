# watershed_lustre changelog

## v0.2.0 - 2026-12-10

### Added

- Claims writes (`try_set_claim`, `compare_and_set_claim`) as Lustre effects that deliver a `claims_kernel.ClaimOutcome` to the app's own `Msg` type.
- Use `subscribe_cancellable` with a sequenced channel or typed field registration to receive the token needed to stop that subscription without closing the document.

### Changed

- Rename the internal identifiers and doc-comment examples that carried `op`, `seq`, and `doc` abbreviations, so they match the expanded `watershed` API. No public signature or labelled argument changed.

### Fixed

- Refresh the locked transport and CRDT dependencies.

Use Gun 2.8.0 and Cowlib 2.22.0 to remediate CVE-2026-113431 in the locked dependency graph, and include the compatible Lattice and Lustre updates.
- Keep unrelated concurrent remote text when a textarea receives more input after IME composition, and use selection and input metadata to target the intended repeated characters. Rejected browser input is available through `textarea.rejected_value` for recovery.

### Dependencies

- Updated watershed to 0.2.0

## Unreleased

- **Breaking:** SharedTree `create`, `create_dev`, and `open` effects accept
  `schema_builder.Root(a)` declarations instead of `Compiled(a)`. Compilation
  runs when the effect is performed, and schema failures reach the existing
  result callback as `tree/error.InvalidSchema`.
