// The bitmap of a deletion vector: a Roaring bitmap in the portable
// serialization. Sixty-four-bit positions are split into buckets — the top
// thirty-two bits a key, the bottom thirty-two a bitmap of their own — and
// each 32-bit bitmap into containers of 65,536 positions, each held as a
// sorted array, a bitset or a list of runs. Every count, key and length
// that comes from the bytes is checked against the bytes that remain before
// it is read, and each container is validated as the reference bitmap
// library's checked reader validates it: keys ascending, a run container
// holding a run, every run inside its container and none overlapping or
// touching the one before, an array's values ascending, a bitset's set bits
// equalling its cardinality. Nothing is allocated for a row before the
// bitmaps have proved, against a fixed ceiling, how many rows they can claim.

///|
/// The magic number before a deletion vector's bitmap: 1681511377, which
/// the bytes spell little-endian.
const VECTOR_MAGIC : UInt32 = 1681511377U

///|
/// The cookie a 32-bit bitmap without a run container opens with; the four
/// bytes after it hold its container count.
const COOKIE_NO_RUNS : UInt32 = 12346U

///|
/// The low sixteen bits of the cookie a 32-bit bitmap with run containers
/// opens with; its high sixteen bits hold the container count less one.
const COOKIE_RUNS : UInt32 = 12347U

///|
/// The greatest cardinality a container held as a sorted array has; above
/// it a container that is not a run container is a bitset.
const ARRAY_LIMIT : Int32 = 4096

///|
/// The container count from which a bitmap with run containers carries an
/// offset header.
const OFFSET_THRESHOLD : Int32 = 4

///|
/// The bytes a bitset container takes: 65,536 bits.
const BITSET_BYTES : Int32 = 8192

///|
/// The values one container spans.
const CONTAINER_VALUES : Int64 = 65536L

///|
/// The most rows one decoding materializes. A vector claiming more is
/// refused before a row is pushed, so the bytes cannot ask for a row array
/// larger than this.
const MAX_MARKED_ROWS : Int64 = 67108864L

///|
/// The first row position a 32-bit position cannot hold.
const PAST_ROWS : Int64 = 2147483648L

///|
/// A place in a byte range: `[at, end)` of `bytes`. Whatever the bitmaps
/// read goes through the cursor, which refuses a read the bytes that remain
/// cannot answer.
priv struct Cursor {
  bytes : Bytes
  mut at : Int32
  /// One past the last byte of the range; a file's record moves it to where
  /// the record ends.
  mut end : Int32
}

///|
/// The next byte; the range's end refuses the read.
fn Cursor::byte(self : Cursor) -> Int32 raise @types.DataError {
  if self.at >= self.end {
    raise bad_byte(self.at, "the bitmap ends before a byte it needs")
  }
  let value = self.bytes[self.at].to_int()
  self.at = self.at + 1
  value
}

///|
/// The next sixteen-bit number, little-endian.
fn Cursor::short(self : Cursor) -> Int32 raise @types.DataError {
  let low = self.byte()
  let high = self.byte()
  low | (high << 8)
}

///|
/// The next thirty-two-bit number, little-endian.
fn Cursor::word(self : Cursor) -> UInt32 raise @types.DataError {
  let low = self.short().reinterpret_as_uint()
  let high = self.short().reinterpret_as_uint()
  low | (high << 16)
}

///|
/// The next sixty-four-bit number, little-endian.
fn Cursor::long(self : Cursor) -> UInt64 raise @types.DataError {
  let low = self.word().to_uint64()
  let high = self.word().to_uint64()
  low | (high << 32)
}

///|
/// `count` as a message spells it: `1 byte`, `8 bytes`.
fn bytes_count(count : Int32) -> String {
  if count == 1 {
    "1 byte"
  } else {
    "\{count} bytes"
  }
}

