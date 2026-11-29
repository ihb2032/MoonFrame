// The reader's units on their own: the numbers read off bytes, the cell a
// kind spells over bytes, the dtype a block's member must carry, the tick
// counts in every unit, and the chunk filters undone.

///|
/// The eight bytes of `value`, little-endian.
fn eight(value : UInt64) -> Bytes {
  let p = Put::new()
  for i in 0..<8 {
    ignore(p.byte(((value >> (i * 8)) & 0xFFUL).to_int()))
  }
  p.bytes()
}

///|
test "a count or an address read past what a 64-bit word holds is held as the word's largest" {
  let bytes = eight(0x8000_0000_0000_0000UL)
  assert_eq(raw_at(bytes, 0, 8), 9223372036854775807L)
  assert_eq(number_at(bytes, 0, 8), 9223372036854775807L)
  assert_eq(raw_at(eight(0xFFFF_FFFF_FFFF_FFFFUL), 0, 8), -1L)
  assert_eq(raw_at(eight(0x0000_0000_0000_FFFFUL), 0, 2), -1L)
  let r = over(bytes).reader(0)
  assert_eq(r.number(8), 9223372036854775807L)
  // The undefined address where an object is needed.
  let u = over(eight(0xFFFF_FFFF_FFFF_FFFFUL)).reader(0)
  assert_eq(
    refused(() => ignore(u.address())),
    "Parse error: hdf: byte 0: the undefined address is named where an object is needed",
  )
  // A reader stopped short of the file: the read that crosses its stop.
  let stopped = over(Bytes::make(16, b'\x00')).reader(8)
  stopped.end = 12
  assert_eq(stopped.u32(), 0L)
  assert_eq(
    refused(() => ignore(stopped.u32())),
    "Parse error: hdf: byte 12: the data ends at byte 12, 4 bytes being needed",
  )
  assert_eq(
    refused(() => ignore(stopped.signature("TREE", "version 1 B-tree node"))),
    "Parse error: hdf: byte 12: the data ends at byte 12, 4 bytes being needed",
  )
  let wrong = over(b"TRXX").reader(0)
  assert_eq(
    refused(() => ignore(wrong.signature("TREE", "version 1 B-tree node"))),
    "Parse error: hdf: byte 0: the version 1 B-tree node does not start with the signature TREE",
  )
  assert_true(fits(bytes, 0, 8L))
  assert_false(fits(bytes, 0, 9L))
  assert_false(fits(bytes, -1, 1L))
  assert_true(seen([3, 5], 5))
  assert_false(seen([3, 5], 4))
}

///|
test "an unsigned integer past 64 bits reads as none, and a float of four bytes widens exactly" {
  let bytes = eight(0xFFFF_FFFF_FFFF_FFFFUL)
  assert_eq(integer_at(bytes, 0, 8, true, false), Some(-1L))
  assert_eq(integer_at(bytes, 0, 8, false, false), None)
  assert_eq(integer_at(bytes, 0, 4, false, true), Some(0xFFFF_FFFFL))
  assert_eq(integer_at(bytes, 0, 2, true, false), Some(-1L))
  assert_eq(integer_at(bytes, 0, 1, true, false), Some(-1L))
  let infinity = real_at(b"\x00\x00\x80\x7f", 0, 4, false)
  assert_false(infinity.is_nan())
  assert_false(infinity.is_finite())
  let quiet = real_at(b"\x00\x00\xc0\x7f", 0, 4, false)
  assert_true(quiet.is_nan())
  assert_true(real_at(b"\xff\xff\x7f\x7f", 0, 4, true).is_nan())
  assert_eq(real_at(b"\x00\x00\x80\xff", 0, 4, false), -(1.0 / 0.0))
  let single = Put::new().put(Put::new().le(4, 0x7FC0_0000L)).bytes()
  assert_true(real_at(single, 0, 4, false).is_nan())
  assert_eq(real_at(eight(0x4059_0000_0000_0000UL), 0, 8, false), 100.0)
  // The same numbers spelled big-endian: the leading bytes come first.
  assert_eq(real_at(eight(0x5940UL), 0, 8, true), 100.0)
  assert_eq(real_at(eight(0xF03FUL), 0, 8, true), 1.0)
}

