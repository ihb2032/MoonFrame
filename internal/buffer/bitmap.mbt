///|
/// Apache Arrow compatible validity bitmap.
///
/// Bits are packed one bit per row, **1 = valid, 0 = null**, in Arrow's
/// little-endian bit order: logical slot `i` lives at bit `offset + i`,
/// counted from the least-significant bit of the backing words. Constructors
/// build a tight, offset-0 array with the bits past `len` zero; a zero-copy
/// `slice_view` shares the array and advances `offset`, so a view's array may
/// hold sibling bits outside its window and `null_count` counts only the
/// `[offset, offset + len)` window (production `Bitmap` carries no `Eq`;
/// logical window equality lives in whitebox tests).
///
/// The backing words are 64-bit (`UInt64`) on every backend except `js`,
/// which uses 32-bit (`UInt32`) words so bit operations stay out of
/// `BigInt`. An all-valid bitmap carries an `all_valid` flag and no array at
/// all — the common case of a column with no nulls allocates no words, and
/// `null_count` / slot reads answer in `O(1)`. Every constructor allocates a
/// sentinel zero word past the last logical word so a shifted read across a
/// word boundary stays in bounds.
///
/// The convention `1 = valid` matches the Apache Arrow specification (and
/// `arrow-rs`, `pyarrow`); note that some libraries use the opposite
/// convention (`0 = valid`).
#derive(Debug)
pub struct Bitmap {
  priv words : FixedArray[Word]
  priv offset : Int32
  priv len : Int32
  priv all_valid : Bool
}

///|
pub extend Bitmap with Debug::{to_repr}

// ── Constructors ──────────────────────────────────────────────────────

///|
/// All `len` slots marked valid. A negative `len` clamps to 0 (an empty
/// bitmap). The result carries the `all_valid` flag and no backing word array
/// (the empty shared array), so an all-valid mask allocates nothing and its
/// `null_count`, slot reads, and slices stay allocation-free; the first
/// transform that needs concrete bits materializes words.
pub fn Bitmap::all_valid(len : Int32) -> Bitmap {
  let len = if len < 0 { 0 } else { len }
  { words: empty_words, offset: 0, len, all_valid: true, }
}

///|
/// `Some(_)` ↦ valid, `None` ↦ null. Works for any element type because
/// only the `Some/None` shape is inspected. Packs word by word without a
/// per-slot closure; an all-`Some` input collapses to the allocation-free
/// `all_valid` marker.
pub fn[T] Bitmap::from_options(values : Array[T?]) -> Bitmap {
  let n = values.length()
  let nwords = words_needed(n)
  let words = new_words(n)
  let mut all_present = true
  for w in 0..<nwords {
    let base = w * WORD_BITS
    let upto = if n - base < WORD_BITS { n - base } else { WORD_BITS }
    let mut acc = WORD_ZERO
    for b in 0..<upto {
      if values.unsafe_get(base + b) is Some(_) {
        acc = acc | (WORD_ONE << b)
      } else {
        all_present = false
      }
    }
    words.unsafe_set(w, acc)
  }
  if all_present {
    Bitmap::all_valid(n)
  } else {
    { words, offset: 0, len: n, all_valid: false, }
  }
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
  if self.all_valid {
    false
  } else {
    let pos = self.offset + index
    let word = self.words.unsafe_get(pos / WORD_BITS)
    !(((word >> (pos % WORD_BITS)) & WORD_ONE) != WORD_ZERO)
  }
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
  } else if self.all_valid {
    true
  } else {
    let pos = self.offset + index
    let word = self.words.unsafe_get(pos / WORD_BITS)
    ((word >> (pos % WORD_BITS)) & WORD_ONE) != WORD_ZERO
  }
}