///|
/// Refuse when fewer than `count` bytes remain, naming what they are for.
fn Cursor::need(
  self : Cursor,
  count : Int32,
  what : String,
) -> Unit raise @types.DataError {
  let remaining = self.end - self.at
  if count < 0 || remaining < count {
    raise bad_byte(
      self.at,
      "\{what}: \{bytes_count(count)} \{if count == 1 { "is" } else { "are" }} needed and only \{bytes_count(remaining)} \{if remaining == 1 { "is" } else { "are" }} left",
    )
  }
}

///|
/// The thirty-two-bit number at `at`, big-endian — a checksum or a record's
/// size, which the file spells that way. `at` lies inside the bytes: the
/// caller has proved it.
fn big_endian_word(bytes : Bytes, at : Int32) -> UInt32 {
  let top = bytes[at].to_uint()
  let second = bytes[at + 1].to_uint()
  let third = bytes[at + 2].to_uint()
  let low = bytes[at + 3].to_uint()
  (top << 24) | (second << 16) | (third << 8) | low
}

///|
/// How many rows the bitmaps read so far claim to mark.
priv struct Tally {
  mut marked : Int64
}

///|
/// Push the row position `origin + value`, refusing one past what a 32-bit
/// position holds.
fn push(
  rows : Array[Int32],
  origin : Int64,
  value : Int32,
) -> Unit raise @types.DataError {
  let row = origin + value.to_int64()
  if row >= PAST_ROWS {
    raise cannot_carry(
      "the deletion vector marks row \{row}, past the 2^31 positions a 32-bit row count holds",
    )
  }
  rows.push(row.to_int())
}

///|
/// An array container: `card` sixteen-bit values, each after the one before.
fn read_array(
  cursor : Cursor,
  origin : Int64,
  container : Int32,
  card : Int32,
  rows : Array[Int32],
) -> Unit raise @types.DataError {
  cursor.need(2 * card, "the values of container \{container}")
  let mut previous = -1
  for _ in 0..<card {
    let value = cursor.short()
    if value <= previous {
      raise bad_byte(
        cursor.at - 2,
        "container \{container} holds \{value} after \{previous}: an array container's values ascend",
      )
    }
    previous = value
    push(rows, origin, value)
  }
}

///|
/// A bitset container: 65,536 bits as a thousand and twenty-four words, of
/// which `card` are set.
fn read_bitset(
  cursor : Cursor,
  origin : Int64,
  container : Int32,
  card : Int32,
  rows : Array[Int32],
) -> Unit raise @types.DataError {
  let start = cursor.at
  cursor.need(BITSET_BYTES, "the bits of container \{container}")
  let mut set = 0
  for word in 0..<1024 {
    let bits = cursor.long()
    set = set + bits.popcnt()
    // One round per set bit: the lowest goes first, and clearing it moves
    // on to the next.
    let mut rest = bits
    while rest != 0UL {
      push(rows, origin, word * 64 + rest.ctz())
      rest = rest & (rest - 1UL)
    }
  }
  if set != card {
    raise bad_byte(
      start,
      "container \{container} sets \{set} bits where its cardinality says \{card}",
    )
  }
}

///|
/// A run container: a count of runs, then each run's first value and its
/// length less one — its last value, that is — every run inside the container
/// and every run after the one before it, with a value between them.
fn read_runs(
  cursor : Cursor,
  origin : Int64,
  container : Int32,
  card : Int32,
  rows : Array[Int32],
) -> Unit raise @types.DataError {
  let count_at = cursor.at
  let runs = cursor.short()
  if runs == 0 {
    raise bad_byte(
      count_at,
      "container \{container} is a run container with no run",
    )
  }
  cursor.need(4 * runs, "the runs of container \{container}")
  let pairs : Array[(Int32, Int32)] = []
  let mut total = 0L
  let mut previous_end = -1
  for run in 0..<runs {
    let run_at = cursor.at
    let start = cursor.short()
    let end = start + cursor.short()
    if end > 65535 {
      raise bad_byte(
        run_at,
        "run \{run} of container \{container} ends at \{end}, past 65535",
      )
    }
    if run > 0 && start <= previous_end + 1 {
      raise bad_byte(
        run_at,
        "run \{run} of container \{container} starts at \{start}, at or next to the end of the run before it",
      )
    }
    previous_end = end
    total = total + (end - start).to_int64() + 1L
    pairs.push((start, end))
  }
  // The declared cardinality is the ceiling the bitmap's claim was checked
  // against; a run set that spells another count is not the container its
  // description promises, and pushing it would escape that ceiling.
  if total != card.to_int64() {
    raise bad_byte(
      count_at,
      "container \{container} spans \{total} values where its description names \{card}",
    )
  }
  for pair in pairs {
    for value in pair.0..<=pair.1 {
      push(rows, origin, value)
    }
  }
}

