// Whitebox tests over the portable Roaring bitmap: the two cookies, the
// array, bitmap and run containers, and each shape that does not hold
// together.

///|
/// The most rows these fixtures' fragments hold: past every 32-bit Roaring
/// position, so the mark bound never fires unless a test sets it.
const TEST_MAX : Int64 = 4294967296L

///|
/// The text `roaring_members` refuses `bytes` with when the fragment holds
/// `max_rows` rows.
fn roaring_text_at(bytes : Bytes, max_rows : Int64) -> String {
  let outcome : Result[Array[Int64], @types.DataError] = Ok(
    roaring_members(bytes, "d", max_rows),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
/// The text `roaring_members` refuses `bytes` with.
fn roaring_text(bytes : Bytes) -> String {
  roaring_text_at(bytes, TEST_MAX)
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
  // One container whose description fits but whose offset word does not.
  let units = word32(12346)
  for unit in word32(1) {
    units.push(unit)
  }
  for _ in 0..<7 {
    units.push(0)
  }
  @test.assert_eq(
    roaring_text(bytes_of(units)),
    "Parse error: lance: the deletion file \"d\": a bitmap of 1 containers in 15 bytes",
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
  @test.assert_eq(roaring_members(bytes, "d", TEST_MAX), [5L, 65536L])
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
/// A bitmap with runs: one run container whose runs are `(start, length
/// less one)` pairs — `(5, 2)` holds 5, 6 and 7.
fn runs(runs : Array[(Int32, Int32)]) -> Bytes {
  // Cookie: the low half 12347, the high half count - 1 (one container).
  let cookie = 12347 | (0 << 16)
  let units = word32(cookie)
  // The run bitset follows the cookie at once: bit 0 set, one container.
  units.push(0x01)
  let mut card = 0
  for (_, stored) in runs {
    card = card + stored + 1
  }
  for unit in word16(0) {
    units.push(unit)
  }
  for unit in word16(card - 1) {
    units.push(unit)
  }
  for unit in word16(runs.length()) {
    units.push(unit)
  }
  for (start, stored) in runs {
    for unit in word16(start) {
      units.push(unit)
    }
    for unit in word16(stored) {
      units.push(unit)
    }
  }
  bytes_of(units)
}

///|
test "a run container's runs are its members, a length less one each" {
  @test.assert_eq(roaring_members(runs([(5, 2)]), "d", TEST_MAX), [5L, 6L, 7L])
  @test.assert_eq(roaring_members(runs([(0, 0)]), "d", TEST_MAX), [0L])
  @test.assert_eq(roaring_members(runs([(65535, 0)]), "d", TEST_MAX), [65535L])
}

///|
test "a run container allows runs that touch, and refuses ones that overlap" {
  @test.assert_eq(roaring_members(runs([(0, 1), (2, 1)]), "d", TEST_MAX), [
    0L, 1L, 2L, 3L,
  ])
  @test.assert_eq(
    roaring_text(runs([(0, 2), (2, 0)])),
    "Parse error: lance: the deletion file \"d\": a run that overlaps the one before it",
  )
  @test.assert_eq(
    roaring_text(runs([(5, 0), (5, 0)])),
    "Parse error: lance: the deletion file \"d\": a run that overlaps the one before it",
  )
}

///|
test "a mark at or past the fragment's rows is refused before it is pushed" {
  @test.assert_eq(roaring_members(runs([(5, 0)]), "d", 6L), [5L])
  assert_true(
    roaring_text_at(runs([(5, 0)]), 5L).contains(
      "row 5 of a fragment of 5 rows",
    ),
  )
}

///|
test "a run container with no run, past its bytes or out of its container is refused" {
  @test.assert_eq(
    roaring_text(runs([])),
    "Parse error: lance: the deletion file \"d\": a run container with no run",
  )
  let units = word32(12347)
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
  // Four containers whose descriptions and offsets end exactly where the
  // bytes do: the first run container's count has no byte left to read.
  let cut = word32(12347 | (3 << 16))
  cut.push(0x01)
  for _ in 0..<4 {
    for unit in word16(0) {
      cut.push(unit)
    }
    for unit in word16(0) {
      cut.push(unit)
    }
  }
  for _ in 0..<4 {
    for unit in word32(0) {
      cut.push(unit)
    }
  }
  @test.assert_eq(
    roaring_text(bytes_of(cut)),
    "Parse error: lance: the deletion file \"d\": a run container whose run count runs past its bytes",
  )
  @test.assert_eq(
    roaring_text(runs([(65535, 2)])),
    "Parse error: lance: the deletion file \"d\": a run that runs past its container",
  )
}

///|
/// A five-container bitmap with runs under the cookie of 12347: two run
/// containers among three arrays, its offset table stepped over.
fn five_containers() -> Bytes {
  let units = word32(12347 | (4 << 16))
  // The run bitset: one byte, bits 1 and 2 set.
  units.push(0x06)
  // The descriptions: (key, cardinality less one).
  for (key, card) in [(0, 4), (1, 5), (2, 1), (3, 1), (4, 1)] {
    for unit in word16(key) {
      units.push(unit)
    }
    for unit in word16(card - 1) {
      units.push(unit)
    }
  }
  // The offset table: five words, stepped over.
  for _ in 0..<5 {
    for unit in word32(0) {
      units.push(unit)
    }
  }
  // Container 0: the array 1, 2, 3, 4.
  for value in [1, 2, 3, 4] {
    for unit in word16(value) {
      units.push(unit)
    }
  }
  // Container 1: the runs 5, 6, 7 and the touching 8, 9.
  for unit in word16(2) {
    units.push(unit)
  }
  for (start, stored) in [(5, 2), (8, 1)] {
    for unit in word16(start) {
      units.push(unit)
    }
    for unit in word16(stored) {
      units.push(unit)
    }
  }
  // Container 2: the run 10.
  for unit in word16(1) {
    units.push(unit)
  }
  for unit in word16(10) {
    units.push(unit)
  }
  for unit in word16(0) {
    units.push(unit)
  }
  // Containers 3 and 4: the arrays 0 and 3.
  for value in [0, 3] {
    for unit in word16(value) {
      units.push(unit)
    }
  }
  bytes_of(units)
}

///|
test "a bitmap of several containers reads each kind in order" {
  @test.assert_eq(roaring_members(five_containers(), "d", TEST_MAX), [
    1L, 2L, 3L, 4L, 65541L, 65542L, 65543L, 65544L, 65545L, 131082L, 196608L, 262147L,
  ])
}
