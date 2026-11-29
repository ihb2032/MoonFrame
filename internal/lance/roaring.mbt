///|
/// The cookie of a serialized bitmap without run containers; the count of
/// containers follows it.
const ROARING_NO_RUNS : UInt64 = 12346UL

///|
/// The cookie of a serialized bitmap with run containers, in the low half
/// of the first word; the count of containers less one follows it in the
/// high half.
const ROARING_RUNS : UInt64 = 12347UL

///|
/// From this many containers up, a bitmap with run containers carries an
/// offset table; one without always does.
const ROARING_OFFSETS_FROM : Int32 = 4

///|
/// The most values an array container holds; past it a container is a
/// bitmap.
const ARRAY_MAX : Int32 = 4096

///|
/// Append one marked row, refusing a position the fragment does not hold —
/// before it reaches the array, so a bitmap cannot ask for more rows than
/// the fragment has.
fn push_member(
  out : Array[Int64],
  row : Int64,
  max_rows : Int64,
  path : String,
) -> Unit raise @types.DataError {
  if row >= max_rows {
    raise malformed(
      "the deletion file \"\{path}\": row \{row} of a fragment of \{max_rows} rows",
    )
  }
  out.push(row)
}

///|
/// The members of a Roaring bitmap of 32-bit integers, in increasing
/// order — the portable serialization: a cookie; when it names one, the
/// bitset of run containers, one bit a container, right after it; for each
/// container a key, the high 16 bits of its values, beside its cardinality
/// less one; the offset table, which is stepped over and which a cookie
/// with runs carries only from four containers up; then the containers,
/// each its sorted 16-bit values, an 8,192-byte bitmap, or runs of a first
/// value and a length less one. A cookie of another kind, a count the
/// bytes cannot hold, keys out of order and a container that does not hold
/// together are refused. A mark at or past `max_rows` is refused before it
/// is pushed, so a bitmap cannot ask for more rows than the fragment holds.
fn roaring_members(
  bytes : Bytes,
  path : String,
  max_rows : Int64,
) -> Array[Int64] raise @types.DataError {
  let size = bytes.length()
  if size < 8 {
    raise malformed(
      "the deletion file \"\{path}\": \{size} bytes, shorter than a bitmap's header",
    )
  }
  let cookie = uint_at(bytes, 0, 4)
  let runs = cookie != ROARING_NO_RUNS && (cookie & 0xFFFFUL) == ROARING_RUNS
  let (count, at, offsets) = if cookie == ROARING_NO_RUNS {
    let count = uint_at(bytes, 4, 4)
    if count > 65536UL {
      raise malformed(
        "the deletion file \"\{path}\": a bitmap of \{count} containers",
      )
    }
    (count.to_int(), 8, true)
  } else if runs {
    let count = ((cookie >> 16) + 1UL).to_int()
    (count, 4 + (count + 7) / 8, count >= ROARING_OFFSETS_FROM)
  } else {
    raise malformed(
      "the deletion file \"\{path}\": a bitmap whose cookie is \{cookie}",
    )
  }
  // Every container takes its four bytes of description and at least two
  // of values.
  if at > size || count > (size - at) / 6 {
    raise malformed(
      "the deletion file \"\{path}\": a bitmap of \{count} containers in \{size} bytes",
    )
  }
  // The descriptions, and the offsets a bitmap of that many containers
  // carries, must fit what follows the run bitset.
  let header_end = at.to_int64() +
    4L * count.to_int64() * (if offsets { 2L } else { 1L })
  if header_end > size.to_int64() {
    raise malformed(
      "the deletion file \"\{path}\": a bitmap of \{count} containers in \{size} bytes",
    )
  }
  let out : Array[Int64] = []
  let mut cursor = header_end.to_int()
  let mut last_key = -1L
  for i = 0; i < count; i = i + 1 {
    let described = at + 4 * i
    let key = uint_at(bytes, described, 2).reinterpret_as_int64()
    if key <= last_key {
      raise malformed(
        "the deletion file \"\{path}\": container keys out of order",
      )
    }
    last_key = key
    let card = uint_at(bytes, described + 2, 2).to_int() + 1
    let base = key << 16
    let run = runs && bit_at(bytes, (4 + i / 8) * 8 + i % 8)
    if run {
      if size - cursor < 2 {
        raise malformed(
          "the deletion file \"\{path}\": a run container whose run count runs past its bytes",
        )
      }
      let run_count = uint_at(bytes, cursor, 2).to_int()
      cursor = cursor + 2
      if run_count == 0 {
        raise malformed(
          "the deletion file \"\{path}\": a run container with no run",
        )
      }
      if run_count * 4 > size - cursor {
        raise malformed(
          "the deletion file \"\{path}\": a run container that runs past its bytes",
        )
      }
      let mut last_end = -1L
      for r = 0; r < run_count; r = r + 1 {
        let start = uint_at(bytes, cursor, 2).reinterpret_as_int64()
        let stored = uint_at(bytes, cursor + 2, 2).reinterpret_as_int64()
        cursor = cursor + 4
        let last = start + stored
        if last > 0xFFFFL {
          raise malformed(
            "the deletion file \"\{path}\": a run that runs past its container",
          )
        }
        if r > 0 && start <= last_end {
          raise malformed(
            "the deletion file \"\{path}\": a run that overlaps the one before it",
          )
        }
        last_end = last
        for k = 0L; k <= stored; k = k + 1 {
          push_member(out, base + start + k, max_rows, path)
        }
      }
    } else if card <= ARRAY_MAX {
      if card * 2 > size - cursor {
        raise malformed(
          "the deletion file \"\{path}\": an array container that runs past its bytes",
        )
      }
      let mut previous = -1L
      for k = 0; k < card; k = k + 1 {
        let value = uint_at(bytes, cursor + 2 * k, 2).reinterpret_as_int64()
        if value <= previous {
          raise malformed(
            "the deletion file \"\{path}\": an array container whose values do not increase",
          )
        }
        previous = value
        push_member(out, base + value, max_rows, path)
      }
      cursor = cursor + card * 2
    } else {
      if size - cursor < 8192 {
        raise malformed(
          "the deletion file \"\{path}\": a bitmap container that runs past its bytes",
        )
      }
      let mut seen = 0
      for word = 0; word < 1024; word = word + 1 {
        let bits = uint_at(bytes, cursor + 8 * word, 8)
        for bit = 0; bit < 64; bit = bit + 1 {
          if ((bits >> bit) & 1UL) == 1UL {
            seen = seen + 1
            push_member(
              out,
              base + (word * 64 + bit).to_int64(),
              max_rows,
              path,
            )
          }
        }
      }
      if seen != card {
        raise malformed(
          "the deletion file \"\{path}\": a bitmap container of \{seen} values where its description names \{card}",
        )
      }
      cursor = cursor + 8192
    }
  }
  out
}
