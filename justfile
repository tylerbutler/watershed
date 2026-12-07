# Gleam DDS client toolkit for Erlang and JavaScript runtimes

# === ALIASES ===
alias b := build
alias t := test
alias f := format
alias l := lint
alias c := clean

# Default recipe
default:
    @just --list

# === STANDARD RECIPES ===

# Compile the project
build: _build-gleam _build-bundles

# `trellis run` fans the Gleam compile across every member in dependency order.
# `watershed` and `shared_tree_cli` belong to both target families. Each target
# has its own task and exclusions — see `[tools.trellis.exclude]` in gleam.toml.
# A new package under examples/ is picked up here for free.
_build-gleam:
    trellis run build-erlang
    trellis run build-javascript

# The browser bundles. Trellis runs the pnpm script from each example's own
# directory, so pnpm uses that example's workspace and lockfile.
_build-bundles:
    trellis run bundle --serial

# Cold path-dependency resolution can exhaust Hex's per-minute API allowance.
# Keep CI prefetch serial and retry only that diagnostic, once after a window.
_ci-deps:
    #!/usr/bin/env bash
    set -euo pipefail
    trellis exec --serial -- bash -eu -c '
      for attempt in 1 2; do
        if output=$(gleam deps download 2>&1); then
          printf "%s\n" "$output"
          exit 0
        else
          status=$?
        fi
        printf "%s\n" "$output" >&2
        if [ "$attempt" -eq 2 ] || ! grep -Fq \
          "The rate limit for the Hex API has been exceeded" <<<"$output"; then
          exit "$status"
        fi
        printf "%s\n" "Hex API rate limit reached; retrying dependency download once after 60 seconds." >&2
        sleep 60
      done
    '

# Run tests
test: _test-gleam _test-js _test-compile-fail _test-website-snippets

# Every member with a `test/` directory, each on the target its own gleam.toml
# pins. This covers the Lustre bindings package (grapheme diff, UTF-16 offset
# conversion) and the app-level example suites, which are gleeunit on the JS
# target driven by the in-memory sluice, so they need no server and no browser.
# Suite-less packages are excluded in gleam.toml; everything else is automatic.
_test-gleam:
    trellis run test

# The JS-target suite for `watershed` itself. `gleam.toml` pins
# `target = "erlang"`, so the `@target(javascript)` tests — chiefly the sluice
# driver suite — only run when the target is named explicitly. They are a
# separate suite, not a re-run: neither target sees the other's tests.
_test-js:
    trellis run test --target javascript watershed
    node --experimental-vm-modules --test test/watershed/transport_lifecycle.test.mjs test/watershed/signaling_lifecycle.test.mjs
    node smoke/runtime_callbacks.mjs
    node smoke/shared_tree_storage.mjs
    node smoke/shared_tree_bootstrap.mjs
    node smoke/shared_tree_creation.mjs
    node smoke/shared_tree_hot_paths.mjs
    node smoke/runtime_bootstrap.mjs

