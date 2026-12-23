///|
test "unescape_escaped_key reverses String::escape spellings" {
  assert_eq(unescape_escaped_key("a\\u{1b}b\\u{c}"), "a\u{1b}b\u{0c}")
  assert_eq(unescape_escaped_key("dangling\\u{12"), "dangling\\u{12")
}

///|
test "format_json writes form feed with the short escape" {
  let df = @frame.DataFrame::DataFrame([
    @series.Series::from_strings("s", ["a\u{0c}b"]),
  ])
  assert_eq(format_json(df), "[{\"s\":\"a\\fb\"}]")
  let ctl = @frame.DataFrame::DataFrame([
    @series.Series::from_strings("s", ["\u{1}"]),
  ])
  assert_eq(format_json(ctl), "[{\"s\":\"\\u0001\"}]")
}