///|
/// Number of valid (1) bits in the logical range `[offset, offset + len)`.
///
/// Counted a word at a time: at most one masked head word, then whole words
/// (scalar word popcount, or a pair of `V128` words on `wasm`/`native`),
/// then one masked tail word. The head split and the tail mask are essential
/// rather than optimizations: a `slice` view shares its parent's array, so
/// bits outside `[offset, offset + len)` may be live sibling bits and a word
/// that straddles the window edge would count them. An all-valid bitmap
/// answers `len` without touching any word.
pub fn Bitmap::count_ones(self : Bitmap) -> Int32 {
  if self.all_valid {
    return self.len
  }
  if self.len <= 0 {
    return 0
  }
  let mut valid = 0
  let misalignment = self.offset % WORD_BITS
  let head = if misalignment == 0 { 0 } else { WORD_BITS - misalignment }
  let head_len = if head < self.len { head } else { self.len }
  if head_len > 0 {
    let head_word = self.words.unsafe_get(self.offset / WORD_BITS) >>
      misalignment
    valid = valid + (head_word & low_mask(head_len)).popcnt()
  }
  let rest = self.len - head_len
  if rest > 0 {
    let first_word = (self.offset + head_len) / WORD_BITS
    let full = rest / WORD_BITS
    if full > 0 {
      valid = valid + words_popcount_sum(self.words, first_word, full)
    }
    let tail = rest % WORD_BITS
    if tail != 0 {
      let tail_word = self.words.unsafe_get(first_word + full) & low_mask(tail)
      valid = valid + tail_word.popcnt()
    }
  }
  valid
}

///|
/// Number of null (0) bits in the logical range `[offset, offset + len)` —
/// `len` minus `count_ones`, so a word-packed bitmap answers `0` in `O(1)`
/// when it carries the `all_valid` fast flag.
pub fn Bitmap::null_count(self : Bitmap) -> Int32 {
  self.len - self.count_ones()
}

///|
/// Whether every slot in the logical window is valid (no null bits). An
/// all-valid bitmap answers from its marker in `O(1)` without touching any
/// word array; a concrete bitmap falls back to `null_count() == 0`, which is
/// allocation-free.
pub fn Bitmap::is_all_valid(self : Bitmap) -> Bool {
  if self.all_valid {
    true
  } else {
    self.null_count() == 0
  }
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
  let out : Array[Bool] = Array::make(self.len, false)
  if self.all_valid {
    for i in 0..<self.len {
      out.unsafe_set(i, true)
    }
    return out
  }
  let nwords = words_needed(self.len)
  for k in 0..<nwords {
    let base = k * WORD_BITS
    let word = word_at_bit(self.words, self.offset + base)
    let upto = if self.len - base < WORD_BITS {
      self.len - base
    } else {
      WORD_BITS
    }
    for b in 0..<upto {
      if ((word >> b) & WORD_ONE) != WORD_ZERO {
        out.unsafe_set(base + b, true)
      }
    }
  }
  out
}

///|
/// Visit every valid (1) slot's logical index in ascending order. Whole zero
/// words are skipped, an all-ones word emits its consecutive run directly,
/// and a partial word walks its set bits with `ctz` — so the cost follows
/// the number of valid slots plus one step per word, not `len` slot probes.
/// An all-valid bitmap visits `0 ..< len` without reading any word.
pub fn Bitmap::for_each_set_bit(self : Bitmap, visit : (Int32) -> Unit) -> Unit {
  if self.all_valid {
    for i in 0..<self.len {
      visit(i)
    }
    return
  }
  let nwords = words_needed(self.len)
  let all_ones = word_all_ones()
  for k in 0..<nwords {
    let base = k * WORD_BITS
    let rem = self.len - base
    let mut word = word_at_bit(self.words, self.offset + base)
    if rem < WORD_BITS {
      word = word & low_mask(rem)
    }
    if word == WORD_ZERO {
      continue
    }
    if word == all_ones {
      for b in 0..<WORD_BITS {
        visit(base + b)
      }
    } else {
      while word != WORD_ZERO {
        visit(base + word.ctz())
        word = word & (word - WORD_ONE)
      }
    }
  }
}