///|
test "an attribute of the wrong kind, or of several values, is refused by the accessor asked" {
  let file = over(b"0123456789abcdef")
  let number = Attr::{ dtype: Integer(8, true, false), elements: 1L, at: 0, }
  assert_eq(
    refused(() => ignore(number.raw(file, "the attribute \"x\""))),
    "Parse error: hdf: the attribute \"x\" is not a string",
  )
  assert_eq(
    refused(() => ignore(number.string(file, "the attribute \"x\""))),
    "Parse error: hdf: the attribute \"x\" is not a string",
  )
  assert_eq(
    refused(() => ignore(number.flag(file, "the attribute \"x\""))),
    "Parse error: hdf: the attribute \"x\" is not a boolean",
  )
  let wide = Attr::{ dtype: Flag, elements: 2L, at: 0, }
  assert_eq(
    refused(() => ignore(wide.flag(file, "the attribute \"x\""))),
    "Parse error: hdf: the attribute \"x\" holds 2 values, not one",
  )
  assert_eq(
    refused(() => ignore(wide.single("the attribute \"x\""))),
    "Parse error: hdf: the attribute \"x\" holds 2 values, not one",
  )
  let vlen = Attr::{ dtype: VlenText, elements: 1L, at: 0, }
  assert_eq(
    refused(() => ignore(vlen.raw(file, "the attribute \"x\""))),
    "Unsupported: hdf: the attribute \"x\" is a variable-length string, which this reader does not read",
  )
  assert_eq(
    refused(() => ignore(vlen.string(file, "the attribute \"x\""))),
    "Unsupported: hdf: the attribute \"x\" is a variable-length string, which this reader does not read",
  )
  let text = Attr::{ dtype: Text(4), elements: 1L, at: 0, }
  assert_eq(text.raw(file, "the attribute \"x\"").length(), 4)
  assert_eq(text.string(file, "the attribute \"x\""), "0123")
  let flag = Attr::{
    dtype: Choice(Integer(1, false, false)),
    elements: 1L,
    at: 0,
  }
  assert_eq(flag.flag(file, "the attribute \"x\""), true)
  assert_eq(cut_nul(b"a\x00\x00\x00", 0, 4), 1)
}

///|
test "a dtype spelled over a member of another datatype is a contradiction, and one not carried is refused by name" {
  let file = over(b"0123456789abcdef")
  let named = "column \"c\""
  let contradiction = "Parse error: hdf: column \"c\": the dtype \"SPELL\" is spelled over a member of another datatype"
  assert_eq(
    refused(() => ignore(kind_of("float16", Real(4, false), file, named, None))),
    "Unsupported: hdf: column \"c\" has the dtype \"float16\", which this reader does not carry",
  )
  assert_eq(
    refused(() => ignore(kind_of("float32", Real(8, false), file, named, None))),
    contradiction.replace(old="SPELL", new="float32"),
  )
  assert_eq(
    refused(() => {
      ignore(kind_of("float64", Integer(8, true, false), file, named, None))
    }),
    contradiction.replace(old="SPELL", new="float64"),
  )
  assert_eq(
    refused(() => ignore(kind_of("bool", Real(8, false), file, named, None))),
    contradiction.replace(old="SPELL", new="bool"),
  )
  assert_eq(
    refused(() => ignore(kind_of("str", Real(8, false), file, named, None))),
    contradiction.replace(old="SPELL", new="str"),
  )
  assert_eq(
    refused(() => {
      ignore(kind_of("datetime64[us]", Real(8, false), file, named, None))
    }),
    contradiction.replace(old="SPELL", new="datetime64[us]"),
  )
  assert_eq(
    refused(() => {
      ignore(kind_of("timedelta64[us]", Real(8, false), file, named, None))
    }),
    contradiction.replace(old="SPELL", new="timedelta64[us]"),
  )
  assert_eq(
    refused(() => {
      ignore(kind_of("complex128", Real(8, false), file, named, None))
    }),
    "Unsupported: hdf: column \"c\" has the dtype \"complex128\", which this reader does not carry",
  )
  assert_eq(
    refused(() => {
      ignore(kind_of("int", Integer(8, true, false), file, named, None))
    }),
    "Unsupported: hdf: column \"c\" has the dtype \"int\", which this reader does not carry",
  )
  assert_eq(
    refused(() => {
      ignore(kind_of("uint", Integer(8, false, false), file, named, None))
    }),
    "Unsupported: hdf: column \"c\" has the dtype \"uint\", which this reader does not carry",
  )
  assert_eq(
    refused(() => {
      ignore(kind_of("int32", Integer(8, true, false), file, named, None))
    }),
    contradiction.replace(old="SPELL", new="int32"),
  )
  assert_eq(
    refused(() => {
      ignore(kind_of("uint8", Integer(1, true, false), file, named, None))
    }),
    contradiction.replace(old="SPELL", new="uint8"),
  )
  // The kinds a dtype spells over the member it asks for.
  assert_true(
    kind_of("float32", Real(4, false), file, named, None)
    is Kind::Number(4, false),
  )
  assert_true(
    kind_of("int16", Integer(2, true, false), file, named, None)
    is Kind::Whole(2, true, false),
  )
  assert_true(
    kind_of("uint64", Integer(8, false, false), file, named, None)
    is Kind::Whole(8, false, false),
  )
  assert_true(
    kind_of("bool", Choice(Integer(1, false, false)), file, named, None)
    is Kind::Flag,
  )
  assert_true(
    kind_of("bool", Integer(1, false, false), file, named, None) is Kind::Flag,
  )
  assert_true(
    kind_of("bytes3", Text(3), file, named, Some("nan"))
    is Kind::Words(3, false, Some("nan")),
  )
  assert_true(
    kind_of("str", VlenText, file, named, None) is Kind::Words(16, true, None),
  )
  assert_true(
    kind_of("datetime64[ms]", Integer(8, true, false), file, named, None)
    is Kind::Instant(Tick::Millis, false),
  )
  assert_true(
    kind_of("timedelta64[s]", Integer(8, true, true), file, named, None)
    is Kind::Span(Tick::Secs, true),
  )
  assert_true(
    kind_of("datetime64", Integer(8, true, false), file, named, None)
    is Kind::Instant(Tick::Nanos, false),
  )
  assert_true(unit_of("datetime64", named) is Tick::Nanos)
  assert_eq(
    refused(() => {
      ignore(
        kind_of("datetime64[D]", Integer(8, true, false), file, named, None),
      )
    }),
    "Unsupported: hdf: column \"c\" has the dtype \"datetime64[D]\", a unit this reader does not carry",
  )
}

