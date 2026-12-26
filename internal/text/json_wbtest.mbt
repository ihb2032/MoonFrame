///|
test "the json depth scan skips strings and their escapes" {
  assert_true(json_depth_within("{}", 1))
  assert_true(json_depth_within("{\"a\": [1]}", 2))
  assert_false(json_depth_within("{\"a\": [[1]]}", 2))
  assert_true(json_depth_within("{\"a\": \"[[{\"}", 1))
  assert_true(json_depth_within("{\"a\": \"\\\"[\"}", 1))
  assert_false(json_depth_within("[[[]]]", 2))
}

///|
test "quote masks carry string state across blocks and full backslash runs" {
  // Block 0 opens a string after one quote plus padding; one whole block is
  // backslashes (the all-ones run), then the closing quote.
  let long = "\"" + "a".repeat(63) + "\\".repeat(64) + "\""
  assert_eq(json_nesting_violation(long, 0), None)
  assert_true(json_depth_within(long, 0))
}

///|
test "a backslash outside a string falls back to the exact scalar scan" {
  // The bit-parallel mask declines on the outside backslash; the scalar
  // reference then counts the newlines and reports the bracket's line and
  // column exactly.
  assert_eq(json_nesting_violation("\\\n\n[[", 1), Some((3, 2)))
  assert_false(json_depth_within("\\\n\n[[", 1))
  // Scalar semantics also keep a quote after an outside backslash an
  // ordinary opening quote.
  assert_eq(json_nesting_violation("\\\"{", 0), None)
  assert_true(json_depth_within("\\\"{", 0))
}

///|
test "block scan matches the scalar reference across block boundaries" {
  let seeds : ReadOnlyArray[String] = [
    "", "[{\"a\":\"x\"}]", "\"\\\\\"", "\"a\\\\\\\"b\"", "\n[[", "]]\n", "\"[[{\"",
    "\\\"", "\"\\n\"", "  \"k\":[1,2]  ",
  ]
  for seed in seeds {
    let padded = "a".repeat(63) + seed + "b".repeat(65)
    for text in [seed, padded, seed + padded] {
      for cap in 0..<=4 {
        assert_eq(
          json_nesting_violation(text, cap),
          json_nesting_violation_scalar(text, cap),
        )
      }
    }
  }
}

///|
test "split_at_line_column parses the trailing coordinates of a JSON error" {
  assert_eq(
    split_at_line_column("Invalid character 'x' at line 1, column 5"),
    Some(("Invalid character 'x'", 1, 5)),
  )
  // Splits on the final marker even when the key itself spells " at line ".
  assert_eq(
    split_at_line_column(
      "Duplicate key \"a at line 2, column 3\" at line 1, column 40",
    ),
    Some(("Duplicate key \"a at line 2, column 3\"", 1, 40)),
  )
  assert_eq(split_at_line_column("Unexpected end of file"), None)
  assert_eq(split_at_line_column("oops at line 1"), None)
  assert_eq(split_at_line_column("oops at line , column 1"), None)
  assert_eq(split_at_line_column("oops at line x, column 1"), None)
  assert_eq(split_at_line_column("oops at line 99999999999, column 1"), None)
}