///|
/// Write the logical indices of valid (1) slots into `dst`, ascending, and
/// return how many were written. Fills at most `dst.length()` entries and
/// stops when it is full, so a caller preallocating `count_ones()` slots
/// gets exactly the set bits with no per-row closure. Zero words are skipped,
/// all-ones words emit a consecutive run, sparse words walk `ctz`, and a
/// mid/dense word uses the branchless overwrite-and-advance loop (falling
/// back to `ctz` when the remaining capacity cannot cover the word's highest
/// bit, since that loop writes one provisional slot per bit position).
pub fn Bitmap::selected_indices_into(
  self : Bitmap,
  dst : Array[Int32],
) -> Int32 {
  let cap = dst.length()
  if self.all_valid {
    let n = if self.len < cap { self.len } else { cap }
    for i in 0..<n {
      dst.unsafe_set(i, i)
    }
    return n
  }
  let mut pos = 0
  let nwords = words_needed(self.len)
  let all_ones = word_all_ones()
  for k in 0..<nwords {
    if pos >= cap {
      break
    }
    let base = k * WORD_BITS
    let rem = self.len - base
    let mut word = word_at_bit(self.words, self.offset + base)
    if rem < WORD_BITS {
      word = word & low_mask(rem)
    }
    if word == WORD_ZERO {
      continue
    }
    if word == all_ones {
      let room = cap - pos
      let take = if WORD_BITS < room { WORD_BITS } else { room }
      for b in 0..<take {
        dst.unsafe_set(pos + b, base + b)
      }
      pos = pos + take
    } else if word.popcnt() * 8 < WORD_BITS {
      let mut bits = word
      while bits != WORD_ZERO {
        if pos >= cap {
          return pos
        }
        dst.unsafe_set(pos, base + bits.ctz())
        pos = pos + 1
        bits = bits & (bits - WORD_ONE)
      }
    } else {
      let highest = WORD_BITS - word.clz()
      if highest <= cap - pos {
        for b in 0..<highest {
          dst.unsafe_set(pos, base + b)
          pos = pos + word_bit(word, b)
        }
      } else {
        let mut bits = word
        while bits != WORD_ZERO {
          if pos >= cap {
            return pos
          }
          dst.unsafe_set(pos, base + bits.ctz())
          pos = pos + 1
          bits = bits & (bits - WORD_ONE)
        }
      }
    }
  }
  pos
}

// ── Transforms ────────────────────────────────────────────────────────

///|
/// Total zero-copy view of `[start, start + length)` — the validity half of
/// `BuiltinColumn::slice_unchecked`, whose caller saturates the window
/// before reaching it. It shares the word array and advances `offset`, so
/// the caller must keep `0 <= start` and `start + length <= len`; that one
/// caller guarantees it. A slice of an all-valid bitmap stays allocation-free
/// all-valid.
pub fn Bitmap::slice_view(
  self : Bitmap,
  start : Int32,
  length : Int32,
) -> Bitmap {
  if self.all_valid {
    { words: empty_words, offset: 0, len: length, all_valid: true, }
  } else {
    {
      words: self.words,
      offset: self.offset + start,
      len: length,
      all_valid: false,
    }
  }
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
  let n = indices.length()
  let builder = BitmapBuilder::new(n)
  if self.all_valid {
    for i in 0..<n {
      let idx = indices[i]
      builder.push(idx >= 0 && idx < self.len)
    }
  } else {
    for i in 0..<n {
      builder.push(self.is_valid_total(indices[i]))
    }
  }
  builder.finish()
}

///|
/// Bitwise conjunction of two equal-length masks: slot `i` is valid exactly
/// when slot `i` is valid in both. `raise LengthMismatch` when the lengths
/// differ. A side that is entirely valid is the identity, so it is returned
/// (or the other side) without materialising a new mask; concrete masks run
/// word-by-word (paired `V128` words on `wasm`/`native`, scalar words
/// elsewhere) at offset 0 and through a shifted word splice at a non-zero
/// view offset.
pub fn Bitmap::and_with(
  self : Bitmap,
  other : Bitmap,
) -> Bitmap raise @types.DataError {
  check_same_len(self, other)
  if self.all_valid {
    return other
  }
  if other.all_valid {
    return self
  }
  combine(self, other, BitCombine::And)
}

///|
/// Bitwise disjunction of two equal-length masks: slot `i` is valid exactly
/// when slot `i` is valid in either. `raise LengthMismatch` when the lengths
/// differ. Either side entirely valid makes the result entirely valid with
/// no word array; concrete masks run word-by-word at offset 0 or through the
/// shifted splice otherwise.
pub fn Bitmap::or(
  self : Bitmap,
  other : Bitmap,
) -> Bitmap raise @types.DataError {
  check_same_len(self, other)
  if self.all_valid || other.all_valid {
    return Bitmap::all_valid(self.len)
  }
  combine(self, other, BitCombine::Or)
}

