// Whitebox tests of the record boundary a string is read across: the
// stream's last bytes, where a record id would begin, are looked at only
// when the two bytes of an id are there. A stream that leaves one byte
// after a record has no CONTINUE there — and reading its id must not step
// past the end.

///|
test "a stream one byte short of a record id has no CONTINUE after the record" {
  // A record of four bytes, then one byte: what would be the first byte
  // of a CONTINUE's id, with the second byte the stream does not hold.
  let stream : Bytes = b"\xFC\x00\x04\x00\x00\x00\x00\x00\x3C"
  let first = Record::{ id: 0x00FC, at: 0, len: 4, }
  let (parts, after) = segments(stream, first)
  assert_eq(parts.starts, [4])
  assert_eq(parts.lengths, [4])
  assert_eq(after, 8)
  // The same record with nothing after it, and with exactly two bytes
  // after it: the id is read, and its length is what the stream is short
  // of — a refusal, not a read past the end.
  let (bare, bare_after) = segments(stream[:8].to_owned(), first)
  assert_eq(bare.starts, [4])
  assert_eq(bare_after, 8)
  let read = fn() -> Unit raise @types.DataError {
    let (_, _) = segments(stream[:8].to_owned() + b"\x3C\x00", first)
    ()
  }
  let cut : Result[Unit, @types.DataError] = Ok(read()) catch { e => Err(e) }
  match cut {
    Ok(_) => fail("a record header cut inside its length read")
    Err(e) =>
      assert_true(
        e is @types.DataError::ParseError(@types.ParseErrorDetail::Message(m)) &&
        m ==
        "xls: byte 8 of the workbook stream: the stream ends inside a record header, which needs 4 bytes",
      )
  }
}

///|
test "a CONTINUE record is followed up to the byte where one would begin" {
  // A record of no byte, a CONTINUE of two bytes, then one byte: the
  // CONTINUE is taken, and the byte after it is not read as an id.
  let stream : Bytes = b"\xFC\x00\x00\x00\x3C\x00\x02\x00\xAA\xBB\xCC"
  let first = Record::{ id: 0x00FC, at: 0, len: 0, }
  let (parts, after) = segments(stream, first)
  assert_eq(parts.starts, [4, 8])
  assert_eq(parts.lengths, [0, 2])
  assert_eq(after, 10)
}