# The one guarantee no ordinary test can make: that *wrong* code is rejected.
# `tools/compile-fail/two_root_tags` views one document's root through two
# schemas, which `Document(root)` exists to forbid. Compile-fail fixtures are
# excluded from Trellis membership (see [tools.trellis.exclude]."@members");
# this recipe builds them and requires the stated type error. The diagnostic
# checks stop a typo from making this green for the wrong cause.
_test-compile-fail:
    #!/usr/bin/env bash
    set -uo pipefail
    out=$(cd tools/compile-fail/two_root_tags && gleam build --target javascript 2>&1)
    if [ $? -eq 0 ]; then
      echo "FAIL: two_root_tags compiled. A document now admits two root schemas."
      exit 1
    fi
    if ! grep -q 'Field(Sudoku, String)' <<<"$out"; then
      echo "FAIL: two_root_tags failed to build, but not with the expected type error:"
      echo "$out"
      exit 1
    fi
    echo "ok  two_root_tags is rejected, as it must be"
    out=$(cd tools/compile-fail/incompatible_port_connection && gleam build --target javascript 2>&1)
    if [ $? -eq 0 ]; then
      echo "FAIL: incompatible_port_connection compiled. Different payload types now connect."
      exit 1
    fi
    if ! grep -q 'Input(Int)' <<<"$out"; then
      echo "FAIL: incompatible_port_connection failed, but not with the expected type error:"
      echo "$out"
      exit 1
    fi
    echo "ok  incompatible port payload types are rejected"
    check_typed_tree_failure() {
      package=$1
      target=$2
      expected=$3
      reason=$4
      out=$(cd "tools/compile-fail/$package" && gleam build --target "$target" 2>&1)
      if [ $? -eq 0 ]; then
        echo "FAIL: $package compiled for $target. $reason"
        exit 1
      fi
      if ! grep -q 'error: Type mismatch' <<<"$out" \
        || ! grep -Fq "$expected" <<<"$out" \
        || grep -Eq 'Unknown module|Unknown import|Syntax error|Target support mismatch' <<<"$out"; then
        echo "FAIL: $package failed for $target, but not with the expected type error:"
        echo "$out"
        exit 1
      fi
      if [ "$package" = typed_tree_required_clear ] \
        && { ! grep -Fq 'Some(42)' <<<"$out" || ! grep -Fq '    Option(Int)' <<<"$out"; }; then
        echo "FAIL: $package did not reject the invalid optional property value:"
        echo "$out"
        exit 1
      fi
      echo "ok  $package is rejected for $target"
    }
    for target in javascript erlang; do
      check_typed_tree_failure typed_tree_wrong_schema "$target" \
        'builder.Property(Other, String)' \
        'A property from another record now applies to this node.'
      check_typed_tree_failure typed_tree_wrong_value "$target" \
        'Found type:'$'\n''    Int' \
        'A field now accepts a value of the wrong type.'
      check_typed_tree_failure typed_tree_required_clear "$target" \
        'Option(' \
        'A required field can now be cleared.'
      check_typed_tree_failure shared_tree_raw_edit "$target" \
        'List(String)' \
        'A raw path now applies to a typed node.'
      check_typed_tree_failure incompatible_tree_object_reader "$target" \
        'builder.Property(Card, String)' \
        'An object reader now accepts a property from another record.'
    done
    for target in javascript erlang; do
      for fixture in incompatible_tree_property incompatible_tree_constructor incompatible_tree_root incompatible_tree_union incompatible_tree_recursive incompatible_tree_live_property incompatible_tree_live_insert; do
        out=$(cd "tools/compile-fail/$fixture" && gleam build --target "$target" 2>&1)
        if [ $? -eq 0 ]; then
          echo "FAIL: $fixture compiled. The typed tree API accepted an invalid value."
          exit 1
        fi
        case "$fixture" in
          incompatible_tree_property) expected='fn(Note) -> String'; found='fn(Note) -> Int' ;;
          incompatible_tree_constructor) expected='builder.Property(Note, Int)'; found='builder.Property(Note, String)' ;;
          incompatible_tree_root) expected='    String'; found='    Int' ;;
          incompatible_tree_union) expected='    String'; found='    Float' ;;
          incompatible_tree_recursive) expected='builder.Node(String)'; found='builder.Node(Float)' ;;
          incompatible_tree_live_property) expected='builder.Property(Card, String)'; found='builder.Property(Person, String)' ;;
          incompatible_tree_live_insert) expected='    List(Card)'; found='    List(live.Ref(Card))' ;;
        esac
        if ! grep -q 'error: Type mismatch' <<<"$out" || ! grep -Fq "$expected" <<<"$out" || ! grep -Fq "$found" <<<"$out"; then
          echo "FAIL: $fixture failed without its expected type diagnostic:"
          echo "$out"
          exit 1
        fi
        if [ "$fixture" = incompatible_tree_live_insert ] \
          && { ! grep -Fq '"not a card"' <<<"$out" || ! grep -Fq '    List(Card)' <<<"$out" || ! grep -Fq '    List(String)' <<<"$out"; }; then
          echo "FAIL: $fixture did not reject the wrong collection element value:"
          echo "$out"
          exit 1
        fi
        echo "ok  $fixture is rejected for its intended type mismatch on $target"
      done
    done

# Build the source-backed snippets, then run every registered website test.
# The Node registry covers the snippet drift gates and component contracts;
# the browser registry covers the built-site integration scenarios.
_test-website-snippets: snippets
    cd tools/website-samples && gleam test
    cd website && pnpm check:types && pnpm test:unit && pnpm test:integration:browser

# Generate the website's snippet manifest from `website/snippets.json`.
# The output, `website/src/generated/snippets.json`, is ignored rather than
# committed: it is derived from the marked sources and the configuration, so
# a checked-in copy could only ever disagree with them. `pnpm build` and
# `pnpm dev` run this too, so the website never reads a stale manifest.
snippets:
    cd tools/source-snippets && gleam run -m source_snippets/cli -- ../../website/snippets.json ../../website/src/generated/snippets.json

alias website-snippets := snippets