///|
/// Bitwise difference of two equal-length masks: slot `i` is valid exactly
/// when slot `i` is valid in `self` and not in `other`. `raise LengthMismatch`
/// when the lengths differ. An entirely valid `other` leaves no slot valid; an
/// entirely valid `self` is the complement of `other`.
pub fn Bitmap::and_not(
  self : Bitmap,
  other : Bitmap,
) -> Bitmap raise @types.DataError {
  check_same_len(self, other)
  if other.all_valid {
    return zero_bitmap(self.len)
  }
  if self.all_valid {
    return other.not()
  }
  combine(self, other, BitCombine::AndNot)
}

///|
/// Complement of a mask: slot `i` is valid exactly when slot `i` is invalid,
/// over the same length. The result is a concrete offset-0 mask with bits
/// past `len` cleared (a mask's padding bits are never live).
pub fn Bitmap::not(self : Bitmap) -> Bitmap {
  let words = new_words(self.len)
  if !self.all_valid {
    let nwords = words_needed(self.len)
    if self.offset == 0 {
      words_not_into(words, self.words, nwords)
    } else {
      for k in 0..<nwords {
        let word = word_at_bit(self.words, self.offset + k * WORD_BITS)
        words.unsafe_set(k, word.lnot())
      }
    }
    mask_last_word(words, self.len)
  }
  { words, offset: 0, len: self.len, all_valid: false, }
}

// ── Word helpers ──────────────────────────────────────────────────────

///|
/// Shared empty word array backing every `all_valid` mask — never read or
/// written, it only satisfies the field so an all-valid bitmap allocates no
/// array per column.
let empty_words : FixedArray[Word] = FixedArray::make(0, 0)

///|
/// Lazy packed-word validity builder: each `push` appends one bit up to the
/// capacity `len`; pushes past capacity are ignored. The backing words are
/// allocated only when the first null bit arrives, so a run of valid pushes
/// (`len` of them) finishes as the allocation-free `Bitmap::all_valid`
/// marker; before that first null the prefix is materialised as ones word by
/// word. `finish` returns a bitmap of length `len`; slots never pushed stay
/// null.
pub struct BitmapBuilder {
  priv len : Int32
  priv mut words : FixedArray[Word]
  priv mut at : Int32
  priv mut all_valid : Bool
}

///|
/// A builder for `len` bits, initially all-valid with no backing words
/// allocated (a negative `len` clamps to 0).
pub fn BitmapBuilder::new(len : Int32) -> BitmapBuilder {
  let n = if len < 0 { 0 } else { len }
  { len: n, words: empty_words, at: 0, all_valid: true, }
}

///|
/// Append one validity bit. Pushes past `len` are ignored; the first `false`
/// allocates the backing words and fills the valid prefix already pushed.
pub fn BitmapBuilder::push(self : BitmapBuilder, valid : Bool) -> Unit {
  if self.at >= self.len {
    return
  }
  if !valid && self.all_valid {
    self.all_valid = false
    self.words = self.materialize_prefix()
  }
  if valid && !self.all_valid {
    let pos = self.at
    let wi = pos / WORD_BITS
    let bit = pos % WORD_BITS
    self.words.unsafe_set(wi, self.words.unsafe_get(wi) | (WORD_ONE << bit))
  }
  self.at = self.at + 1
}

///|
/// Finish the bitmap of length `len`. When every pushed bit was valid and all
/// `len` slots were pushed, the result is the allocation-free all-valid
/// marker; otherwise a concrete word array with unpushed slots null.
pub fn BitmapBuilder::finish(self : BitmapBuilder) -> Bitmap {
  if self.all_valid {
    if self.at == self.len {
      Bitmap::all_valid(self.len)
    } else {
      {
        words: self.materialize_prefix(),
        offset: 0,
        len: self.len,
        all_valid: false,
      }
    }
  } else {
    { words: self.words, offset: 0, len: self.len, all_valid: false, }
  }
}

