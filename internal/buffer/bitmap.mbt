///|
/// Apache Arrow compatible validity bitmap.
///
/// Bits are packed into bytes, **1 bit per row, 1 = valid, 0 = null**.
/// Logical slot `i` lives at physical bit `offset + i`: byte
/// `bits[(offset + i) / 8]`, bit position `(offset + i) % 8`, where bit `0`
/// is the least-significant bit of the byte. `offset` is `0` for every
/// bitmap a constructor builds (each packs a tight buffer of exactly
/// `⌈len / 8⌉` bytes, with the trailing bits past `len` kept zero); a
/// zero-copy `slice` instead shares its parent's buffer and advances
/// `offset`, so a view's buffer may be longer than `⌈len / 8⌉` bytes and
/// hold sibling bits outside `[offset, offset + len)`. `Bytes` is
/// immutable, so sharing one buffer across views is safe. `null_count` counts
/// only the `[offset, offset + len)` window (production `Bitmap` carries no
/// `Eq`; logical window equality lives in whitebox tests).
///
/// The convention `1 = valid` matches the Apache Arrow specification (and
/// `arrow-rs`, `pyarrow`); note that some libraries use the opposite
/// convention (`0 = valid`).
#derive(Debug)
pub struct Bitmap {
  priv bits : Bytes
  priv offset : Int32
  priv len : Int32
}

///|
pub extend Bitmap with Debug::{to_repr}

// ── Constructors ──────────────────────────────────────────────────────

///|
/// All `len` slots marked valid. A negative `len` clamps to 0 (an empty
/// bitmap): this is the only place a caller-supplied
/// length becomes a bitmap's `len`, and a negative `len` stored verbatim
/// would desynchronise `len` from the (empty) buffer — `null_count`'s
/// tail-byte read would then index past it and abort, the one failure mode
/// the never-abort rule forbids.
pub fn Bitmap::all_valid(len : Int32) -> Bitmap {
  let len = if len < 0 { 0 } else { len }
  let n = bytes_needed(len)
  let buf = FixedArray::make(n, (0xff : Int32).to_byte())
  mask_tail(buf, len)
  { bits: buffer_to_bytes(buf), offset: 0, len, }
}

///|
/// `Some(_)` ↦ valid, `None` ↦ null. Works for any element type because
/// only the `Some/None` shape is inspected.
pub fn[T] Bitmap::from_options(values : Array[T?]) -> Bitmap {
  pack(values.length(), i => values[i] is Some(_))
}

// ── Inspection ────────────────────────────────────────────────────────

///|
/// `true` when slot `index` is null (bit is 0). Out-of-bounds
/// `raise IndexOutOfBounds`.
pub fn Bitmap::is_null(
  self : Bitmap,
  index : Int32,
) -> Bool raise @types.DataError {
  if index < 0 || index >= self.len {
    raise @types.DataError::IndexOutOfBounds(index)
  }
  !bit_at(self.bits, self.offset + index)
}

///|
/// `true` when slot `index` is valid (bit 1), **total**: an out-of-range
/// `index` yields `false` instead of raising. The single-slot counterpart of
/// `is_null`, for the in-bounds-guaranteed row gathers that read one slot at a
/// time off the source mask rather than materialising the whole `Array[Bool]`
/// — so a per-group gather costs `O(gathered)`, not `O(source)`.
pub fn Bitmap::is_valid_total(self : Bitmap, index : Int32) -> Bool {
  if index < 0 || index >= self.len {
    false
  } else {
    bit_at(self.bits, self.offset + index)
  }
}

///|
/// Number of null (0) bits in the logical range `[offset, offset + len)`.
///
/// Counted a byte at a time wherever the window allows it, at **any** `offset`:
/// the bits ahead of the first byte boundary inside the window are read
/// individually, then every whole byte is popcounted (one `popcount_byte` per 8
/// slots), then the trailing partial byte is masked down to its in-window bits.
/// So the cost is `len / 8` whole-byte reads, at most 7 single-bit reads for the
/// head, and at most one masked byte read for the tail — rather than `len`
/// single-bit reads. And it is a zero-copy `slice` that produces a non-zero
/// `offset`, so the unaligned case is the sliced-column case, which
/// `Series::count` walks once per column.
///
/// Both the head split and the tail mask are essential rather than
/// optimizations: a `slice` view shares its parent's buffer, so the bits outside
/// `[offset, offset + len)` may be live sibling bits, and popcounting a byte
/// that straddles the window edge would count them as valids. (A
/// constructor-built bitmap is tight and offset-0, so its head is empty and the
/// bits past `len` are zero — there the split and the mask are both no-ops.)
pub fn Bitmap::null_count(self : Bitmap) -> Int32 {
  // Population count of one byte (number of 1 bits) via the classic SWAR
  // bit-folding — no lookup table and no backend-specific intrinsic, so it is
  // identical across wasm / wasm-gc / js / native. `b.to_int()` is already in
  // 0..=255, so no masking is needed.
  fn popcount_byte(b : Byte) -> Int32 {
    let mut x = b.to_int()
    x = x - ((x >> 1) & 0x55)
    x = (x & 0x33) + ((x >> 2) & 0x33)
    (x + (x >> 4)) & 0x0f
  }

  let mut valid = 0
  // The head: bits from `offset` up to the next byte boundary — none when the
  // window already starts on one, and never past the window's own end.
  let misalignment = self.offset % 8
  let head = if misalignment == 0 { 0 } else { 8 - misalignment }
  let head_len = if head < self.len { head } else { self.len }
  for i in 0..<head_len {
    if bit_at(self.bits, self.offset + i) {
      valid = valid + 1
    }
  }
  // What is left starts on a byte boundary, so it splits into whole bytes and a
  // partial tail exactly as an offset-0 window does.
  let rest = self.len - head_len
  let first_byte = (self.offset + head_len) / 8
  let full = rest / 8
  for i in 0..<full {
    valid = valid + popcount_byte(self.bits[first_byte + i])
  }
  let tail = rest % 8
  if tail != 0 {
    let mask = (1 << tail) - 1
    valid = valid +
      popcount_byte((self.bits[first_byte + full].to_int() & mask).to_byte())
  }
  self.len - valid
}

