// Whitebox round-trips for the compact protocol — every primitive the
// metadata layer uses, written by the writer and read back by the reader,
// plus the unknown-field skip the forward-compatibility rule needs.

///|
test "compact round-trip: scalars, deltas, and the long-form id" {
  let w = thrift_writer()
  w.i32_field(1, 42)
  w.i64_field(2, -1234567890123L)
  w.field_header(3, 1)
  w.field_header(4, 2)
  w.text_field(5, "name")
  // A delta above 15 exercises the absolute-id spelling.
  w.i32_field(40, 7)
  w.struct_end()
  let bytes = w.finish()
  let r = thrift_reader(bytes)
  let mut last = 0
  let seen : Array[String] = []
  for ;; {
    let h = r.field_header(last).unwrap()
    if h.wire is Stop {
      break
    }
    last = h.id
    match h.id {
      1 => seen.push("i32=\{r.zigzag_i32().unwrap()}")
      2 => seen.push("i64=\{r.zigzag_i64().unwrap()}")
      3 => seen.push("bool_true")
      4 => seen.push("bool_false")
      5 => seen.push("text=\{r.text().unwrap()}")
      40 => seen.push("long=\{r.zigzag_i32().unwrap()}")
      _ => {
        assert_true(r.skip(h.wire))
        seen.push("skipped")
      }
    }
  }
  assert_eq(seen, [
    "i32=42", "i64=-1234567890123", "bool_true", "bool_false", "text=name", "long=7",
  ])
}

///|
test "compact round-trip: nested struct and binary" {
  let w = thrift_writer()
  w.struct_field_begin(1)
  w.i32_field(2, 5)
  w.binary_field(3, b"\x01\x02\xff")
  w.struct_end()
  w.i64_field(9, 1L)
  w.struct_end()
  let r = thrift_reader(w.finish())
  let mut last = 0
  let mut outer = 0
  let inner : Array[String] = []
  for ;; {
    let h = r.field_header(last).unwrap()
    if h.wire is Stop {
      break
    }
    last = h.id
    if h.id == 1 && h.wire is StructV {
      let mut last_inner = 0
      for ;; {
        let hi = r.field_header(last_inner).unwrap()
        if hi.wire is Stop {
          break
        }
        last_inner = hi.id
        if hi.id == 2 {
          inner.push("i=\{r.zigzag_i32().unwrap()}")
        } else if hi.id == 3 {
          let b = r.binary().unwrap()
          inner.push("len=\{b.length()}:0x\{b[0].to_int()}")
        }
      }
    } else if h.id == 9 {
      outer = r.zigzag_i64().unwrap().to_int()
    }
  }
  assert_eq(inner, ["i=5", "len=3:0x1"])
  assert_eq(outer, 1)
}

///|
test "the reader skips unknown fields by wire type" {
  // A struct carrying a binary (id 7), a list of i32 (id 8), and a
  // nested struct (id 9) around the known i32 at id 2 — reading only
  // the known field must land on the right bytes.
  let w = thrift_writer()
  w.i32_field(2, 11)
  w.binary_field(7, b"unknown")
  // A list of three varints, element wire type i32 (5).
  w.field_header(8, 9)
  w.list_header(3, 5)
  w.write_zigzag(1L)
  w.write_zigzag(2L)
  w.write_zigzag(3L)
  w.struct_field_begin(9)
  w.i32_field(1, 4)
  w.struct_end()
  w.struct_end()
  let r = thrift_reader(w.finish())
  let mut last = 0
  let mut value = 0
  for ;; {
    let h = r.field_header(last).unwrap()
    if h.wire is Stop {
      break
    }
    last = h.id
    if h.id == 2 {
      value = r.zigzag_i32().unwrap()
    } else {
      assert_true(r.skip(h.wire))
    }
  }
  assert_eq(value, 11)
}

///|
test "a byte field skips as its one raw byte" {
  // Wire type 3 (BYTE) carries a single raw byte, not the varint the
  // i16 / i32 family rides — the parquet metadata itself spells no byte
  // field, so the type matters to the unknown-field skip alone. A skip
  // that read it as a varint would swallow the next header's first byte
  // through the continuation bit, so the i32 after it reading back
  // proves the spelling. Bytes: field 1 (delta 1, type 3) + 0xAB, field
  // 2 (delta 1, type 5) + zigzag 11, stop.
  let bytes = Bytes::from_array([0x13, 0xAB, 0x15, 0x16, 0x00])
  let r = thrift_reader(bytes)
  let mut last = 0
  let mut value = 0
  for ;; {
    let h = r.field_header(last).unwrap()
    if h.wire is Stop {
      break
    }
    last = h.id
    if h.id == 1 {
      assert_true(h.wire is ByteV)
      assert_true(r.skip(h.wire))
    } else if h.id == 2 {
      value = r.zigzag_i32().unwrap()
    }
  }
  assert_eq(value, 11)
  // A byte field's payload cut short refuses rather than aborting: the
  // header byte is consumed, nothing follows it.
  let cut = thrift_reader(Bytes::from_array([0x13]))
  cut.pos = 1
  assert_true(!cut.skip(ByteV))
}

