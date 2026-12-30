// Whitebox pins for the byte-view String `is_in` fast path: members are
// encoded once into a view array, then each present cell probes an
// open-addressed table keyed on a byte hash and verified by `cell_eq`.

///|
fn is_in_lone_surrogate(code_unit : Int32) -> String {
  let b = StringBuilder()
  b.write_char(Int32::unsafe_to_char(code_unit))
  b.to_string()
}

///|
test "string is_in matches long, empty, unicode and surrogate spellings" {
  let lone = is_in_lone_surrogate(0xD800)
  let pair = lone + is_in_lone_surrogate(0xDC00)
  let long_a = "the-quick-brown-fox-jumps-1"
  let long_b = "the-quick-brown-fox-jumps-2"
  let cells = Series::from_string_options("s", [
    Some(long_a),
    Some(long_b),
    Some(""),
    Some(pair),
    Some(lone),
    None,
    Some("naïve-λ"),
  ])
  let members = [
    @types.Scalar::String(long_b),
    @types.Scalar::String(""),
    @types.Scalar::String(lone),
    @types.Scalar::Null,
  ]
  assert_eq(eval_is_in(cells, members.exact_view()).to_scalars(), [
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(true),
    @types.Scalar::Null,
    @types.Scalar::Bool(false),
  ])
}

///|
test "string is_in resolves a slot collision by probing the next slot" {
  // Search for two strings whose byte hashes collide in the two low bits: with
  // two members the table has four slots, so the second member probes past the
  // first, and the lookup of that member walks the same probe sequence.
  let mut first = ""
  let mut second = ""
  let mut found = false
  for i in 0..<100 {
    let s = "k" + i.to_string()
    let mut j = i + 1
    while j < 100 && !found {
      let t = "k" + j.to_string()
      let view = @buffer.StringViewArray::from_strings([s, t])
      if (string_view_hash(view, 0) & 3) == (string_view_hash(view, 1) & 3) {
        first = s
        second = t
        found = true
      }
      j = j + 1
    }
    if found {
      break
    }
  }
  assert_true(found)
  let cells = Series::from_string_options("s", [Some(first), Some(second), None])
  let members = [@types.Scalar::String(second), @types.Scalar::String(first)]
  assert_eq(eval_is_in(cells, members.exact_view()).to_scalars(), [
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(true),
    @types.Scalar::Null,
  ])
}

///|
test "string is_in declines a foreign member and handles an empty set" {
  let cells = Series::from_string_options("s", [Some("a"), None])
  let data = match cells.storage().data() {
    @column.ColumnData::Utf8(buf) => buf
    _ => abort("expected a Utf8 buffer")
  }
  let valid = cells.storage().validity()
  assert_true(
    string_is_in(
      "s",
      data,
      valid,
      [@types.Scalar::String("a"), @types.Scalar::Int(1)].exact_view(),
    )
    is None,
  )
  let empty : Array[@types.Scalar] = []
  assert_eq(eval_is_in(cells, empty.exact_view()).to_scalars(), [
    @types.Scalar::Bool(false),
    @types.Scalar::Null,
  ])
}