///|
test "a tick count past what its unit holds is refused, naming the unit" {
  assert_eq(micros(5L, Tick::Micros, 1, "t"), 5L)
  assert_eq(micros(5L, Tick::Millis, 1, "t"), 5000L)
  assert_eq(micros(5L, Tick::Secs, 1, "t"), 5000000L)
  assert_eq(micros(5000L, Tick::Nanos, 1, "t"), 5L)
  let top = 9223372036854775807L
  assert_eq(micros(top / 1000L, Tick::Millis, 1, "t"), top - top % 1000L)
  assert_eq(
    refused(() => ignore(micros(top / 1000L + 1L, Tick::Millis, 2, "t"))),
    "Invalid operation: hdf: row 2, column \"t\": the 9223372036854776 milliseconds past the epoch, past what a microsecond count can hold",
  )
  assert_eq(
    refused(() => ignore(micros(-(top / 1000L) - 1L, Tick::Millis, 1, "t"))),
    "Invalid operation: hdf: row 1, column \"t\": the -9223372036854776 milliseconds past the epoch, past what a microsecond count can hold",
  )
  assert_eq(
    refused(() => ignore(micros(top / 1000000L + 1L, Tick::Secs, 1, "t"))),
    "Invalid operation: hdf: row 1, column \"t\": the 9223372036855 seconds past the epoch, past what a microsecond count can hold",
  )
  assert_eq(
    refused(() => ignore(micros(-(top / 1000000L) - 1L, Tick::Secs, 1, "t"))),
    "Invalid operation: hdf: row 1, column \"t\": the -9223372036855 seconds past the epoch, past what a microsecond count can hold",
  )
  assert_eq(
    refused(() => ignore(micros(1500L, Tick::Nanos, 3, "t"))),
    "Invalid operation: hdf: row 3, column \"t\": a nanosecond tick that is not a whole number of microseconds, which this reader does not carry",
  )
}

