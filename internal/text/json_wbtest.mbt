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
