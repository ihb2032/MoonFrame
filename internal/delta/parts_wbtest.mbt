// Whitebox tests of the parts the public surface reaches along one road
// only: the private readers of JSON, of text, of paths, of Z85 text and of a
// bitmap's bytes, each asked what it answers at its own edges. What the JSON
// parser never raises as this package calls it is asked of `json_fault`
// directly, so that its every arm is read once.

///|
/// The text of a refusal; a value where a refusal was asked for fails.
fn[T] refusal_text(got : Result[T, @types.DataError]) -> String raise {
  match got {
    Err(error) => error.message()
    Ok(_) => fail("a refusal was asked for, and a value was answered")
  }
}

///|
test "an integer's text is read by JSON's grammar and Int64's range" {
  assert_eq(integer_text("0"), Some(0L))
  assert_eq(integer_text("-0"), Some(0L))
  assert_eq(integer_text("7"), Some(7L))
  assert_eq(integer_text("-7"), Some(-7L))
  assert_eq(integer_text("9223372036854775807"), Some(9223372036854775807L))
  assert_eq(integer_text("-9223372036854775808"), Some(-9223372036854775808L))
  assert_eq(integer_text("9223372036854775808"), None)
  assert_eq(integer_text("-9223372036854775809"), None)
  assert_eq(integer_text("18446744073709551616"), None)
  assert_eq(integer_text("99999999999999999999"), None)
  assert_eq(integer_text(""), None)
  assert_eq(integer_text("-"), None)
  assert_eq(integer_text("01"), None)
  assert_eq(integer_text("-01"), None)
  assert_eq(integer_text("--1"), None)
  assert_eq(integer_text("1-"), None)
  assert_eq(integer_text("1a"), None)
  assert_eq(integer_text(" 1"), None)
  assert_eq(integer_text("1 "), None)
  assert_eq(integer_text("1.0"), None)
  assert_eq(integer_text("1e3"), None)
  assert_eq(integer_text("+1"), None)
}

///|
test "a JSON number is an integer by the text the parser kept, and by nothing else" {
  // the text kept: an integer past what a double's 53 bits hold keeps its digits
  assert_eq(integer_of(@json.parse("5", preserve_number_repr=true)), Some(5L))
  assert_eq(
    integer_of(@json.parse("9007199254740993", preserve_number_repr=true)),
    Some(9007199254740993L),
  )
  // no text kept: a parser that keeps none leaves nothing to read an integer by
  assert_eq(integer_of(@json.parse("5")), None)
  assert_eq(integer_of(@json.parse("\"5\"")), None)
  assert_eq(integer_of(@json.parse("true")), None)
  assert_eq(integer_of(@json.parse("null")), None)
}

///|
test "every fault the JSON parser's error type carries is spelled, with a reader's column" {
  // Real errors from the parser: invalid character, unexpected EOF, duplicate key.
  let bad_char : Result[Json, @json.ParseError] = Ok(@json.parse("{\"a\":x}")) catch {
    e => Err(e)
  }
  match bad_char {
    Err(error) =>
      assert_eq(json_fault(error), "an invalid character 'x' at column 6")
    Ok(_) => fail("the parser read what it was asked to refuse")
  }
  let bad_eof : Result[Json, @json.ParseError] = Ok(@json.parse("{")) catch {
    e => Err(e)
  }
  match bad_eof {
    Err(error) =>
      assert_eq(json_fault(error), "it ends before the JSON is complete")
    Ok(_) => fail("the parser read what it was asked to refuse")
  }
  let dup_key : Result[Json, @json.ParseError] = Ok(
    @json.parse("{\"a\":1,\"a\":2}", reject_duplicate_keys=true),
  ) catch {
    e => Err(e)
  }
  match dup_key {
    Err(error) =>
      assert_eq(json_fault(error), "the key \"a\" at column 8 repeats")
    Ok(_) => fail("the parser read what it was asked to refuse")
  }
  // Every Show spelling of `@json.ParseError` — including the three the parser
  // never raises as this package calls it — plus unrecognised pass-throughs.
  assert_eq(
    json_fault_message("Invalid character '\\n' at line 1, column 5"),
    "an invalid character '\\n' at column 6",
  )
  assert_eq(
    json_fault_message("Invalid character '\"' at line 1, column 5"),
    "an invalid character '\"' at column 6",
  )
  assert_eq(
    json_fault_message("Invalid number 1e at line 1, column 5"),
    "the number '1e' at column 6 is not a number",
  )
  assert_eq(
    json_fault_message(
      "Invalid escape sequence in identifier at line 1, column 5",
    ),
    "an invalid escape at column 6",
  )
  assert_eq(
    json_fault_message(
      "Depth limit exceeded, please increase the max_nesting_depth parameter",
    ),
    "it nests deeper than 256 brackets",
  )
  assert_eq(
    json_fault_message("Other failure at line 1, column 5"),
    "Other failure at line 1, column 5",
  )
  assert_eq(json_fault_message("unrecognised error"), "unrecognised error")
}