///|
/// Read a 32-bit Roaring bitmap from the cursor: its cookie, the marks of
/// its run containers when it has them, its containers' descriptions — keys
/// ascending, each with its cardinality less one — its offsets when it
/// carries them, then each container's values, offset by `origin` and
/// pushed into `rows`. The bitmap ends where its last container does.
fn read_bitmap(
  cursor : Cursor,
  origin : Int64,
  rows : Array[Int32],
  tally : Tally,
) -> Unit raise @types.DataError {
  let cookie_at = cursor.at
  let cookie = cursor.word()
  let (count, runs, offsets) = if cookie == COOKIE_NO_RUNS {
    let named = cursor.word()
    if named > 65536U {
      raise bad_byte(
        cookie_at,
        "the cookie names \{named} containers, past the 65536 a bitmap holds",
      )
    }
    (named.reinterpret_as_int(), false, true)
  } else if (cookie & 0xFFFFU) == COOKIE_RUNS {
    let named = (cookie >> 16).reinterpret_as_int() + 1
    (named, true, named >= OFFSET_THRESHOLD)
  } else {
    raise bad_byte(cookie_at, "\{cookie} is not a Roaring bitmap's cookie")
  }
  let run_marks : Array[Byte] = []
  if runs {
    let marks = (count + 7) / 8
    cursor.need(marks, "the run containers' marks")
    for _ in 0..<marks {
      run_marks.push(cursor.byte().to_byte())
    }
  }
  let described_at = cursor.at
  cursor.need(4 * count, "the container descriptions")
  let keys : Array[Int32] = []
  let cards : Array[Int32] = []
  let mut marked = 0L
  for i in 0..<count {
    // where this container's description starts: its key, then its
    // cardinality less one
    let described = cursor.at
    let key = cursor.short()
    if i > 0 && key <= keys[i - 1] {
      raise bad_byte(
        described,
        "container \{i} has the key \{key}, which does not follow \{keys[i - 1]}",
      )
    }
    let card = cursor.short() + 1
    keys.push(key)
    cards.push(card)
    marked = marked + card.to_int64()
  }
  let claimed = tally.marked + marked
  if claimed > MAX_MARKED_ROWS {
    raise cannot_carry(
      "byte \{described_at}: the deletion vector claims \{claimed} rows, past the \{MAX_MARKED_ROWS} this reader materializes at once",
    )
  }
  tally.marked = claimed
  if offsets {
    cursor.need(4 * count, "the container offsets")
    cursor.at = cursor.at + 4 * count
  }
  for i in 0..<count {
    let card = cards[i]
    let base = origin + keys[i].to_int64() * CONTAINER_VALUES
    let marked_run = runs && ((run_marks[i / 8].to_int() >> (i % 8)) & 1) == 1
    if marked_run {
      read_runs(cursor, base, i, card, rows)
    } else if card <= ARRAY_LIMIT {
      read_array(cursor, base, i, card, rows)
    } else {
      read_bitset(cursor, base, i, card, rows)
    }
  }
}

