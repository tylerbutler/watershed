-module(schema_builder_identity_ffi).
-export([new/0]).

new() -> make_ref().
