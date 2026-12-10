///|
test "unescape_escaped_key reverses String::escape spellings" {
  assert_eq(unescape_escaped_key("a\\u{1b}b\\u{c}"), "a\u{1b}b\u{0c}")
  assert_eq(unescape_escaped_key("dangling\\u{12"), "dangling\\u{12")
}