///|
test "a list of byte elements skips one byte each" {
  // Field 1 (delta 1, type 9), a two-element list of bytes (0x23: size
  // 2, element type 3), elements 0xAB / 0xCD — both past 0x80, so a
  // varint reading would fold the pair into one element and misalign
  // the field after it — then field 2's i32 and the stop.
  let bytes = Bytes::from_array([0x19, 0x23, 0xAB, 0xCD, 0x15, 0x16, 0x00])
  let r = thrift_reader(bytes)
  let mut last = 0
  let mut value = 0
  for ;; {
    let h = r.field_header(last).unwrap()
    if h.wire is Stop {
      break
    }
    last = h.id
    if h.id == 1 {
      assert_true(r.skip(h.wire))
    } else if h.id == 2 {
      value = r.zigzag_i32().unwrap()
    }
  }
  assert_eq(value, 11)
}

///|
test "a bool field skipped as unknown consumes no payload" {
  // The compact protocol's bool field carries its value in its field
  // header's type nibble, so the skip consumes nothing after the
  // header — the field after it parses from its own header onward.
  // Bytes: bool field 1 true (0x11), bool field 2 false (0x12), i32
  // field 3 (0x15, zigzag 7 = 0x0E), stop.
  let bytes = Bytes::from_array([0x11, 0x12, 0x15, 0x0E, 0x00])
  let r = thrift_reader(bytes)
  let mut last = 0
  let mut value = 0
  for ;; {
    let h = r.field_header(last).unwrap()
    if h.wire is Stop {
      break
    }
    last = h.id
    if h.id == 3 {
      value = r.zigzag_i32().unwrap()
    } else {
      assert_true(h.wire is BoolTrue || h.wire is BoolFalse)
      assert_true(r.skip(h.wire))
    }
  }
  assert_eq(value, 7)
}

///|
test "the skipper walks the wire shapes parquet itself never spells" {
  // The forward-compatibility rule: a skipper that meets a wire shape
  // the parquet metadata itself never carries still walks it. An i64
  // list element (element wire 6) consumes its varint — bytes: field 1
  // a list (0x19), one i64 element (0x16, varint 0x2A), stop — and a
  // Stop wire (the struct terminator, handed to a skip only by a
  // hostile stream) consumes nothing at all.
  let i64_list = Bytes::from_array([0x19, 0x16, 0x2A, 0x00])
  let r = thrift_reader(i64_list)
  let h = r.field_header(0).unwrap()
  assert_true(h.wire is ListV)
  assert_true(r.skip(h.wire))
  assert_true(thrift_reader(i64_list).skip(Stop))
}

///|
test "a varint wider than 64 bits refuses instead of dropping its high bits" {
  // Nine continuation bytes and a tenth byte of one spell 2^63 exactly.
  let top = thrift_reader(b"\x80\x80\x80\x80\x80\x80\x80\x80\x80\x01")
  assert_eq(top.varint(), Some(0x8000_0000_0000_0000UL))
  // A tenth byte above one — or with its continuation bit set — names
  // bits no 64-bit value holds; the pre-hardening reader kept the low
  // seven and dropped the rest.
  for tenth in [0x02, 0x7F, 0x80, 0xFF] {
    let wider = Bytes::from_array([
      0x80,
      0x80,
      0x80,
      0x80,
      0x80,
      0x80,
      0x80,
      0x80,
      0x80,
      tenth.to_byte(),
    ])
    assert_true(thrift_reader(wider).varint() is None)
  }
  // A tenth byte of zero ends a ten-byte spelling inside the range.
  let zero = thrift_reader(b"\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x00")
  assert_eq(zero.varint(), Some(0x7FFF_FFFF_FFFF_FFFFUL))
}

///|
test "a truncated buffer refuses instead of aborting" {
  let w = thrift_writer()
  w.binary_field(3, b"\x01\x02\x03")
  let whole = w.finish()
  for cut in 0..<whole.length() {
    let partial = Bytes::makei(cut, i => whole[i])
    let r = thrift_reader(partial)
    let h = r.field_header(0)
    // Whatever decodes, nothing aborts; a cut mid-value refuses.
    match h {
      Some(header) => if header.id == 3 { assert_true(r.binary() is None) }
      None => ()
    }
  }
}