///|
/// Allocate the word array for a concrete mask and fill the valid prefix
/// `[0, at)` with ones.
fn BitmapBuilder::materialize_prefix(self : BitmapBuilder) -> FixedArray[Word] {
  let words = new_words(self.len)
  let full = self.at / WORD_BITS
  let rem = self.at % WORD_BITS
  for w in 0..<full {
    words.unsafe_set(w, word_all_ones())
  }
  if rem != 0 {
    words.unsafe_set(full, low_mask(rem))
  }
  words
}

///|
/// Which bitwise word operation `combine` applies.
priv enum BitCombine {
  And
  Or
  AndNot
}

///|
fn check_same_len(self : Bitmap, other : Bitmap) -> Unit raise @types.DataError {
  if self.len != other.len {
    raise @types.DataError::LengthMismatch(self.len, other.len)
  }
}

///|
/// A concrete all-zero mask of `len` slots — the result of a difference
/// against an all-valid `other`.
fn zero_bitmap(len : Int32) -> Bitmap {
  { words: new_words(len), offset: 0, len, all_valid: false, }
}

///|
/// Build the concrete result of a two-mask bitwise operation. Both operands
/// are concrete (offset-0 operands take the word/V128 batch hooks; a sliced
/// operand is read through the shifted `word_at_bit` splice), and the tail
/// word is masked to `len` so padding bits stay zero.
fn combine(self : Bitmap, other : Bitmap, op : BitCombine) -> Bitmap {
  let len = self.len
  let words = new_words(len)
  let nwords = words_needed(len)
  if self.offset == 0 && other.offset == 0 {
    match op {
      BitCombine::And => words_and_into(words, self.words, other.words, nwords)
      BitCombine::Or => words_or_into(words, self.words, other.words, nwords)
      BitCombine::AndNot =>
        words_andnot_into(words, self.words, other.words, nwords)
    }
  } else {
    for k in 0..<nwords {
      let a = word_at_bit(self.words, self.offset + k * WORD_BITS)
      let b = word_at_bit(other.words, other.offset + k * WORD_BITS)
      let out = match op {
        BitCombine::And => a & b
        BitCombine::Or => a | b
        BitCombine::AndNot => a & b.lnot()
      }
      words.unsafe_set(k, out)
    }
  }
  mask_last_word(words, len)
  { words, offset: 0, len, all_valid: false, }
}

///|
/// Fresh word storage for `len` logical bits plus one sentinel zero word
/// (kept at `words[words_needed(len)]`) so a shifted word read at the end of
/// the window never indexes past the array.
fn new_words(len : Int32) -> FixedArray[Word] {
  FixedArray::make(words_needed(len) + 1, WORD_ZERO)
}

///|
/// Read the `WORD_BITS`-wide window whose logical bit 0 is `bit_start`, by
/// splicing two adjacent words; the sentinel word makes the second read safe.
fn word_at_bit(words : FixedArray[Word], bit_start : Int32) -> Word {
  let (wi, shift) = bit_position(bit_start)
  if shift == 0 {
    words.unsafe_get(wi)
  } else {
    (words.unsafe_get(wi) >> shift) |
    (words.unsafe_get(wi + 1) << (WORD_BITS - shift))
  }
}

///|
/// Clear the bits past `len` in the last logical word. A no-op when `len` is
/// a multiple of `WORD_BITS` or zero.
fn mask_last_word(words : FixedArray[Word], len : Int32) -> Unit {
  let tail = len % WORD_BITS
  if tail != 0 {
    let last = len / WORD_BITS
    words.unsafe_set(last, words.unsafe_get(last) & low_mask(tail))
  }
}

///|
fn word_all_ones() -> Word {
  WORD_ZERO.lnot()
}

///|
/// Population count over `count` whole words starting at `start`, one scalar
/// word popcount per word (the single word intrinsic is faster than a vector
/// reduction on every target).
fn words_popcount_sum(
  words : FixedArray[Word],
  start : Int32,
  count : Int32,
) -> Int32 {
  let mut total = 0
  for i in 0..<count {
    total = total + words.unsafe_get(start + i).popcnt()
  }
  total
}
