//// Deterministic claims tests for the tutorial retro board.
////
//// The browser app and this suite share the same board helpers.
//// The sluice runs the shared state in memory.

import gleam/list
import gleam/option.{Some}
import gleam/result
import gleeunit/should

import retro_tutorial_lustre/board
import retro_tutorial_lustre/document_schema
import watershed.{type Document, type OrMap}
import watershed/or_map_kernel
import watershed/sluice_js.{type Sluice}

type Channels {
  Channels(notes: OrMap, votes: OrMap)
}

// docs:snippet-start retro-convergence-room
fn room(
  name: String,
) -> #(
  Sluice,
  Document(document_schema.BoardDocument),
  Document(document_schema.BoardDocument),
  Channels,
  Channels,
) {
  let sluice = sluice_js.start(tenant: "default", document: name)
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let root = watershed.root_typed(document_a)
  watershed.set_field(root, document_schema.title(), "Sprint retro")
  let assert Ok(notes) =
    watershed.create_or_map(document_a, or_map_kernel.RegisterMode)
  let assert Ok(Nil) =
    watershed.set_or_map_field(root, document_schema.notes(), notes)
  let assert Ok(votes) =
    watershed.create_or_map(document_a, or_map_kernel.TallyMode)
  let assert Ok(Nil) =
    watershed.set_or_map_field(root, document_schema.votes(), votes)
  sluice_js.settle(sluice)

  #(
    sluice,
    document_a,
    document_b,
    channels_of(document_a),
    channels_of(document_b),
  )
}

// docs:snippet-end retro-convergence-room

// docs:snippet-start retro-convergence-channels-of
fn channels_of(document: Document(document_schema.BoardDocument)) -> Channels {
  let root = watershed.root_typed(document)
  let assert Ok(Some(notes)) =
    watershed.resolve_or_map_field(document, root, document_schema.notes())
  let assert Ok(Some(votes)) =
    watershed.resolve_or_map_field(document, root, document_schema.votes())
  Channels(notes:, votes:)
}

// docs:snippet-end retro-convergence-channels-of

// docs:snippet-start retro-convergence-board-of
fn board_of(
  document: Document(document_schema.BoardDocument),
  channels: Channels,
) -> board.Snapshot {
  let root = watershed.root_typed(document)
  let assert Ok(Some(title)) =
    watershed.get_field(root, document_schema.title())
  let assert Ok(board) =
    board.snapshot_from_channels(title, channels.notes, channels.votes)
  board
}

// docs:snippet-end retro-convergence-board-of

// docs:snippet-start retro-convergence-add-race
pub fn concurrent_adds_keep_both_notes_test() -> Nil {
  let #(sluice, document_a, document_b, a, b) = room("retro-tutorial-adds")

  let first =
    board.add_note(
      a.notes,
      "user-a",
      "deploys got faster",
      board.WentWell,
      1000,
      1,
    )
  let second =
    board.add_note(
      b.notes,
      "user-b",
      "standup stayed short",
      board.WentWell,
      1000,
      1,
    )
  sluice_js.settle(sluice)

  let board_a = board_of(document_a, a)
  let board_b = board_of(document_b, b)

  board_a |> should.equal(board_b)
  board.note_count(board_a) |> should.equal(2)
  let assert Ok(_) = board.find_card(board_a, first)
  let assert Ok(_) = board.find_card(board_a, second)
  board.cards_for(board_a, board.WentWell)
  |> list.length
  |> should.equal(2)
}

// docs:snippet-end retro-convergence-add-race

// docs:snippet-start retro-convergence-vote-race
pub fn concurrent_plus_plus_minus_votes_settle_at_plus_one_test() -> Nil {
  let #(sluice, document_a, document_b, a, b) = room("retro-tutorial-votes")

  let id =
    board.add_note(
      a.notes,
      "user-a",
      "ship week went smoothly",
      board.WentWell,
      1000,
      1,
    )
  sluice_js.settle(sluice)

  board.upvote(a.votes, id)
  board.upvote(b.votes, id)
  board.downvote(b.votes, id)
  sluice_js.settle(sluice)

  let board_a = board_of(document_a, a)
  let board_b = board_of(document_b, b)

  board_a |> should.equal(board_b)
  let assert Ok(card) = board.find_card(board_a, id)
  card.votes |> should.equal(1)
}

// docs:snippet-end retro-convergence-vote-race

pub fn snapshot_returns_error_for_wrong_mode_notes_test() -> Nil {
  // notes must be RegisterMode; a TallyMode map with entries yields Error.
  let sluice = sluice_js.start(tenant: "default", document: "retro-bad-notes")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let assert Ok(wrong_notes) =
    watershed.create_or_map(document, or_map_kernel.TallyMode)
  watershed.or_map_increment(wrong_notes, "note-1", 1)
  let assert Ok(votes) =
    watershed.create_or_map(document, or_map_kernel.TallyMode)
  board.snapshot_from_channels("test", wrong_notes, votes)
  |> result.is_error
  |> should.be_true
}

pub fn snapshot_returns_error_for_wrong_mode_votes_test() -> Nil {
  // votes must be TallyMode; a RegisterMode map with entries yields Error.
  let sluice = sluice_js.start(tenant: "default", document: "retro-bad-votes")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let assert Ok(notes) =
    watershed.create_or_map(document, or_map_kernel.RegisterMode)
  // wrong_votes is RegisterMode — add_note populates it with Register entries.
  let assert Ok(wrong_votes) =
    watershed.create_or_map(document, or_map_kernel.RegisterMode)
  board.add_note(wrong_votes, "user-a", "setup", board.WentWell, 1, 1)
  board.snapshot_from_channels("test", notes, wrong_votes)
  |> result.is_error
  |> should.be_true
}
