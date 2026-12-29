// German Strings (`StringViewArray`): a 16-byte fixed-width view per string
// cell instead of an offsets + bytes pair. Each view carries the cell's
// byte length, its first four UTF-8 bytes as a big-endian prefix, and
// either the remaining bytes inline (cells up to 12 bytes) or a reference
// into an immutable payload buffer. Reading, equality, and ordering check
// the prefix first, so an unequal short or common-prefix cell is rejected
// without touching payload bytes; short cells never touch a payload buffer
// at all. The 16-byte layout is byte-addressed, identical on all four
// targets, and keeps no `UInt64` on `js`.

///|
/// Cells at most this many UTF-8 bytes stay inline: four prefix bytes plus
/// the eight tail bytes of the 16-byte view.
const STRING_VIEW_INLINE_MAX : Int32 = 12

///|
/// Bytes per view slot: length (4), prefix (4), then eight inline tail
/// bytes or the buffer id and byte offset.
const STRING_VIEW_SLOT_BYTES : Int32 = 16

///|
/// An immutable fixed-width string buffer. Every cell is one 16-byte view
/// over `views`; a cell longer than 12 UTF-8 bytes references a slice of
/// `buffers` through its buffer id and offset, while a shorter cell stores
/// its bytes inline inside the view. Null slots remain the caller's
/// convention (the empty byte range backed by the column's validity bitmap).
#derive(Debug)
pub struct StringViewArray {
  priv views : Bytes
  // Slot index of cell 0 within `views` — non-zero only for a zero-copy
  // `slice_view`, whose slots are shared from the parent buffer.
  priv base : Int32
  priv buffers : Array[Bytes]
  priv len : Int32
}

///|
pub extend StringViewArray with Debug::{to_repr}

// ── Slot field helpers ────────────────────────────────────────────────

///|
/// Byte offset of slot `slot`'s 16-byte view — the one addressing formula
/// every reader and writer shares.
fn view_slot_offset(
  slot : Int32,
) -> Int32 where {
  proof_ensure: res => string_view_slot_offset_ok(slot, res),
} {
  slot * STRING_VIEW_SLOT_BYTES
}

///|
/// Little-endian `Int32` stored at `at` in `bytes`; caller guarantees four
/// in-bounds bytes.
fn read_i32_le(bytes : Bytes, at : Int32) -> Int32 {
  let b0 = bytes[at].to_int()
  let b1 = bytes[at + 1].to_int()
  let b2 = bytes[at + 2].to_int()
  let b3 = bytes[at + 3].to_int()
  b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
}

///|
/// Store `value` little-endian at `at` in a builder array.
fn write_i32_le(buf : FixedArray[Byte], at : Int32, value : Int32) -> Unit {
  buf[at] = (value & 0xFF).to_byte()
  buf[at + 1] = ((value >> 8) & 0xFF).to_byte()
  buf[at + 2] = ((value >> 16) & 0xFF).to_byte()
  buf[at + 3] = ((value >> 24) & 0xFF).to_byte()
}

///|
/// Copy four bytes from `src` at `src_at` to a builder array at `dst_at`.
fn copy_four(
  dst : FixedArray[Byte],
  dst_at : Int32,
  src : FixedArray[Byte],
  src_at : Int32,
) -> Unit {
  dst[dst_at] = src[src_at]
  dst[dst_at + 1] = src[src_at + 1]
  dst[dst_at + 2] = src[src_at + 2]
  dst[dst_at + 3] = src[src_at + 3]
}

// ── Constructors ──────────────────────────────────────────────────────

///|
/// Encode `values` into one fixed-width view array: cells of at most 12
/// UTF-8 bytes stay inline in their view, longer cells copy their bytes
/// into the shared payload buffer. The values array is read, never
/// retained. Refuses with `InvalidOperation` when the long-cell payload
/// exceeds `2^31 - 1` bytes, the exact bound the payload offsets index.
pub fn StringViewArray::from_strings(
  values : Array[String],
) -> StringViewArray raise @types.DataError {
  StringViewArray::from_strings_capped(values, UTF8_MAX_PAYLOAD)
}

