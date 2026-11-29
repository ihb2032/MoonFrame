// Whitebox tests over the portable Roaring bitmap: the two cookies, the
// array, bitmap and run containers, and each shape that does not hold
// together.

///|
/// The text `roaring_members` refuses `bytes` with.
fn roaring_text(bytes : Bytes) -> String {
  let outcome : Result[Array[Int64], @types.DataError] = Ok(
    roaring_members(bytes, "d"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
/// A little-endian 32-bit word.
fn word32(value : Int32) -> Array[Int32] {
  [
    value & 0xFF,
    (value >> 8) & 0xFF,
    (value >> 16) & 0xFF,
    (value >> 24) & 0xFF,
  ]
}

///|
/// A little-endian 16-bit word.
fn word16(value : Int32) -> Array[Int32] {
  [value & 0xFF, (value >> 8) & 0xFF]
}

///|
test "a bitmap shorter than its header is refused" {
  @test.assert_eq(
    roaring_text(Bytes::make(7, b'\x00')),
    "Parse error: lance: the deletion file \"d\": 7 bytes, shorter than a bitmap's header",
  )
}

///|
test "a bitmap of another cookie is refused" {
  let bytes = bytes_of([0, 0, 0, 0, 0, 0, 0, 0])
  @test.assert_eq(
    roaring_text(bytes),
    "Parse error: lance: the deletion file \"d\": a bitmap whose cookie is 0",
  )
}

///|
test "a bitmap of more containers than a count holds is refused" {
  let units = word32(12346)
  for unit in [0x01, 0x00, 0x01, 0x00] {
    units.push(unit)
  }
  @test.assert_eq(
    roaring_text(bytes_of(units)),
    "Parse error: lance: the deletion file \"d\": a bitmap of 65537 containers",
  )
}

///|
test "a bitmap whose containers its bytes cannot hold is refused" {
  let units = word32(12346)
  for unit in word32(3) {
    units.push(unit)
  }
  @test.assert_eq(
    roaring_text(bytes_of(units)),
    "Parse error: lance: the deletion file \"d\": a bitmap of 3 containers in 8 bytes",
  )
}

///|
/// A bitmap without runs: the cookie, `count` containers described by
/// `(key, cardinality - 1)` and their array values, with the offset table
/// zeroed.
fn no_runs(containers : Array[(Int32, Int32, Array[Int32])]) -> Bytes {
  let units = word32(12346)
  for unit in word32(containers.length()) {
    units.push(unit)
  }
  // The descriptions, then the offset table (stepped over), then values.
  for (key, card, _) in containers {
    for unit in word16(key) {
      units.push(unit)
    }
    for unit in word16(card - 1) {
      units.push(unit)
    }
  }
  for _ in containers {
    for unit in word32(0) {
      units.push(unit)
    }
  }
  for (_, _, values) in containers {
    for value in values {
      for unit in word16(value) {
        units.push(unit)
      }
    }
  }
  bytes_of(units)
}

///|
test "an array container's values are its members, above its key" {
  let bytes = no_runs([(0, 1, [5]), (1, 1, [0])])
  @test.assert_eq(roaring_members(bytes, "d"), [5L, 65536L])
}

///|
test "array containers out of key order, past their bytes, or not increasing are refused" {
  @test.assert_eq(
    roaring_text(no_runs([(1, 1, [0]), (0, 1, [0])])),
    "Parse error: lance: the deletion file \"d\": container keys out of order",
  )
  @test.assert_eq(
    roaring_text(no_runs([(0, 3, [1])])),
    "Parse error: lance: the deletion file \"d\": an array container that runs past its bytes",
  )
  @test.assert_eq(
    roaring_text(no_runs([(0, 2, [9, 9])])),
    "Parse error: lance: the deletion file \"d\": an array container whose values do not increase",
  )
}

///|
test "a bitmap container past its bytes, or of another count than its description, is refused" {
  // Cardinality 4097 is past the array maximum; no 8,192 bytes follow.
  @test.assert_eq(
    roaring_text(no_runs([(0, 4097, [])])),
    "Parse error: lance: the deletion file \"d\": a bitmap container that runs past its bytes",
  )
  let units = word32(12346)
  for unit in word32(1) {
    units.push(unit)
  }
  // The description, the offset table, then the 8,192 value bytes.
  for unit in word16(0) {
    units.push(unit)
  }
  for unit in word16(4096) {
    units.push(unit)
  }
  for unit in word32(0) {
    units.push(unit)
  }
  for i = 0; i < 8192; i = i + 1 {
    units.push(0)
  }
  @test.assert_eq(
    roaring_text(bytes_of(units)),
    "Parse error: lance: the deletion file \"d\": a bitmap container of 0 values where its description names 4097",
  )
}

///|
/// A bitmap with runs: one run container of `(start, length)` runs.
fn runs(runs : Array[(Int32, Int32)]) -> Bytes {
  // Cookie: the low half 12347, the high half count - 1 (one container).
  let cookie = 12347 | (0 << 16)
  let units = word32(cookie)
  // Bytes 4 to 7 pad the header; the run bitmap starts at byte 8.
  for i = 0; i < 4; i = i + 1 {
    units.push(0)
  }
  units.push(0x01) // The run bitmap: bit 0 set, one container.
  for unit in word16(0) {
    units.push(unit)
  }
  for unit in word16(runs.length() - 1) {
    units.push(unit)
  }
  for unit in word16(runs.length()) {
    units.push(unit)
  }
  for (start, length) in runs {
    for unit in word16(start) {
      units.push(unit)
    }
    for unit in word16(length) {
      units.push(unit)
    }
  }
  bytes_of(units)
}

///|
test "a run container's runs are its members" {
  @test.assert_eq(roaring_members(runs([(5, 2)]), "d"), [5L, 6L])
}

///|
test "a run container with no run, past its bytes, out of its container or into its neighbour is refused" {
  @test.assert_eq(
    roaring_text(runs([])),
    "Parse error: lance: the deletion file \"d\": a run container with no run",
  )
  let units = word32(12347)
  for i = 0; i < 4; i = i + 1 {
    units.push(0)
  }
  units.push(0x01)
  for unit in word16(0) {
    units.push(unit)
  }
  for unit in word16(0) {
    units.push(unit)
  }
  for unit in word16(2) {
    units.push(unit)
  }
  @test.assert_eq(
    roaring_text(bytes_of(units)),
    "Parse error: lance: the deletion file \"d\": a run container that runs past its bytes",
  )
  @test.assert_eq(
    roaring_text(runs([(65535, 2)])),
    "Parse error: lance: the deletion file \"d\": a run that runs past its container or into the one before it",
  )
  @test.assert_eq(
    roaring_text(runs([(0, 1), (1, 1)])),
    "Parse error: lance: the deletion file \"d\": a run that runs past its container or into the one before it",
  )
}
