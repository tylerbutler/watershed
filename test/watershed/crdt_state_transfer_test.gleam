import gleam/list
import gleam/string
import test_support/expect
import watershed/crdt_state_transfer as transfer
import watershed/crdt_wire

fn scope(from: String) -> transfer.Scope {
  transfer.Scope("room", from, from <> "-session", 1)
}

fn chunk(index: Int, data: String) -> crdt_wire.Chunk {
  crdt_wire.Chunk(
    "transfer-1",
    index,
    2,
    3,
    2,
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    data,
  )
}

pub fn issue36_assembler_reordering_and_identical_duplicate_preserve_exact_bytes_test() -> Nil {
  let pool = transfer.new(transfer.DocumentTransfers)
  let #(pool, outcome) = transfer.accept(pool, scope("a"), chunk(1, "Yw=="), 0)
  outcome |> expect.to_equal(Ok(transfer.Incomplete))
  transfer.reservations(pool) |> expect.to_equal(#(1, 3, 2))
  let #(pool, outcome) = transfer.accept(pool, scope("a"), chunk(1, "Yw=="), 1)
  outcome |> expect.to_equal(Ok(transfer.Incomplete))
  transfer.reservations(pool) |> expect.to_equal(#(1, 3, 2))
  let #(pool, outcome) = transfer.accept(pool, scope("a"), chunk(0, "YWI="), 2)
  outcome |> expect.to_equal(Ok(transfer.Complete("abc")))
  transfer.reservations(pool) |> expect.to_equal(#(0, 0, 0))
}

pub fn issue36_completed_transfer_duplicates_do_not_reopen_or_repeat_completion_test() -> Nil {
  let #(pool, _) =
    transfer.accept(
      transfer.new(transfer.DocumentTransfers),
      scope("a"),
      chunk(0, "YWI="),
      0,
    )
  let #(pool, outcome) = transfer.accept(pool, scope("a"), chunk(1, "Yw=="), 1)
  outcome |> expect.to_equal(Ok(transfer.Complete("abc")))
  let #(pool, outcome) = transfer.accept(pool, scope("a"), chunk(0, "YWI="), 2)
  outcome |> expect.to_be_ok()
  transfer.reservations(pool) |> expect.to_equal(#(0, 0, 0))
  let #(pool, outcome) = transfer.accept(pool, scope("a"), chunk(1, "Yw=="), 3)
  outcome |> expect.to_be_ok()
  case outcome {
    Ok(transfer.Complete(_)) -> True
    _ -> False
  }
  |> expect.to_be_false()
  transfer.reservations(pool) |> expect.to_equal(#(0, 0, 0))
  let first = crdt_wire.Chunk(..chunk(0, "YWI="), transfer_id: "transfer-2")
  let last = crdt_wire.Chunk(..chunk(1, "Yw=="), transfer_id: "transfer-2")
  let #(pool, outcome) = transfer.accept(pool, scope("a"), first, 4)
  outcome |> expect.to_equal(Ok(transfer.Incomplete))
  transfer.reservations(pool) |> expect.to_equal(#(1, 3, 2))
  let #(pool, outcome) = transfer.accept(pool, scope("a"), last, 5)
  outcome |> expect.to_equal(Ok(transfer.Complete("abc")))
  transfer.reservations(pool) |> expect.to_equal(#(0, 0, 0))
}

pub fn issue36_assembler_conflicting_duplicate_releases_only_its_reservation_test() -> Nil {
  let #(pool, _) =
    transfer.accept(
      transfer.new(transfer.DocumentTransfers),
      scope("a"),
      chunk(0, "YWI="),
      0,
    )
  let #(pool, _) = transfer.accept(pool, scope("b"), chunk(0, "YWI="), 0)
  let #(pool, outcome) = transfer.accept(pool, scope("a"), chunk(0, "eHg="), 1)
  outcome |> expect.to_be_error()
  transfer.reservations(pool) |> expect.to_equal(#(1, 3, 2))
  let #(pool, outcome) = transfer.accept(pool, scope("b"), chunk(1, "Yw=="), 2)
  outcome |> expect.to_equal(Ok(transfer.Complete("abc")))
  transfer.reservations(pool) |> expect.to_equal(#(0, 0, 0))
}

pub fn issue36_completed_transfer_rejects_conflicting_duplicate_bytes_test() -> Nil {
  let #(pool, _) =
    transfer.accept(
      transfer.new(transfer.DocumentTransfers),
      scope("a"),
      chunk(0, "YWI="),
      0,
    )
  let #(pool, _) = transfer.accept(pool, scope("a"), chunk(1, "Yw=="), 1)
  let #(pool, outcome) = transfer.accept(pool, scope("a"), chunk(0, "eHg="), 2)
  outcome |> expect.to_be_error()
  transfer.reservations(pool) |> expect.to_equal(#(0, 0, 0))
}

pub fn issue36_completed_duplicate_preserves_newer_ordered_assembly_test() -> Nil {
  let #(pool, _) =
    transfer.accept_ordered(
      transfer.new(transfer.DocumentTransfers),
      scope("a"),
      chunk(0, "YWI="),
      0,
      4,
    )
  let #(pool, outcome) =
    transfer.accept_ordered(pool, scope("a"), chunk(1, "Yw=="), 1, 4)
  outcome |> expect.to_equal(Ok(transfer.Complete("abc")))
  let first = crdt_wire.Chunk(..chunk(0, "YWI="), transfer_id: "transfer-2")
  let last = crdt_wire.Chunk(..chunk(1, "Yw=="), transfer_id: "transfer-2")
  let #(pool, _) = transfer.accept_ordered(pool, scope("a"), first, 2, 6)
  let #(pool, outcome) =
    transfer.accept_ordered(pool, scope("a"), chunk(0, "YWI="), 3, 4)
  outcome |> expect.to_equal(Ok(transfer.Duplicate))
  transfer.reservations(pool) |> expect.to_equal(#(1, 3, 2))
  let #(pool, outcome) = transfer.accept_ordered(pool, scope("a"), last, 4, 6)
  outcome |> expect.to_equal(Ok(transfer.Complete("abc")))
  let #(_, outcome) =
    transfer.accept_ordered(pool, scope("a"), chunk(0, "YWI="), 5, 7)
  outcome |> expect.to_be_error()
  Nil
}

pub fn issue36_assembler_expiry_does_not_extend_on_duplicates_test() -> Nil {
  let #(pool, _) =
    transfer.accept(
      transfer.new(transfer.DocumentTransfers),
      scope("a"),
      chunk(0, "YWI="),
      0,
    )
  let #(pool, _) = transfer.accept(pool, scope("a"), chunk(0, "YWI="), 29_999)
  let #(pool, expired) = transfer.expire(pool, 30_000)
  expired |> expect.to_equal([scope("a")])
  transfer.reservations(pool) |> expect.to_equal(#(0, 0, 0))
}

pub fn issue36_assembler_third_document_transfer_is_refused_without_eviction_test() -> Nil {
  let #(pool, _) =
    transfer.accept(
      transfer.new(transfer.DocumentTransfers),
      scope("a"),
      chunk(0, "YWI="),
      0,
    )
  let #(pool, _) = transfer.accept(pool, scope("b"), chunk(0, "YWI="), 0)
  let #(pool, outcome) = transfer.accept(pool, scope("c"), chunk(0, "YWI="), 0)
  outcome |> expect.to_be_error()
  transfer.reservations(pool) |> expect.to_equal(#(2, 6, 4))
}

pub fn issue36_assembler_verifies_checksum_before_completion_and_releases_failure_test() -> Nil {
  let #(pool, _) =
    transfer.accept(
      transfer.new(transfer.DocumentTransfers),
      scope("a"),
      chunk(0, "eHg="),
      0,
    )
  let #(pool, outcome) = transfer.accept(pool, scope("a"), chunk(1, "Yw=="), 1)
  outcome |> expect.to_be_error()
  transfer.reservations(pool) |> expect.to_equal(#(0, 0, 0))
}

pub fn issue36_assembler_relay_room_reservation_is_unique_across_publishers_test() -> Nil {
  let #(pool, _) =
    transfer.accept(
      transfer.new(transfer.RelayPublications),
      scope("a"),
      chunk(0, "YWI="),
      0,
    )
  let #(pool, outcome) = transfer.accept(pool, scope("b"), chunk(0, "YWI="), 0)
  outcome |> expect.to_be_error()
  transfer.reservations(pool) |> expect.to_equal(#(1, 3, 2))
  let pool = transfer.release(pool, scope("a"))
  let #(pool, outcome) = transfer.accept(pool, scope("b"), chunk(0, "YWI="), 1)
  outcome |> expect.to_equal(Ok(transfer.Incomplete))
  transfer.reservations(pool) |> expect.to_equal(#(1, 3, 2))
}

pub fn issue36_assembler_generation_replacement_requires_explicit_cleanup_test() -> Nil {
  let old = scope("a")
  let next = transfer.Scope(..old, generation: 2)
  let #(pool, _) =
    transfer.accept(
      transfer.new(transfer.DocumentTransfers),
      old,
      chunk(0, "YWI="),
      0,
    )
  let #(pool, outcome) = transfer.accept(pool, next, chunk(0, "YWI="), 1)
  outcome |> expect.to_be_error()
  transfer.reservations(pool) |> expect.to_equal(#(1, 3, 2))
  let pool = transfer.release(pool, old)
  let #(pool, outcome) = transfer.accept(pool, next, chunk(0, "YWI="), 2)
  outcome |> expect.to_equal(Ok(transfer.Incomplete))
  transfer.reservations(pool) |> expect.to_equal(#(1, 3, 2))
}

pub fn issue36_assembler_reserves_declared_payload_and_record_limits_before_allocation_test() -> Nil {
  let #(pool, _) =
    transfer.accept(
      transfer.new(transfer.DocumentTransfers),
      scope("a"),
      chunk(0, "YWI="),
      0,
    )
  let #(pool, _) = transfer.accept(pool, scope("a"), chunk(1, "Yw=="), 1)
  let large =
    crdt_wire.Chunk(
      "large",
      0,
      1024,
      16_777_216,
      16_384,
      string.repeat("0", 64),
      string.repeat("A", 21_846) <> "==",
    )
  let #(pool, outcome) = transfer.accept(pool, scope("a"), large, 0)
  outcome |> expect.to_equal(Ok(transfer.Incomplete))
  let #(pool, outcome) = transfer.accept(pool, scope("b"), large, 0)
  outcome |> expect.to_equal(Ok(transfer.Incomplete))
  transfer.reservations(pool) |> expect.to_equal(#(2, 33_554_432, 2048))
  transfer.completed_duplicate(pool, scope("a"), chunk(0, "YWI="))
  |> expect.to_equal(Ok(False))
  let #(pool, outcome) = transfer.accept(pool, scope("c"), large, 0)
  outcome |> expect.to_be_error()
  transfer.reservations(pool) |> expect.to_equal(#(2, 33_554_432, 2048))
}

pub fn issue36_assembler_relay_metadata_budget_is_aggregate_across_rooms_test() -> Nil {
  let tiny =
    crdt_wire.Chunk("tiny", 0, 1024, 1024, 1, string.repeat("0", 64), "eA==")
  let pool =
    list.fold(
      ["a", "b", "c", "d"],
      transfer.new(transfer.RelayPublications),
      fn(pool, room) {
        let owner = transfer.Scope(room, "owner", "session", 1)
        let #(pool, outcome) = transfer.accept(pool, owner, tiny, 0)
        outcome |> expect.to_equal(Ok(transfer.Incomplete))
        pool
      },
    )
  transfer.reservations(pool) |> expect.to_equal(#(4, 4096, 4096))
  let #(pool, outcome) =
    transfer.accept(pool, transfer.Scope("e", "owner", "session", 1), tiny, 0)
  outcome |> expect.to_be_error()
  transfer.reservations(pool) |> expect.to_equal(#(4, 4096, 4096))
}

pub fn issue36_assembler_refuses_non_utf8_before_payload_decoding_test() -> Nil {
  let invalid =
    crdt_wire.Chunk("invalid", 0, 1, 1, 1, string.repeat("0", 64), "/w==")
  let #(pool, outcome) =
    transfer.accept(
      transfer.new(transfer.DocumentTransfers),
      scope("a"),
      invalid,
      0,
    )
  outcome |> expect.to_be_error()
  transfer.reservations(pool) |> expect.to_equal(#(0, 0, 0))
}