///|
/// `from_strings` with the payload bound as a parameter: production passes
/// `UTF8_MAX_PAYLOAD`; whitebox tests pass a small bound to reach the same
/// refusal without multi-gigabyte strings.
fn StringViewArray::from_strings_capped(
  values : Array[String],
  cap : Int64,
) -> StringViewArray raise @types.DataError {
  let n = values.length()
  let mut total : Int64 = 0L
  for v in values {
    let len = encoded_len(v)
    if len > STRING_VIEW_INLINE_MAX.to_int64() {
      total = total + len
    }
  }
  if total > cap {
    raise @types.DataError::InvalidOperation(
      "string column construction would build \{total} payload bytes, past the \{cap} an Int32-offset column can index",
    )
  }
  let views = FixedArray::make(n * STRING_VIEW_SLOT_BYTES, (0 : Byte))
  let payload = FixedArray::make(total.to_int(), (0 : Byte))
  let mut pool_at = 0
  for i, v in values {
    let len64 = encoded_len(v)
    let len = len64.to_int()
    let slot = view_slot_offset(i)
    write_i32_le(views, slot, len)
    if len <= STRING_VIEW_INLINE_MAX {
      ignore(encode_into(v, views, slot + 4))
    } else {
      ignore(encode_into(v, payload, pool_at))
      copy_four(views, slot + 4, payload, pool_at)
      write_i32_le(views, slot + 8, 0)
      write_i32_le(views, slot + 12, pool_at)
      pool_at = pool_at + len
    }
  }
  {
    views: views.unsafe_reinterpret_as_bytes(),
    base: 0,
    buffers: [payload.unsafe_reinterpret_as_bytes()],
    len: n,
  }
}

///|
/// Encode optional strings, `None` slots as the empty placeholder, under
/// the same rules and payload bound as `from_strings`.
pub fn StringViewArray::from_string_options(
  values : Array[String?],
) -> StringViewArray raise @types.DataError {
  StringViewArray::from_strings(values.map(v => v.unwrap_or("")))
}

// ── Inspection ────────────────────────────────────────────────────────

///|
/// Number of cells.
pub fn StringViewArray::len(self : StringViewArray) -> Int32 {
  self.len
}

///|
/// Byte length of cell `i` — read from the view's length field, without
/// touching the payload buffer even for long cells.
fn StringViewArray::byte_len(self : StringViewArray, i : Int32) -> Int32 {
  let slot = view_slot_offset(self.base + i)
  read_i32_le(self.views, slot)
}

///|
/// The payload byte bound a `StringViewArray` can index: its offsets are
/// `Int32`, so one dense column holds at most `2^31 - 1` payload bytes.
pub fn StringViewArray::payload_limit() -> Int64 {
  UTF8_MAX_PAYLOAD
}

///|
/// Bytes cell `i` contributes to the payload buffer: zero for an inline
/// cell (up to `STRING_VIEW_INLINE_MAX` bytes), its encoded length for a
/// long cell. Summing this over a dense column's cells is the payload bound
/// `from_strings` enforces; a dictionary expansion previews it the same way.
pub fn StringViewArray::payload_bytes(
  self : StringViewArray,
  i : Int32,
) -> Int32 {
  let len = self.byte_len(i)
  if len > STRING_VIEW_INLINE_MAX {
    len
  } else {
    0
  }
}

///|
/// The cell's first four UTF-8 bytes as a big-endian `UInt32`, zero-padded
/// past the cell's end. Comparing two prefixes as unsigned integers gives
/// the lexicographic order of their first four bytes; differing prefixes
/// decide cell ordering without reading payload bytes.
pub fn StringViewArray::prefix_be(self : StringViewArray, i : Int32) -> UInt32 {
  let slot = view_slot_offset(self.base + i) + 4
  let b0 = self.views[slot].to_int()
  let b1 = self.views[slot + 1].to_int()
  let b2 = self.views[slot + 2].to_int()
  let b3 = self.views[slot + 3].to_int()
  let bits : Int32 = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
  bits.reinterpret_as_uint()
}

///|
/// Zero-copy byte range of cell `i` as a `BytesView`: an inline cell views
/// the slot's own bytes inside `views` (no allocation), and a long cell
/// views its range in the referenced immutable payload buffer.
pub fn StringViewArray::cell_bytes(
  self : StringViewArray,
  i : Int32,
) -> BytesView {
  let slot = view_slot_offset(self.base + i)
  let len = read_i32_le(self.views, slot)
  if len <= STRING_VIEW_INLINE_MAX {
    let start = slot + 4
    self.views.exact_view(start~, end=start + len)
  } else {
    let buf_id = read_i32_le(self.views, slot + 8)
    let offset = read_i32_le(self.views, slot + 12)
    self.buffers[buf_id].exact_view(start=offset, end=offset + len)
  }
}