///|
/// Materialise the validity mask as a dense `Array[Bool]` (`true = valid`),
/// one entry per logical slot in `[0, len)`.
///
/// This is the total counterpart to `is_null` for the common case of
/// scanning every slot in order. A loop that has already bounded its index
/// to `[0, len)` reads the returned array directly (`mask[i]`, the same
/// trust level as the parallel `data[i]` access) instead of threading a
/// per-element `Result` through every iteration — which would otherwise
/// force either an `unwrap` (a panic path) or an unreachable `Err` arm.
pub fn Bitmap::to_bools(self : Bitmap) -> Array[Bool] {
  Array::makei(self.len, i => bit_at(self.bits, self.offset + i))
}

// ── Transforms ────────────────────────────────────────────────────────

///|
/// Total zero-copy view of `[start, start + length)` — the validity half of
/// `BuiltinColumn::slice_unchecked`, whose caller saturates the window
/// before reaching it. It just shares the buffer and advances `offset`, so
/// the caller must keep `0 <= start` and `start + length <= len`; that one
/// caller guarantees it.
pub fn Bitmap::slice_view(
  self : Bitmap,
  start : Int32,
  length : Int32,
) -> Bitmap {
  { bits: self.bits, offset: self.offset + start, len: length, }
}

///|
/// Total gather core: a new bitmap whose i-th bit is
/// `self[indices[i]]`, **without** bounds-checking the indices — the gather
/// counterpart of `slice_view`. Its one caller is `BuiltinColumn::take`, whose
/// `validate_gather_indices` has already checked the same indices against the
/// same length, so a gather is bounds-checked
/// exactly once. An out-of-range index reads as `false` via `is_valid_total`
/// rather than aborting, so a caller that breaks the in-bounds contract still
/// cannot panic.
pub fn Bitmap::take_view(self : Bitmap, indices : ArrayView[Int32]) -> Bitmap {
  pack(indices.length(), i => self.is_valid_total(indices[i]))
}

// ── Internal helpers ──────────────────────────────────────────────────

///|
/// Build a bitmap of `len` slots whose `i`-th bit is `1` (valid) exactly
/// when `valid(i)` is true. This is the closure-parameterised core shared by
/// every constructor and transform that packs per-slot validity into a fresh
/// byte buffer — `from_options`, and the `take_view` behind
/// `BuiltinColumn::take`; each caller
/// supplies only its own `valid` predicate. The result is tight (`offset =
/// 0`, buffer exactly `⌈len / 8⌉` bytes). `valid` runs once per slot in
/// `[0, len)`, so the caller must keep every index it reads (e.g.
/// `offset + indices[i]`, `offset + i`) within bounds.
fn pack(len : Int32, valid : (Int32) -> Bool) -> Bitmap {
  let buf = FixedArray::make(bytes_needed(len), Byte::default())
  for i in 0..<len {
    if valid(i) {
      // `i < len` keeps both indices inside the `bytes_needed(len)`-sized
      // buffer, the same contract `bit_at` relies on for its reads.
      let byte_idx = i / 8
      let bit_idx = i % 8
      buf[byte_idx] = (buf[byte_idx].to_int() | (1 << bit_idx)).to_byte()
    }
  }
  { bits: buffer_to_bytes(buf), offset: 0, len, }
}

///|
/// `⌈len / 8⌉`, clamped to 0 for non-positive `len`. Computed without a
/// `len + 7` term so it never overflows `Int`, even for a `len` near
/// `Int::MAX` (the result stays total — `all_valid` and `pack` pass it to
/// `FixedArray::make`, which aborts on a negative size).
fn bytes_needed(len : Int32) -> Int32 {
  if len <= 0 {
    0
  } else {
    len / 8 + (if len % 8 == 0 { 0 } else { 1 })
  }
}

///|
fn buffer_to_bytes(buf : FixedArray[Byte]) -> Bytes {
  Bytes::from_array(Array::from_fixed_array(buf))
}

///|
/// Read bit `i` from `bytes`. Assumes `0 <= i < bytes.length() * 8`.
fn bit_at(bytes : Bytes, i : Int32) -> Bool {
  let byte_idx = i / 8
  let bit_idx = i % 8
  ((bytes[byte_idx].to_int() >> bit_idx) & 1) == 1
}

///|
/// Clear trailing bits past `len` in the final byte. No-op when `len` is
/// a multiple of 8 or zero. Used by `all_valid` so the popcount/null_count
/// remains correct over the full byte buffer.
fn mask_tail(buf : FixedArray[Byte], len : Int32) -> Unit {
  if len <= 0 {
    return
  }
  let tail = len % 8
  if tail == 0 {
    return
  }
  // The final byte holds bits in `[8 * (len / 8), len)`; with `tail != 0` here
  // that byte sits at index `len / 8`, equal to the old `(len + 7) / 8 - 1` but
  // without its `len + 7` Int overflow on a near-`Int::MAX` `len` (the same
  // overflow `bytes_needed` is documented to avoid).
  let last = len / 8
  let mask = (1 << tail) - 1
  buf[last] = (buf[last].to_int() & mask).to_byte()
}