# Deep kernel-fuzz run: overrides FUZZ_ITERATIONS for a much larger,
# CI/nightly-grade sweep than the fast profile plain `gleam test` uses by
# default (see test/watershed/fuzz/README.md). Set FUZZ_SEED to pin a
# specific seed for a reproducible deep run.
fuzz:
    FUZZ_ITERATIONS=5000 gleam test -- --timeout 3600000

# Real-browser WebRTC smoke: two `crdt_core` peers connect over an actual
# `RTCPeerConnection` data channel through an in-memory signaling adapter and
# converge, with no server of any kind. Not part of `just test`: it needs a
# browser and its browser-specific harness. The deterministic
# fake-RTCPeerConnection tests that *are* in the suite cover the same
# transport; this proves the FFI against a real one. `gleam test` here is the
# build step for the harness module. Skips with an explicit message, and exit
# 0, on a machine with no Chromium — set WATERSHED_CHROME to point at one.
p2p-smoke:
    gleam test --target javascript
    node smoke/p2p_browser.mjs

# The reference WebRTC signaling service, for the p2p examples. It introduces
# peers and carries offers, answers, and ICE candidates; by protocol shape it
# cannot route document data (`src/watershed/crdt_signaling.gleam`). In-memory,
# unauthenticated, and a reference rather than a deployment.
signaling:
    gleam build --target javascript
    node tools/signaling/server.mjs --port 4400

# The signaling service's own tests: room membership, routing, the eight-peer
# cap, malformed/oversize/cross-room refusals, a signal to a departed peer
# being dropped rather than fatal, the browser adapter's roster/timeout/
# failure behaviour, and — the point — that a document envelope is rejected
# rather than routed. Real sockets, so this is a node script rather than a
# `gleam test` case; the pure protocol underneath it is covered by
# `test/watershed/crdt_signaling_test.gleam` in the JS suite.
signaling-test:
    gleam build --target javascript
    node tools/signaling/test.mjs

# The serverless signaling adapter's own tests: census roster and mutual
# discovery over gossip, routing and room isolation via derived topics,
# cross-relay dedupe, failure reporting, and — the point of the encrypted
# lane — that a relay never holds a legible byte. Driven against an
# in-process NIP-01 relay stub (`watershed/nostr_signaling_js` needs no
# deployed service; public Nostr relays play the signaler). Real sockets,
# so this is a node script rather than a `gleam test` case.
nostr-test:
    gleam build --target javascript
    node tools/nostr/test.mjs

# The reference relay: a durable `crdt_relay_v1` fan-out point for CRDT
# documents. It stamps a diagnostic order, keeps an append-only log it can
# replay, and broadcasts what it accepts — it merges nothing and decodes no
# kernel payload (`src/watershed/crdt_relay.gleam`). Optional: a p2p document
# works without one, and `Auto` never waits for it.
relay:
    gleam build --target javascript
    node tools/relay/server.mjs --port 4500 --data ./relay-data

# What each room's log and checkpoint hold on disk. Read-only: it takes no
# lock, repairs nothing, and is safe to run beside a live service — see
# `docs/crdt-relay-v1.md`, *One writer per data directory*, for what the
# numbers mean.
relay-inspect data="./relay-data":
    gleam build --target javascript
    node tools/relay/server.mjs --data {{data}} --inspect

# The relay's own tests: admission, room isolation, frame limits, and — the
# point — the whole absent → attach → checkpoint → outage edits → restart →
# converge lifecycle against the real process, with its data directory in a
# fresh temp dir that is removed afterwards. Real sockets and a real disk, so
# this is a node script rather than a `gleam test` case; the pure protocol
# underneath it is covered by `test/watershed/crdt_relay_test.gleam` on both
# targets, and the client and facade by the JS suite.
relay-test:
    gleam test --target javascript
    node tools/relay/test.mjs

# Pinned upstream-only fixtures, not native SharedTree acceptance.
shared-tree-oracle:
    npm --prefix tools/shared-tree-oracle run generate

shared-tree-oracle-check:
    npm --prefix tools/shared-tree-oracle run check

shared-tree-codec-interop:
    npm --prefix tools/shared-tree-oracle run codec:interop

# Native corpus, facade/storage coverage, and owned HTTP smokes; no live service.
shared-tree-test:
    gleam test --target erlang
    for filter in shared_tree git_storage facade_parity; do gleam test --target javascript -- --filter "$filter" || exit; done
    node smoke/shared_tree_storage.mjs
    node smoke/shared_tree_bootstrap.mjs
    node smoke/shared_tree_creation.mjs

# The coordinator verifies source/corpus and runs tests on both targets.
shared-tree-interop:
    node smoke/shared_tree.mjs --profile test/fixtures/shared_tree/profile.json --iterations 300 --seed 42