///|
/// Decode one cell's UTF-8 (or WTF-8 surrogate spelling) bytes into a
/// `String`, the inverse of the buffer's encoder.
fn decode_cell(view : BytesView) -> String {
  let end = view.length()
  let out = StringBuilder()
  let mut p = 0
  while p < end {
    let b0 = view.at(p).to_int()
    let cp = if b0 < 0x80 {
      p = p + 1
      b0
    } else if b0 < 0xE0 {
      let cp = ((b0 & 0x1F) << 6) | (view.at(p + 1).to_int() & 0x3F)
      p = p + 2
      cp
    } else if b0 < 0xF0 {
      let cp = ((b0 & 0x0F) << 12) |
        ((view.at(p + 1).to_int() & 0x3F) << 6) |
        (view.at(p + 2).to_int() & 0x3F)
      p = p + 3
      cp
    } else {
      let cp = ((b0 & 0x07) << 18) |
        ((view.at(p + 1).to_int() & 0x3F) << 12) |
        ((view.at(p + 2).to_int() & 0x3F) << 6) |
        (view.at(p + 3).to_int() & 0x3F)
      p = p + 4
      cp
    }
    out.write_char(cp.unsafe_to_char())
  }
  out.to_string()
}

///|
/// Decode cell `i` into a `String` (`i` in `[0, len)`).
pub fn StringViewArray::get(self : StringViewArray, i : Int32) -> String {
  decode_cell(self.cell_bytes(i))
}

///|
/// Decode every cell in order.
pub fn StringViewArray::to_strings(self : StringViewArray) -> Array[String] {
  Array::makei(self.len, i => self.get(i))
}

///|
/// Whether cell `i`'s bytes are all 7-bit ASCII, decided on the zero-copy
/// byte view without decoding.
pub fn StringViewArray::is_ascii_range(
  self : StringViewArray,
  i : Int32,
) -> Bool {
  @memscan.is_valid_ascii(self.cell_bytes(i))
}

///|
/// Byte-wise equality of two cells: length and prefix are checked first,
/// then the remaining bytes; a differing prefix rejects without touching
/// payload bytes.
pub fn StringViewArray::cell_eq(
  self : StringViewArray,
  i : Int32,
  other : StringViewArray,
  j : Int32,
) -> Bool {
  let li = self.byte_len(i)
  if li != other.byte_len(j) {
    return false
  }
  if self.prefix_be(i) != other.prefix_be(j) {
    return false
  }
  if li <= 4 {
    return true
  }
  let a = self.cell_bytes(i)
  let b = other.cell_bytes(j)
  for k in 0..<li {
    if a.at(k) != b.at(k) {
      return false
    }
  }
  true
}

///|
/// Lexicographic byte order of two cells (UTF-8 byte order is code-point
/// order): prefixes compared as unsigned integers decide a differing first
/// four bytes; equal prefixes fall back to the full byte range and length.
pub fn StringViewArray::cell_cmp(
  self : StringViewArray,
  i : Int32,
  other : StringViewArray,
  j : Int32,
) -> Int32 {
  let pi = self.prefix_be(i)
  let pj = other.prefix_be(j)
  if pi != pj {
    return if pi < pj { -1 } else { 1 }
  }
  let a = self.cell_bytes(i)
  let b = other.cell_bytes(j)
  let len = a.length()
  let olen = b.length()
  let shared = if len < olen { len } else { olen }
  for k in 0..<shared {
    let x = a.at(k).to_int()
    let y = b.at(k).to_int()
    if x != y {
      return if x < y { -1 } else { 1 }
    }
  }
  if len < olen {
    -1
  } else if len > olen {
    1
  } else {
    0
  }
}

// ── Transforms ────────────────────────────────────────────────────────

///|
/// An empty string-view array: no slots and no payload buffer. The total
/// zero value of the layout.
pub fn StringViewArray::empty() -> StringViewArray {
  { views: b"", base: 0, buffers: [], len: 0, }
}

///|
/// Whether `len` repeated copies of `value` fit a `StringViewArray`: cells
/// of at most `STRING_VIEW_INLINE_MAX` bytes stay inline and take no payload,
/// longer cells count their bytes against `UTF8_MAX_PAYLOAD`.
pub fn StringViewArray::repeat_fits(value : String, len : Int32) -> Bool {
  if len <= 0 {
    return true
  }
  let bytes = encoded_len(value)
  if bytes <= STRING_VIEW_INLINE_MAX.to_int64() {
    true
  } else {
    bytes <= UTF8_MAX_PAYLOAD / len.to_int64()
  }
}

