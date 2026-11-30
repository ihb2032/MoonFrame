///|
test "the json depth scan skips strings and their escapes" {
  assert_true(json_depth_within("{}", 1))
  assert_true(json_depth_within("{\"a\": [1]}", 2))
  assert_false(json_depth_within("{\"a\": [[1]]}", 2))
  assert_true(json_depth_within("{\"a\": \"[[{\"}", 1))
  assert_true(json_depth_within("{\"a\": \"\\\"[\"}", 1))
  assert_false(json_depth_within("[[[]]]", 2))
}