# Inbound runtime compression, chunking, persistence, and live collaboration.
shared-tree-compression-interop:
    for filter in shared_tree_compression shared_tree_runtime shared_tree_document_summary shared_tree_document_recovery; do gleam test --target erlang -- --filter "$filter" || exit; done
    for filter in shared_tree_compression shared_tree_runtime shared_tree_document_summary shared_tree_document_recovery; do gleam test --target javascript -- --filter "$filter" || exit; done
    node tools/shared-tree-oracle/compression.mjs check
    node tools/shared-tree-oracle/compression-interop.mjs interop --local-floodgate

# Manual deep run; keep it out of the pull-request gate.
shared-tree-interop-deep:
    node smoke/shared_tree.mjs --profile test/fixtures/shared_tree/profile.json --iterations 7500 --seed 42

# Both native creators and HTTP failure cases; no upstream SDK or live service.
shared-tree-create-test:
    for filter in shared_tree_creation git_storage facade_parity; do gleam test --target erlang -- --filter "$filter" || exit; done
    for filter in shared_tree_creation git_storage facade_parity; do gleam test --target javascript -- --filter "$filter" || exit; done
    node smoke/shared_tree_creation.mjs

# Native-created documents, fresh JS/BEAM/upstream readers, and continuation.
shared-tree-create-interop: shared-tree-create-test
    node tools/shared-tree-oracle/creation.mjs interop --local-floodgate

# Declared initial graphs, fresh readers, secondary-tree moves, and summaries.
shared-tree-layout-interop: shared-tree-create-test
    node tools/shared-tree-oracle/layout-interop.mjs

# Handle values, attachment graphs, retention, reconnect, reload, and schedules.
shared-tree-lifecycle-interop:
    node tools/shared-tree-oracle/lifecycle-interop.mjs --local-floodgate --iterations 300 --seed 42

# Kill native writers, restore disk checkpoints on either target, and continue.
shared-tree-recovery-interop:
    for filter in shared_tree_document_recovery shared_tree_recovery; do gleam test --target erlang -- --filter "$filter" || exit; done
    for filter in shared_tree_document_recovery shared_tree_recovery; do gleam test --target javascript -- --filter "$filter" || exit; done
    node tools/shared-tree-oracle/recovery-interop.mjs

# Publish aliases, race upstream claims, reconnect, and reload native summaries.
shared-tree-alias-interop:
    for filter in shared_tree_runtime shared_tree_client facade_parity; do gleam test --target erlang -- --filter "$filter" || exit; done
    for filter in shared_tree_runtime shared_tree_client facade_parity; do gleam test --target javascript -- --filter "$filter" || exit; done
    node smoke/shared_tree_bootstrap.mjs
    node tools/shared-tree-oracle/alias-interop.mjs

# The p2p gate: two *real* browser pages join a room through the real
# signaling process, clap concurrently, and must converge on the same total
# and the same canonical digest — with the late page ready only after its
# state merge, and the signaling process asserted to have carried no document
# data. Not part of `just test`: it needs a browser.
# Skips with an explicit message, and exit 0, on a machine with no Chromium.
p2p-clap:
    gleam test --target javascript
    node smoke/p2p_clap.mjs

# Browser component-runtime gate: one live floodgate document in two tabs.
# Selection must stay local; task completion and one activity entry must
# converge. Not part of `just test`: it needs Chromium and a floodgate server.
project-room-smoke:
    cd examples/project_room_lustre && pnpm run build
    node smoke/project_room.mjs

# Native SharedTree browser demo: browser creation plus two-context checklist
# convergence. Requires local Floodgate and skips only when Chromium is absent.
shared-tree-checklist:
    cd examples/shared_tree_checklist_lustre && corepack pnpm run build
    node examples/shared_tree_checklist_lustre/smoke/browser.mjs

shared-tree-item-counter:
    cd examples/shared_tree_item_counter_lustre && corepack pnpm run build
    node examples/shared_tree_item_counter_lustre/smoke/browser.mjs

# Matched live forms; Chromium and both implementations' local services required.
shared-tree-project-brief:
    cd examples/shared_tree_project_brief_lustre && corepack pnpm run build
    node examples/shared_tree_project_brief_lustre/smoke/browser.mjs --implementation=watershed

shared-tree-project-brief-fluid:
    cd examples/shared_tree_project_brief_lustre/fluid && corepack pnpm run build
    node examples/shared_tree_project_brief_lustre/smoke/browser.mjs --implementation=fluid

shared-tree-project-brief-comparison: shared-tree-project-brief shared-tree-project-brief-fluid

# === INTEGRATION (live floodgate server) ===