///|
test "the depth of a line is counted outside its strings" {
  assert_false(nesting_past("", JSON_MAX_DEPTH))
  assert_false(nesting_past("{}", 1))
  assert_false(nesting_past("[]{}", 1))
  assert_true(nesting_past("[]{}", 0))
  assert_true(nesting_past("[{}]", 1))
  assert_false(nesting_past("[{}]", 2))
  let deep = "[".repeat(6) + "]".repeat(6)
  assert_false(nesting_past(deep, 6))
  assert_true(nesting_past(deep, 5))
  // closers first take the depth below zero, and the openers after them
  // bring it back to zero and no further
  assert_false(nesting_past("}]}]][[[[", 0))
  assert_false(nesting_past("}}}", 0))
  assert_false(nesting_past("\"[[[[\"", 0))
  // an escaped quote does not close a string, and an escaped backslash
  // escapes nothing that follows it
  assert_false(nesting_past("\"\\\"[\"", 0))
  assert_true(nesting_past("\"\\\\\"[", 0))
}

///|
test "the checksum is CRC-32" {
  assert_eq(@crc.crc32_update(0U, b"123456789"), 0xCBF43926U)
  assert_eq(@crc.crc32_update(0U, b""), 0U)
  assert_eq(@crc.crc32_update(0U, b"123456789"[3:3]), 0U)
  assert_eq(
    @crc.crc32_update(0U, b"456"),
    @crc.crc32_update(0U, b"123456789"[3:6]),
  )
}

///|
test "a percent escape decodes to its bytes, and nothing else does" {
  assert_eq(hex_digit(b'0'), Some(0))
  assert_eq(hex_digit(b'9'), Some(9))
  assert_eq(hex_digit(b'a'), Some(10))
  assert_eq(hex_digit(b'f'), Some(15))
  assert_eq(hex_digit(b'A'), Some(10))
  assert_eq(hex_digit(b'F'), Some(15))
  assert_eq(hex_digit(b'g'), None)
  assert_eq(hex_digit(b' '), None)
  assert_eq(hex_digit(b'/'), None)
  assert_eq(percent_decode("plain"), Ok("plain"))
  assert_eq(percent_decode(""), Ok(""))
  assert_eq(percent_decode("a%41b"), Ok("aAb"))
  assert_eq(percent_decode("%C3%A9"), Ok("é"))
  assert_eq(percent_decode("%2F"), Ok("/"))
  assert_eq(percent_decode("%252F"), Ok("%2F"))
  assert_eq(percent_decode("%00"), Ok("\u{0}"))
  assert_eq(
    percent_decode("%é"),
    Err("a percent escape that is not two hexadecimal digits"),
  )
  for spelled in ["%", "%2", "%g1", "%1G", "a%", "a%2", "%2G", "%%41"] {
    assert_eq(
      percent_decode(spelled),
      Err("a percent escape that is not two hexadecimal digits"),
      msg="\{spelled}",
    )
  }
  for spelled in ["%FF", "%C3", "%ED%A0%80", "%F4%90%80%80", "%80"] {
    assert_eq(
      percent_decode(spelled),
      Err("bytes that are not well-formed UTF-8"),
      msg="\{spelled}",
    )
  }
}