///|
/// Zero-copy view of `[start, start + length)`: the views and payload
/// buffers are shared, and only the starting slot index shifts. The caller
/// guarantees `0 <= start` and `start + length <= len`.
pub fn StringViewArray::slice_view(
  self : StringViewArray,
  start : Int32,
  length : Int32,
) -> StringViewArray {
  {
    views: self.views,
    base: self.base + start,
    buffers: self.buffers,
    len: length,
  }
}

///|
/// Gather `indices` into a fresh view array: inline views copy their
/// sixteen bytes verbatim, long cells copy their payload range into one new
/// payload buffer. A negative index yields the empty cell placeholder (the
/// engine row-map sentinel), so a gather can rebuild a nullable column in
/// one pass. Refuses past the payload bound before allocating, the same
/// refusal `from_strings` carries, with the same payload bound.
pub fn StringViewArray::take_view(
  self : StringViewArray,
  indices : ArrayView[Int32],
) -> StringViewArray raise @types.DataError {
  let n = indices.length()
  let lens : FixedArray[Int32] = FixedArray::make(n, 0)
  let mut total : Int64 = 0L
  for k in 0..<n {
    let i = indices[k]
    let len = if i >= 0 { self.byte_len(i) } else { 0 }
    lens[k] = len
    if len > STRING_VIEW_INLINE_MAX {
      total = total + len.to_int64()
    }
  }
  if total > UTF8_MAX_PAYLOAD {
    raise @types.DataError::InvalidOperation(
      "gather would build a string column of \{total} payload bytes, past the \{UTF8_MAX_PAYLOAD} an Int32-offset column can index",
    )
  }
  let views = FixedArray::make(n * STRING_VIEW_SLOT_BYTES, (0 : Byte))
  let payload = FixedArray::make(total.to_int(), (0 : Byte))
  let mut pool_at = 0
  for k in 0..<n {
    let i = indices[k]
    if i >= 0 {
      let src = view_slot_offset(self.base + i)
      let dst = view_slot_offset(k)
      views.blit_from_bytes(dst, self.views, src, STRING_VIEW_SLOT_BYTES)
      let len = lens[k]
      if len > STRING_VIEW_INLINE_MAX {
        payload.blit_from_bytesview(pool_at, self.cell_bytes(i))
        write_i32_le(views, dst + 8, 0)
        write_i32_le(views, dst + 12, pool_at)
        pool_at = pool_at + len
      }
    }
  }
  {
    views: views.unsafe_reinterpret_as_bytes(),
    base: 0,
    buffers: [payload.unsafe_reinterpret_as_bytes()],
    len: n,
  }
}

///|
/// Concatenate several view arrays into one: every cell's 16-byte view is
/// copied in part order (inline slots verbatim), while long cells copy
/// their payload into one fresh shared buffer. Refuses past the payload
/// bound before allocating, the same refusal `from_strings` carries, with
/// the same message. The parts are read, never retained.
pub fn StringViewArray::concat(
  parts : ArrayView[StringViewArray],
) -> StringViewArray raise @types.DataError {
  StringViewArray::concat_capped(parts, UTF8_MAX_PAYLOAD)
}

///|
/// `concat` with the payload bound as a parameter: production passes
/// `UTF8_MAX_PAYLOAD`; whitebox tests pass a small bound to reach the same
/// refusal without multi-gigabyte strings.
fn StringViewArray::concat_capped(
  parts : ArrayView[StringViewArray],
  cap : Int64,
) -> StringViewArray raise @types.DataError {
  let mut n = 0
  let mut total : Int64 = 0L
  for part in parts {
    n = n + part.len
    for i in 0..<part.len {
      let len = part.byte_len(i)
      if len > STRING_VIEW_INLINE_MAX {
        total = total + len.to_int64()
      }
    }
  }
  if total > cap {
    raise @types.DataError::InvalidOperation(
      "string column construction would build \{total} payload bytes, past the \{cap} an Int32-offset column can index",
    )
  }
  let views = FixedArray::make(n * STRING_VIEW_SLOT_BYTES, (0 : Byte))
  let payload = FixedArray::make(total.to_int(), (0 : Byte))
  let mut k = 0
  let mut pool_at = 0
  for part in parts {
    for i in 0..<part.len {
      let src = view_slot_offset(part.base + i)
      let dst = view_slot_offset(k)
      views.blit_from_bytes(dst, part.views, src, STRING_VIEW_SLOT_BYTES)
      let len = part.byte_len(i)
      if len > STRING_VIEW_INLINE_MAX {
        payload.blit_from_bytesview(pool_at, part.cell_bytes(i))
        write_i32_le(views, dst + 8, 0)
        write_i32_le(views, dst + 12, pool_at)
        pool_at = pool_at + len
      }
      k = k + 1
    }
  }
  {
    views: views.unsafe_reinterpret_as_bytes(),
    base: 0,
    buffers: [payload.unsafe_reinterpret_as_bytes()],
    len: n,
  }
}