///|
test "a cell's text must be well formed, and an unsigned cell past 64 bits is refused" {
  assert_eq(
    refused(() => ignore(decode(b"\xff\xfe", 1, "s"))),
    "Parse error: hdf: row 1, column \"s\": the text is not well-formed UTF-8",
  )
  // A name the file spells — a link's, a member's — likewise, by its byte.
  assert_eq(
    refused(() => ignore(text(b"\xff\xfe", 0, 2, "a link name"))),
    "Parse error: hdf: byte 0: a link name is not well-formed UTF-8",
  )
  assert_eq(text(b"a\xc3\xa9\x00", 0, 3, "a link name"), "aé")
  assert_eq(decode(b"abc\x00\x00", 1, "s"), "abc")
  let file = over(b"0123456789abcdef")
  let past = eight(0x8000_0000_0000_0000UL)
  assert_eq(
    refused(() => {
      ignore(cell(past, 0, Kind::Whole(8, false, false), file, 1, "u"))
    }),
    "Invalid operation: hdf: row 1, column \"u\": the unsigned value 9223372036854775808, past a 64-bit integer",
  )
  assert_eq(
    refused(() => ignore(names_of(PNone, "the names are not a list"))),
    "Parse error: hdf: the names are not a list",
  )
  assert_eq(
    refused(() => ignore(names_of(PList([PNone]), "the names are not a list"))),
    "Parse error: hdf: the names are not a list",
  )
  assert_eq(names_of(PList([PStr("a"), PInt(7L)]), "x"), ["a", "7"])
}

///|
test "a chunk whose filters cannot be undone, or that decodes to another size, is refused" {
  let data = b"abcdefgh"
  let chunk = Chunk::{ offset: 0L, size: 8L, mask: 0, at: 40, }
  assert_eq(unfilter(chunk, data, [], 8L).length(), 8)
  assert_eq(
    refused(() => ignore(unfilter(chunk, data, [], 7L))),
    "Parse error: hdf: byte 40: a chunk that decodes to 8 bytes where its layout says 7",
  )
  // A filter the chunk's mask skips: an optional one is passed over, a
  // mandatory one is a contradiction.
  let optional = [Filter::{ id: 9, optional: true, data: [], }]
  assert_eq(
    unfilter(
      Chunk::{ offset: 0L, size: 8L, mask: 1, at: 40, },
      data,
      optional,
      8L,
    ).length(),
    8,
  )
  assert_eq(
    refused(() => {
      ignore(
        unfilter(
          Chunk::{ offset: 0L, size: 8L, mask: 1, at: 40, },
          data,
          [Filter::{ id: 3, optional: false, data: [], }],
          8L,
        ),
      )
    }),
    "Parse error: hdf: byte 40: the chunk skips the mandatory filter fletcher32",
  )
  assert_eq(filter_name(1), "deflate")
  assert_eq(filter_name(2), "shuffle")
  assert_eq(filter_name(3), "fletcher32")
  assert_eq(filter_name(999), "unnamed")
  assert_eq(
    refused(() => ignore(unfletcher(b"abcd", 9))),
    "Parse error: hdf: byte 9: a chunk of 4 bytes with a fletcher32 checksum to hold",
  )
  let sum = fletcher32(b"abcdefgh", 8)
  let checksummed = Put::new()
    .put(Put::new().text("abcdefgh"))
    .le(4, sum.reinterpret_as_int64())
    .bytes()
  assert_eq(unfletcher(checksummed, 0), b"abcdefgh")
  assert_eq(fletcher32(b"abc", 3), 0x25C5_C462UL)
  assert_eq(fletcher32(b"abcdefgh", 8), 0xE1EB_9195UL)
  assert_eq(
    refused(() => {
      ignore(
        unshuffle(b"abcdefgh", Filter::{ id: 2, optional: false, data: [], }, 3),
      )
    }),
    "Parse error: hdf: byte 3: a shuffle filter whose element size is 0",
  )
  assert_eq(
    refused(() => {
      ignore(
        unshuffle(
          b"abcdefgh",
          Filter::{ id: 2, optional: false, data: [9L], },
          3,
        ),
      )
    }),
    "Parse error: hdf: byte 3: a shuffle filter whose element size is 9",
  )
  assert_eq(
    refused(() => {
      ignore(
        unshuffle(b"abcdef", Filter::{ id: 2, optional: false, data: [4L], }, 3),
      )
    }),
    "Parse error: hdf: byte 3: a shuffled chunk of 6 bytes that 4-byte elements cannot spell",
  )
  // The shuffled form of `abcdefgh` as four two-byte elements.
  assert_eq(
    unshuffle(b"acegbdfh", Filter::{ id: 2, optional: false, data: [2L], }, 0),
    b"abcdefgh",
  )
}