///|
test "an absolute path is known by its slash or its scheme, and a parent segment by either separator" {
  for
    path in [
      "/a", "\\\\server\\share", "C:/x", "C:\\x", "s3://b", "file:///x", "s3+bn7-z.9://b",
      "a:b", "C:",
    ] {
    assert_true(is_absolute(path), msg="\{path}")
  }
  for path in ["", "a", "a/b", "a/b:c", "9:", ":", "-a:", "ab", "a.b-c+d/e"] {
    assert_false(is_absolute(path), msg="\{path}")
  }
  for
    path in [
      "..", "a/..", "../a", "a/../b", "a\\..\\b", "a/..\\b", "a\\../b", "a/b/../c/..",
    ] {
    assert_true(climbs_out(path), msg="\{path}")
  }
  for path in ["", "a", "..a", "a..", "a/./b", "a/.../b", "a/..b", ".a/..b"] {
    assert_false(climbs_out(path), msg="\{path}")
  }
}

///|
test "Z85 text spells four bytes as five characters of its alphabet" {
  assert_eq(z85_digit('0'), Some(0L))
  assert_eq(z85_digit('9'), Some(9L))
  assert_eq(z85_digit('a'), Some(10L))
  assert_eq(z85_digit('z'), Some(35L))
  assert_eq(z85_digit('A'), Some(36L))
  assert_eq(z85_digit('Z'), Some(61L))
  assert_eq(z85_digit('.'), Some(62L))
  assert_eq(z85_digit('#'), Some(84L))
  assert_eq(z85_digit('_'), None)
  assert_eq(z85_digit(' '), None)
  assert_eq(z85_digit('é'), None)
  assert_true(z85_decode("") == Some(b""))
  assert_true(z85_decode("00000") == Some(b"\x00\x00\x00\x00"))
  assert_true(z85_decode("%nSc0") == Some(b"\xff\xff\xff\xff"))
  assert_true(z85_decode("nm=QNzY{nE") == Some(b"Hello!!!"))
  assert_true(
    z85_decode("vBn[lx{q8@P<9BNH/isA") ==
    Some(b"\x61\xd1\x6c\x75\x69\x94\x46\xb7\xa1\x5b\x8b\x53\x88\x52\xe5\x0e"),
  )
  // a length that is no multiple of five, a character outside the alphabet,
  // a group that spells more than thirty-two bits
  assert_true(z85_decode("abcd") == None)
  assert_true(z85_decode("000000") == None)
  assert_true(z85_decode("abcd_") == None)
  assert_true(z85_decode("#$y^#") == None)
  assert_true(z85_decode("#####") == None)
  assert_eq(
    uuid_text(
      b"\x61\xd1\x6c\x75\x69\x94\x46\xb7\xa1\x5b\x8b\x53\x88\x52\xe5\x0e",
    ),
    "61d16c75-6994-46b7-a15b-8b538852e50e",
  )
  assert_eq(
    uuid_text(
      b"\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
    ),
    "00000000-0000-0000-0000-000000000000",
  )
  assert_eq(vector_file("", "u"), "deletion_vector_u.bin")
  assert_eq(vector_file("ab", "u"), "ab/deletion_vector_u.bin")
  assert_eq(vector_file("ab/", "u"), "ab/deletion_vector_u.bin")
  assert_eq(vector_file("a/b/c", "u"), "a/b/c/deletion_vector_u.bin")
  assert_eq(quoted("short"), "short")
  assert_eq(quoted("0123456789"), "0123456789")
  assert_eq(quoted("ab".repeat(24)), "ab".repeat(24))
  assert_eq(quoted("ab".repeat(24) + "c"), "ab".repeat(24) + "…")
}