///|
/// Read the 64-bit portable bitmap: the bucket count, then each bucket's
/// key and its own 32-bit bitmap, the keys ascending as the format asks. A
/// bucket's key is the top thirty-two bits of its rows' positions, so a key
/// past zero marks rows past what a 32-bit position holds: refused by name
/// before the key is multiplied out.
fn read_treemap(
  cursor : Cursor,
  rows : Array[Int32],
  tally : Tally,
) -> Unit raise @types.DataError {
  let count_at = cursor.at
  cursor.need(8, "the bucket count")
  let buckets = cursor.long()
  // The fewest bytes a bucket takes are twelve: its key, its cookie and
  // its container count.
  let remaining = (cursor.end - cursor.at).to_uint64()
  if buckets > remaining / 12UL {
    raise bad_byte(
      count_at,
      "the header names \{buckets} buckets and \{remaining} bytes remain",
    )
  }
  let mut previous = -1L
  for i in 0..<buckets.to_int() {
    let key_at = cursor.at
    let key = cursor.word().to_int64()
    if i > 0 && key <= previous {
      raise bad_byte(
        key_at,
        "bucket \{i} has the key \{key}, which does not follow \{previous}",
      )
    }
    if key > 0 {
      raise cannot_carry(
        "byte \{key_at}: bucket \{i} has the key \{key}, whose rows lie past the 2^31 positions a 32-bit row count holds",
      )
    }
    previous = key
    read_bitmap(cursor, key * 4294967296L, rows, tally)
  }
}

///|
/// What lies at a vector's offset: the vector itself — the inline data — or
/// the file's record around it, or a 32-bit bitmap on its own.
fn decode_vector(
  bytes : Bytes,
  offset : Int64,
  size : Int64,
) -> Array[Int32] raise @types.DataError {
  let length = bytes.length().to_int64()
  if offset < 0 {
    raise bad_vector("a deletion vector's offset \{offset} is negative")
  }
  if size < 0 {
    raise bad_vector("a deletion vector's size \{size} is negative")
  }
  if offset > length || size > length - offset {
    raise bad_vector(
      "the bytes end at \{length} before a deletion vector at offset \{offset} with size \{size}",
    )
  }
  let start = offset.to_int()
  if size < 4 {
    raise bad_byte(start, "\{size} bytes are too few for a deletion vector")
  }
  let cursor = Cursor::{ bytes, at: start, end: start + size.to_int(), }
  let first = cursor.word()
  let rows : Array[Int32] = []
  let tally = Tally::{ marked: 0L, }
  if first == VECTOR_MAGIC {
    read_treemap(cursor, rows, tally)
  } else if first == COOKIE_NO_RUNS || (first & 0xFFFFU) == COOKIE_RUNS {
    cursor.at = start
    read_bitmap(cursor, 0L, rows, tally)
  } else {
    // A file's record: the vector's size as a big-endian number, the vector,
    // and its four-byte checksum — so the record ends four bytes past the
    // vector's size twice over.
    let spelled = ((first << 24) |
    ((first & 0xFF00U) << 8) |
    ((first >> 8) & 0xFF00U) |
    (first >> 24)).to_int64()
    if spelled != size || size < 8 {
      raise bad_byte(
        start,
        "\{first} is neither a deletion vector's magic number nor a Roaring bitmap's cookie",
      )
    }
    let magic_at = start + 4
    let magic = cursor.word()
    if magic != VECTOR_MAGIC {
      raise bad_byte(
        magic_at,
        "\{magic} is not a deletion vector's magic number",
      )
    }
    if size + 8 > length - offset {
      raise bad_byte(
        start + 4 + size.to_int(),
        "the record's checksum lies past the bytes, which end at \{length}",
      )
    }
    cursor.end = start + 4 + size.to_int()
    let stored = big_endian_word(bytes, cursor.end)
    let computed = @crc.crc32_update(0U, bytes[magic_at:cursor.end])
    if stored != computed {
      raise bad_byte(
        cursor.end,
        "the record's checksum is \{stored} and its bytes give \{computed}",
      )
    }
    read_treemap(cursor, rows, tally)
  }
  // Bytes after the bitmap, up to the end of its range, are not read: a
  // writer pads a vector, and the reference reader reads by the bitmap alone.
  rows
}