// ── UTF-8 / WTF-8 encoding helpers ────────────────────────────────────

///|
/// The payload bound of the layout: length and offset fields are `Int32`, so
/// one string column indexes at most `2^31 - 1` payload bytes (and at most
/// `2^31 - 1` cells). Both `from_strings` and the amplified `take_view`
/// refusal name this bound.
const UTF8_MAX_PAYLOAD : Int64 = 2_147_483_647L

///|
/// UTF-8 byte length of one string's encoding. Walks UTF-16 code units with
/// `encode_into`'s exact rules, so the two never disagree on a length. Rides
/// `Int64`: one string can encode past `Int32::MAX` bytes, and a wrapped
/// length would slip under the payload cap and reach a negative allocation.
fn encoded_len(s : String) -> Int64 {
  let n = s.length()
  let mut len : Int64 = 0L
  let mut i = 0
  while i < n {
    let u = s[i].to_int()
    if u < 0x80 {
      len = len + 1L
      i = i + 1
    } else if u < 0x800 {
      len = len + 2L
      i = i + 1
    } else if u >= 0xD800 && u <= 0xDBFF && i + 1 < n {
      let v = s[i + 1].to_int()
      if v >= 0xDC00 && v <= 0xDFFF {
        len = len + 4L
        i = i + 2
      } else {
        // High surrogate whose pair is missing or not a low surrogate: the
        // WTF-8 3-byte spelling, so the cell round-trips through `encode_into`.
        len = len + 3L
        i = i + 1
      }
    } else {
      len = len + 3L
      i = i + 1
    }
  }
  len
}

///|
/// Encode one string's UTF-16 code units into `buf` starting at `at`,
/// returning the byte count written. Total — MoonBit strings can legally
/// hold an unpaired surrogate half, and core's encoder *aborts* on one, so
/// this encoder writes the WTF-8 3-byte spelling for it instead: the cell
/// round-trips through `StringViewArray::get` byte-exact, and the write paths
/// keep their own refuse-rather-than-corrupt surrogate check.
fn encode_into(s : String, buf : FixedArray[Byte], at : Int32) -> Int32 {
  // The 3-byte encoding of one UTF-16 unit outside the ASCII / 2-byte ranges.
  // For a surrogate unit this is the WTF-8 spelling of the half itself.
  fn encode_wtf8_unit(u : Int32, at : Int32) -> Int32 {
    buf[at] = (0xE0 | (u >> 12)).to_byte()
    buf[at + 1] = (0x80 | ((u >> 6) & 0x3F)).to_byte()
    buf[at + 2] = (0x80 | (u & 0x3F)).to_byte()
    3
  }

  let n = s.length()
  let mut p = at
  let mut i = 0
  while i < n {
    let u = s[i].to_int()
    if u < 0x80 {
      buf[p] = u.to_byte()
      p = p + 1
      i = i + 1
    } else if u < 0x800 {
      buf[p] = (0xC0 | (u >> 6)).to_byte()
      buf[p + 1] = (0x80 | (u & 0x3F)).to_byte()
      p = p + 2
      i = i + 1
    } else if u >= 0xD800 && u <= 0xDBFF && i + 1 < n {
      let v = s[i + 1].to_int()
      if v >= 0xDC00 && v <= 0xDFFF {
        let cp = 0x10000 + ((u - 0xD800) << 10) + (v - 0xDC00)
        buf[p] = (0xF0 | (cp >> 18)).to_byte()
        buf[p + 1] = (0x80 | ((cp >> 12) & 0x3F)).to_byte()
        buf[p + 2] = (0x80 | ((cp >> 6) & 0x3F)).to_byte()
        buf[p + 3] = (0x80 | (cp & 0x3F)).to_byte()
        p = p + 4
        i = i + 2
      } else {
        p = p + encode_wtf8_unit(u, p)
        i = i + 1
      }
    } else {
      // A lone surrogate half (or any other 3-byte unit) — the surrogate
      // spelling keeps it recoverable.
      p = p + encode_wtf8_unit(u, p)
      i = i + 1
    }
  }
  p - at
}