///|
test "a cursor refuses a read its bytes cannot answer, and says how many it needed" {
  let cursor = Cursor::{ bytes: b"ab", at: 0, end: 2, }
  assert_eq(cursor.byte(), 97)
  assert_eq(cursor.byte(), 98)
  assert_eq(
    refusal_text(Ok(cursor.byte()) catch { e => Err(e) }),
    "Parse error: delta: byte 2: the bitmap ends before a byte it needs",
  )
  let cursor = Cursor::{
    bytes: b"\x01\x02\x03\x04\x05\x06\x07\x08",
    at: 0,
    end: 8,
  }
  assert_eq(cursor.short(), 0x0201)
  // the word that follows the short one
  assert_eq(cursor.word(), 0x06050403U)
  let whole = Cursor::{
    bytes: b"\x01\x02\x03\x04\x05\x06\x07\x08",
    at: 0,
    end: 8,
  }
  assert_eq(whole.long(), 0x0807060504030201UL)
  assert_eq(big_endian_word(b"\x01\x02\x03\x04", 0), 0x01020304U)
  assert_eq(bytes_count(0), "0 bytes")
  assert_eq(bytes_count(1), "1 byte")
  assert_eq(bytes_count(2), "2 bytes")
  assert_eq(bytes_count(-1), "-1 bytes")
  // the counts a need names, in the words it spells them
  let two = Cursor::{ bytes: b"ab", at: 0, end: 2, }
  two.need(2, "the bucket count")
  two.need(0, "the bucket count")
  assert_eq(
    refusal_text(Ok(two.need(3, "the bucket count")) catch { e => Err(e) }),
    "Parse error: delta: byte 0: the bucket count: 3 bytes are needed and only 2 bytes are left",
  )
  assert_eq(
    refusal_text(Ok(two.need(-1, "the runs")) catch { e => Err(e) }),
    "Parse error: delta: byte 0: the runs: -1 bytes are needed and only 2 bytes are left",
  )
  let one = Cursor::{ bytes: b"ab", at: 1, end: 2, }
  assert_eq(
    refusal_text(Ok(one.need(2, "a key")) catch { e => Err(e) }),
    "Parse error: delta: byte 1: a key: 2 bytes are needed and only 1 byte is left",
  )
  let none = Cursor::{ bytes: b"", at: 0, end: 0, }
  assert_eq(
    refusal_text(Ok(none.need(1, "a key")) catch { e => Err(e) }),
    "Parse error: delta: byte 0: a key: 1 byte is needed and only 0 bytes are left",
  )
}

///|
test "a run container's declared cardinality is checked before its rows are pushed" {
  // Cookie 12347 (one container), its run mark, key 0 / cardinality 1, then
  // one run covering the whole container. The description claims one value
  // while the run spells 65,536; the rows must not be pushed.
  let bytes : Bytes = b"\x3b\x30\x00\x00\x01\x00\x00\x00\x00\x01\x00\x00\x00\xff\xff"
  let cursor = Cursor::{ bytes, at: 0, end: bytes.length(), }
  let rows : Array[Int32] = []
  let tally = Tally::{ marked: 0L, }
  let text = refusal_text(
    Ok(read_bitmap(cursor, 0L, rows, tally)) catch {
      e => Err(e)
    },
  )
  assert_true(text.contains("spans 65536 values where its description names 1"))
  assert_eq(rows, [])
}

///|
test "a commit's bytes are refused as text when they are not UTF-8, by byte and by line" {
  assert_eq(decode_commit(3L, b"{}"), "{}")
  assert_eq(decode_commit(3L, b""), "")
  assert_eq(
    refusal_text(Ok(decode_commit(0L, b"\xff")) catch { e => Err(e) }),
    "Parse error: delta: commit 0, line 1: the text is not well-formed UTF-8 at byte 0",
  )
  assert_eq(
    refusal_text(Ok(decode_commit(0L, b"abc\xff")) catch { e => Err(e) }),
    "Parse error: delta: commit 0, line 1: the text is not well-formed UTF-8 at byte 3",
  )
  assert_eq(
    refusal_text(Ok(decode_commit(2L, b"{}\n{\xff")) catch { e => Err(e) }),
    "Parse error: delta: commit 2, line 2: the text is not well-formed UTF-8 at byte 4",
  )
  // a character cut in two at the end of the fourth line
  assert_eq(
    refusal_text(Ok(decode_commit(2L, b"{}\n\n\nx\xc3")) catch { e => Err(e) }),
    "Parse error: delta: commit 2, line 4: the text is not well-formed UTF-8 at byte 6",
  )
  // a continuation byte first, and a byte no character starts with
  assert_eq(
    refusal_text(Ok(decode_commit(1L, b"\x80")) catch { e => Err(e) }),
    "Parse error: delta: commit 1, line 1: the text is not well-formed UTF-8 at byte 0",
  )
  assert_eq(
    refusal_text(Ok(decode_commit(1L, b"{}\n\xf5")) catch { e => Err(e) }),
    "Parse error: delta: commit 1, line 2: the text is not well-formed UTF-8 at byte 3",
  )
}

