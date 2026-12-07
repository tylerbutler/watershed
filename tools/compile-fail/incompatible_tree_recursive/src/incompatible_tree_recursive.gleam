import watershed/tree/schema_builder as builder

pub fn invalid() -> builder.Node(String) {
  builder.recursive(builder.factory("com.example"), "Wrong", fn(_) {
    builder.template(builder.number())
  })
}
