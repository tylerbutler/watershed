@target(erlang)
import startest/expect
@target(erlang)
import watershed/sluice
@target(erlang)
import watershed_beam

@target(erlang)
pub fn resolve_root_after_close_returns_error_test() -> Nil {
  let assert Ok(server) =
    sluice.start(tenant: "default", document: "beam-closed-root")
  let assert Ok(document) = sluice.connect(server, "reader")
  watershed_beam.close(document)
  let assert Error(_) = watershed_beam.resolve_root(document)
  Nil
}