///|
test "the small readers of names and flags" {
  for
    name in [
      "metaData", "protocol", "add", "remove", "cdc", "txn", "setTransaction", "domainMetadata",
      "commitInfo",
    ] {
    assert_true(shaped(name), msg="\{name}")
  }
  for name in ["addFiles", "checkpointMetadata", "sidecar", "somethingNew", ""] {
    assert_false(shaped(name), msg="\{name}")
  }
  let id = @types.Field::Field("id", @types.DataType::Int, nullable=true)
  let name = @types.Field::Field("name", @types.DataType::String, nullable=true)
  assert_true(has_field([id, name], "id"))
  assert_true(has_field([id, name], "name"))
  assert_false(has_field([id, name], "Id"))
  assert_false(has_field([id, name], "x"))
  assert_false(has_field([], "id"))
  assert_true(is_negative(Some(-1L)))
  assert_false(is_negative(Some(0L)))
  assert_false(is_negative(Some(1L)))
  assert_false(is_negative(None))
  for
    name in [
      "columnMapping", "deletionVectors", "timestampNtz", "timestampWithoutTimezone",
      "timestampNanos", "typeWidening", "typeWidening-preview", "v2Checkpoint", "vacuumProtocolCheck",
      "catalogManaged", "catalogOwned-preview", "variantType", "variantType-preview",
      "variantShredding", "variantShredding-preview", "adaptiveMetadata-preview",
      "geospatial", "parquetEncryption-dev",
    ] {
    assert_true(reader_writer_feature(name), msg="\{name}")
  }
  for
    name in [
      "appendOnly", "invariants", "rowTracking", "checkConstraints", "changeDataFeed",
      "generatedColumns", "identityColumns", "domainMetadata", "somethingNew", "",
    ] {
    assert_false(reader_writer_feature(name), msg="\{name}")
  }
  for name in ["columnMapping", "deletionVectors", "vacuumProtocolCheck"] {
    assert_true(reader_feature_carried(name), msg="\{name}")
  }
  for
    name in [
      "timestampNtz", "typeWidening", "v2Checkpoint", "appendOnly", "somethingNew",
      "",
    ] {
    assert_false(reader_feature_carried(name), msg="\{name}")
  }
}

///|
test "the two forms a refusal takes, the place it names, and the mapping mode it reads" {
  let place = Where::{ version: 4L, line: 7, }
  assert_eq(place.at(), "commit 4, line 7: ")
  // each builder's words, around texts the production sources really pass it
  assert_eq(
    malformed("the log names no protocol action").message(),
    "Parse error: delta: the log names no protocol action",
  )
  assert_eq(
    cannot_carry(
      "the table needs reader version 4, and this reader implements versions 1 to 3",
    ).message(),
    "Unsupported: delta: the table needs reader version 4, and this reader implements versions 1 to 3",
  )
  assert_eq(
    bad_byte(3, "the bitmap ends before a byte it needs").message(),
    "Parse error: delta: byte 3: the bitmap ends before a byte it needs",
  )
  assert_eq(
    bad_vector("a deletion vector's size -1 is negative").message(),
    "Parse error: delta: a deletion vector's size -1 is negative",
  )
  assert_eq(
    place.bad("the size of the file \"x\" is -5, which is negative").message(),
    "Parse error: delta: commit 4, line 7: the size of the file \"x\" is -5, which is negative",
  )
  assert_eq(
    place
    .refuse(
      "the path \"x\" is absolute, and this reader reads table-relative paths only",
    )
    .message(),
    "Unsupported: delta: commit 4, line 7: the path \"x\" is absolute, and this reader reads table-relative paths only",
  )
  let mapped = [("delta.columnMapping.mode", Some("name"))]
  let none = [("delta.columnMapping.mode", Some("none"))]
  let null = [("delta.columnMapping.mode", None)]
  let other = [("delta.someProperty", Some("x"))]
  assert_true(name_mapping(place, mapped))
  assert_false(name_mapping(place, none))
  assert_false(name_mapping(place, null))
  assert_false(name_mapping(place, other))
  assert_false(name_mapping(place, []))
  assert_true(name_mapping(place, [other[0], mapped[0]]))
  for
    (mode, message) in [
      (
        "id", "Unsupported: delta: commit 4, line 7: the table maps its columns by id, which this reader does not read",
      ),
      (
        "NAME", "Unsupported: delta: commit 4, line 7: the table maps its columns in the mode \"NAME\", which this reader does not read",
      ),
    ] {
    assert_eq(
      refusal_text(
        Ok(name_mapping(place, [("delta.columnMapping.mode", Some(mode))])) catch {
          e => Err(e)
        },
      ),
      message,
    )
  }
}
