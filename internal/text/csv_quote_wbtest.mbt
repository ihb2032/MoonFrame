// Whitebox pins for the block quote-mask validators: the mask word helpers'
// edge widths and the strict CSV quote grammar's fault kinds plus the row
// each path reports (header, data row, CRLF, blank lines).

///|
test "quote mask word helpers cover edge widths" {
  assert_eq(qword_low_mask(-1), Q_ZERO)
  assert_eq(qword_low_mask(0), Q_ZERO)
  assert_eq(qword_low_mask(1), Q_ONE)
  assert_eq(qword_low_mask(Q_BITS - 1), Q_ALL >> 1)
  assert_eq(qword_low_mask(Q_BITS), Q_ALL)
  assert_eq(qword_low_mask(Q_BITS + 1), Q_ALL)
  assert_eq(qword_prefix_xor(Q_ZERO), Q_ZERO)
}

///|
test "csv quote check reports each fault on the header and data-row paths" {
  let comma = ','.to_int()
  // Header record (header_pending): after-quote faults in the tail and in
  // an event gap, an unquoted quote, and an unterminated quoted field.
  assert_eq(
    csv_quote_check("\"x\"y".clamped_view(), comma, true),
    Some((CsvQuoteFault::AfterQuote, 1)),
  )
  assert_eq(
    csv_quote_check("\"x\"y,z".clamped_view(), comma, true),
    Some((CsvQuoteFault::AfterQuote, 1)),
  )
  assert_eq(
    csv_quote_check("a\"b".clamped_view(), comma, true),
    Some((CsvQuoteFault::QuoteInUnquoted, 1)),
  )
  assert_eq(
    csv_quote_check("\"unterminated".clamped_view(), comma, true),
    Some((CsvQuoteFault::Unterminated, 1)),
  )
  // A consuming header record makes the same shapes report a data row.
  assert_eq(
    csv_quote_check("h\n\"x\"y".clamped_view(), comma, true),
    Some((CsvQuoteFault::AfterQuote, 1)),
  )
  assert_eq(
    csv_quote_check("h\n\"x\"y,z".clamped_view(), comma, true),
    Some((CsvQuoteFault::AfterQuote, 1)),
  )
  assert_eq(
    csv_quote_check("h\na\"b".clamped_view(), comma, true),
    Some((CsvQuoteFault::QuoteInUnquoted, 1)),
  )
  assert_eq(
    csv_quote_check("h\n\"unterminated".clamped_view(), comma, true),
    Some((CsvQuoteFault::Unterminated, 1)),
  )
  // CRLF counts once as a record end, blank lines do not consume a row, and
  // the fault on the second data row reports row 2.
  assert_eq(
    csv_quote_check("h\r\n\r\n\"ok\"\r\n\"bad\"x".clamped_view(), comma, true),
    Some((CsvQuoteFault::AfterQuote, 2)),
  )
  // Well-formed quoting with doubled quotes and embedded separators passes.
  assert_eq(
    csv_quote_check("\"a\"\"b\",c\r\n\"d,e\",\"\"".clamped_view(), comma, true),
    None,
  )
}