# Start a floodgate dev server in Docker, built from the levee repo's
# `floodgate` branch on GitHub (no clone needed; first build takes a few
# minutes)
integration-up:
    docker compose up -d --wait --build

# Start a floodgate dev server built from a local ../levee checkout, to test
# uncommitted server changes
integration-up-local:
    docker compose -f docker-compose.yml -f docker-compose.local.yml up -d --wait --build

# Stop and remove the floodgate dev server
integration-down:
    docker compose down

# Run the test suite with the live integration tests enabled (assumes a
# floodgate server is already up on 127.0.0.1:4000)
integration-run:
    WATERSHED_INTEGRATION=1 gleam test

# Run the live suite for the *JavaScript* runtime (assumes a floodgate server is
# already up on 127.0.0.1:4000, and `pnpm install` has been run at the root).
#
# Not part of `integration-run`: that is `gleam test`, whose runner has nowhere
# to return a promise, so an async live suite cannot be a test case in it. See
# the header of `test/live_js.gleam`. The `gleam test` here is the build step
# for the test modules — the live scenarios run from `smoke/run.mjs` after it.
integration-run-js:
    WATERSHED_INTEGRATION=1 gleam test --target javascript
    WATERSHED_INTEGRATION=1 node smoke/run.mjs

# Full live integration cycle: start server, run both suites, tear down
integration:
    docker compose up -d --wait --build
    WATERSHED_INTEGRATION=1 gleam test && WATERSHED_INTEGRATION=1 gleam test --target javascript && WATERSHED_INTEGRATION=1 node smoke/run.mjs; status=$?; docker compose down; exit $status

# Start floodgate on the durable (DETS) backend, which the restart test needs —
# the default in-memory backend loses the document on restart, leaving nothing
# to replay
integration-up-persistent:
    docker compose -f docker-compose.yml -f docker-compose.persistent.yml up -d --wait --build

# Full restart-scenario cycle: durable server, suite with the restart test
# enabled, then tear down *including the volume* — a log left over from a
# previous run is indistinguishable from the one the test just wrote
integration-restart:
    docker compose -f docker-compose.yml -f docker-compose.persistent.yml down -v
    docker compose -f docker-compose.yml -f docker-compose.persistent.yml up -d --wait --build
    WATERSHED_INTEGRATION=1 WATERSHED_INTEGRATION_RESTART=1 gleam test; status=$?; docker compose -f docker-compose.yml -f docker-compose.persistent.yml down -v; exit $status

# === P2P (reference signaling + coturn TURN/STUN) ===

# Start the reference signaling service and a coturn TURN/STUN server in
# Docker, for exercising watershed's WebRTC transport across a NAT — see
# docker-compose.p2p.yml for the credentials and example URL
p2p-up:
    docker compose -f docker-compose.p2p.yml up -d --wait --build

# Start the signaling service, coturn, and the optional durable relay
# (an alternative sequencer to floodgate; `watershed/crdt_relay`)
p2p-up-relay:
    docker compose -f docker-compose.p2p.yml --profile relay up -d --wait --build

# Stop and remove the p2p reference stack
p2p-down:
    docker compose -f docker-compose.p2p.yml --profile relay down

# Format code. `trellis run` fans `gleam format` across every member, so the
# examples and the website fixture under tools/ are formatted by the same
# command as the root package rather than only when someone remembers to cd.
format:
    git ls-files -z '*.gleam' | xargs -0 gleam format

# Check every tracked Gleam source file. Explicit paths keep the formatter out
# of generated dependency trees while still covering every workspace member.
# This keeps `tools/website-samples` honest: the website quotes its source
# verbatim, so its formatting is published prose.
lint:
    git ls-files -z '*.gleam' | xargs -0 gleam format --check

# Remove build artifacts, in every member rather than just the root package
clean:
    trellis run clean

# Full validation workflow
ci: lint test build

alias pr := ci

# === DEPENDENCIES ===

# Check both release products against the root licence and vulnerability policy.
audit-check:
    licence_audit check --vulns=true --config=gleam.toml --manifest=manifest.toml
    licence_audit check --vulns=true --config=gleam.toml --manifest=watershed_lustre/manifest.toml

# Install dependencies
deps: _deps-gleam _deps-live-js _deps-bundles

# `gleam deps download` in every member — each example carries its own manifest,
# which is why this cannot be a single root-level download.
_deps-gleam:
    trellis run deps

# phoenix + ws, for the live JS integration suite only
_deps-live-js:
    pnpm install

# npm deps for the browser examples; see `_build-bundles` for why this is a glob.
_deps-bundles:
    for d in examples/*/package.json; do pnpm --dir "$(dirname "$d")" install; done
