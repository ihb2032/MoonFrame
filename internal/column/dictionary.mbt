///|
/// A dictionary-encoded (`LowCardinality`) column: every valid slot is an
/// `Int32` code into a shared all-valid value set, plus one validity bitmap.
/// The representation keeps repeated values — typically short status / region
/// strings — unexpanded: a filter, grouping key or Parquet dictionary page
/// carries codes plus one small dictionary instead of `n` copied values.
///
/// The backend is transparent to callers: `data()` expands codes into a dense
/// canonical buffer and `validity()` returns the stored mask on demand, so
/// every unspecialised kernel and row gather keeps working unchanged while
/// `slice` / `take` reorder codes only (no value bytes copied). The value set
/// is a flat `BuiltinColumn`; null cells hold code `0` in the buffer and are
/// marked by the validity bitmap.
#derive(Debug)
pub struct DictionaryColumn {
  priv dtype : @types.DataType
  priv physical : DictionaryPhysical
  priv dictionary : BuiltinColumn
  priv codes : ArrayView[Int32]
  priv validity : @buffer.Bitmap
}

///|
pub extend DictionaryColumn with Debug::{to_repr}

///|
/// The five flat physical kinds a dictionary value set can hold.
#derive(Debug)
priv enum DictionaryPhysical {
  I64
  F64
  Bool
  Utf8
  Dec
}

///|
/// Single-pass builder for a dictionary column: the value set is fixed at
/// construction and the caller pushes `(code, valid)` pairs in row order.
/// Null slots store code `0`; codes are range-checked at push time and the
/// finished string expansion is checked against the string payload bound, so
/// `DictionaryColumn::data()` stays total.
pub struct DictionaryBuilder {
  priv dtype : @types.DataType
  priv physical : DictionaryPhysical
  priv dictionary : BuiltinColumn
  priv codes : Array[Int32]
  priv validity : @buffer.BitmapBuilder
  priv mut at : Int32
}

///|
/// The flat physical kind a dtype maps to, or `None` for a nested / valueless dtype.
fn dictionary_physical(dtype : @types.DataType) -> DictionaryPhysical? {
  match dtype.physical() {
    Some(@types.PhysicalType::I64) => Some(DictionaryPhysical::I64)
    Some(@types.PhysicalType::F64) => Some(DictionaryPhysical::F64)
    Some(@types.PhysicalType::Bool) => Some(DictionaryPhysical::Bool)
    Some(@types.PhysicalType::Utf8) => Some(DictionaryPhysical::Utf8)
    Some(@types.PhysicalType::Dec) => Some(DictionaryPhysical::Dec)
    None => None
  }
}

///|

///|
/// Start a dictionary column of `len` slots over `dictionary` (an all-valid
/// flat value set). Raises `Unsupported` when the value set is nullable or
/// not flat; a negative length clamps to zero.
pub fn DictionaryBuilder::new(
  dictionary : BuiltinColumn,
  len : Int32,
) -> DictionaryBuilder raise @types.DataError {
  let dtype = dictionary.dtype()
  let physical = match dictionary_physical(dtype) {
    Some(p) => p
    None =>
      raise @types.DataError::Unsupported(
        "a dictionary column needs a flat value set",
      )
  }
  if dictionary.null_count() != 0 {
    raise @types.DataError::Unsupported(
      "a dictionary column needs an all-valid value set",
    )
  }
  let n = if len < 0 { 0 } else { len }
  {
    dtype,
    physical,
    dictionary,
    codes: Array::make(n, 0),
    validity: @buffer.BitmapBuilder::new(n),
    at: 0,
  }
}

///|
/// Append one slot: a valid slot must name an in-range dictionary entry; a
/// null slot records code `0` and clears its validity bit. Pushing past the
/// column length `raise InvalidOperation`.
pub fn DictionaryBuilder::push(
  self : DictionaryBuilder,
  code : Int32,
  valid : Bool,
) -> Unit raise @types.DataError {
  if self.at >= self.codes.length() {
    raise @types.DataError::InvalidOperation(
      "a dictionary builder push goes past its length",
    )
  }
  if valid {
    if code < 0 || code >= self.dictionary.len() {
      raise @types.DataError::IndexOutOfBounds(code)
    }
    self.codes.unsafe_set(self.at, code)
    self.validity.push(true)
  } else {
    self.validity.push(false)
  }
  self.at = self.at + 1
}

///|
/// The cells pushed so far as a dense `Scalar?` array; unpushed trailing
/// slots are `None`. Used when a Parquet chunk mixes dictionary and PLAIN
/// data pages and falls back to the dense rebuild for the whole chunk.
pub fn DictionaryBuilder::to_cells(
  self : DictionaryBuilder,
) -> Array[@types.Scalar?] {
  let n = self.codes.length()
  let validity = self.validity.finish()
  let out : Array[@types.Scalar?] = Array::make(n, None)
  for i in 0..<self.at {
    if validity.is_valid_total(i) {
      out.unsafe_set(
        i,
        Some(
          scalar_of(
            self.dtype,
            self.dictionary.data(),
            self.codes.unsafe_get(i),
          ),
        ),
      )
    }
  }
  out
}

///|
/// Finish the column. Refuses a short build (fewer pushes than the declared
/// length) and a dictionary whose dense string expansion would pass the
/// string layout's payload bound.
pub fn DictionaryBuilder::finish(
  self : DictionaryBuilder,
) -> DictionaryColumn raise @types.DataError {
  let n = self.codes.length()
  if self.at != n {
    raise @types.DataError::InvalidOperation(
      "a dictionary builder finished before filling its \{n} slots",
    )
  }
  let validity = self.validity.finish()
  if self.physical is DictionaryPhysical::Utf8 {
    let dict = dictionary_utf8(self.dictionary)
    let mut payload : Int64 = 0L
    for i in 0..<n {
      if validity.is_valid_total(i) {
        payload = payload +
          dict.payload_bytes(self.codes.unsafe_get(i)).to_int64()
      }
    }
    let limit = @buffer.StringViewArray::payload_limit()
    if payload > limit {
      raise @types.DataError::InvalidOperation(
        "dictionary expansion would build a string column of \{payload} payload bytes, past the \{limit} an Int32-offset column can index",
      )
    }
  }
  {
    dtype: self.dtype,
    physical: self.physical,
    dictionary: self.dictionary,
    codes: self.codes.exact_view(),
    validity,
  }
}

// ── Type-erased dictionary buffer readers ─────────────────────────────

///|
#coverage.skip
/// The `I64` cells of a dictionary value set; callers gate the dtype, so the
/// empty fallback only completes the match.
fn dictionary_i64(d : BuiltinColumn) -> ArrayView[Int64] {
  match d.data() {
    ColumnData::I64(a) => a
    ColumnData::F64(_)
    | ColumnData::Bool(_)
    | ColumnData::Utf8(_)
    | ColumnData::Dec(_)
    | ColumnData::List(_)
    | ColumnData::Struct(_) => {
      let empty : Array[Int64] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// The `F64` cells of a dictionary value set (callers gate the dtype).
fn dictionary_f64(d : BuiltinColumn) -> ArrayView[Double] {
  match d.data() {
    ColumnData::F64(a) => a
    ColumnData::I64(_)
    | ColumnData::Bool(_)
    | ColumnData::Utf8(_)
    | ColumnData::Dec(_)
    | ColumnData::List(_)
    | ColumnData::Struct(_) => {
      let empty : Array[Double] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// The `Bool` cells of a dictionary value set (callers gate the dtype).
fn dictionary_bool(d : BuiltinColumn) -> ArrayView[Bool] {
  match d.data() {
    ColumnData::Bool(a) => a
    ColumnData::I64(_)
    | ColumnData::F64(_)
    | ColumnData::Utf8(_)
    | ColumnData::Dec(_)
    | ColumnData::List(_)
    | ColumnData::Struct(_) => {
      let empty : Array[Bool] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// The string cells of a dictionary value set (callers gate the dtype).
fn dictionary_utf8(d : BuiltinColumn) -> @buffer.StringViewArray {
  match d.data() {
    ColumnData::Utf8(a) => a
    ColumnData::I64(_)
    | ColumnData::F64(_)
    | ColumnData::Bool(_)
    | ColumnData::Dec(_)
    | ColumnData::List(_)
    | ColumnData::Struct(_) => @buffer.StringViewArray::empty()
  }
}

///|
#coverage.skip
/// The `Dec128` cells of a dictionary value set (callers gate the dtype).
fn dictionary_dec(d : BuiltinColumn) -> ArrayView[@types.Dec128] {
  match d.data() {
    ColumnData::Dec(a) => a
    ColumnData::I64(_)
    | ColumnData::F64(_)
    | ColumnData::Bool(_)
    | ColumnData::Utf8(_)
    | ColumnData::List(_)
    | ColumnData::Struct(_) => {
      let empty : Array[@types.Dec128] = []
      empty.exact_view()
    }
  }
}

///|
#coverage.skip
/// Expand the dictionary string cells through `indices` (`-1` for a null
/// cell). The constructor already proved the expansion fits the payload
/// bound, so `take_view` cannot refuse; the empty fallback closes the
/// `Result`.
fn dense_dictionary_utf8(
  dict : @buffer.StringViewArray,
  picks : FixedArray[Int32],
) -> @buffer.StringViewArray {
  let built : Result[@buffer.StringViewArray, @types.DataError] = Ok(
    dict.take_view(picks.exact_view()),
  ) catch {
    e => Err(e)
  }
  match built {
    Ok(v) => v
    Err(_) => @buffer.StringViewArray::empty()
  }
}

// ── Column accessors ──────────────────────────────────────────────────

///|
fn DictionaryColumn::dtype(self : DictionaryColumn) -> @types.DataType {
  self.dtype
}

///|
/// The per-row `Int32` codes, in row order (a read-only shared view). A
/// null slot's code is `0` and is masked by the validity bitmap; valid
/// codes index `dictionary_data()`.
pub fn DictionaryColumn::codes(self : DictionaryColumn) -> ArrayView[Int32] {
  self.codes
}

///|
/// Number of entries in the shared value set.
pub fn DictionaryColumn::dictionary_len(self : DictionaryColumn) -> Int32 {
  self.dictionary.len()
}

///|
/// The shared all-valid value set as a typed `ColumnData` buffer — the
/// small buffer codes index (never the per-row expansion `data()` returns).
pub fn DictionaryColumn::dictionary_data(self : DictionaryColumn) -> ColumnData {
  self.dictionary.data()
}

///|
fn DictionaryColumn::len(self : DictionaryColumn) -> Int32 {
  self.codes.length()
}

///|
fn DictionaryColumn::is_empty(self : DictionaryColumn) -> Bool {
  self.codes.length() == 0
}

///|
fn DictionaryColumn::null_count(self : DictionaryColumn) -> Int32 {
  self.validity.null_count()
}

///|
fn DictionaryColumn::validity(self : DictionaryColumn) -> @buffer.Bitmap {
  self.validity
}

///|
fn DictionaryColumn::is_valid_total(
  self : DictionaryColumn,
  index : Int32,
) -> Bool {
  self.validity.is_valid_total(index)
}

///|
fn DictionaryColumn::scalar_at(
  self : DictionaryColumn,
  index : Int32,
) -> @types.Scalar {
  scalar_of(self.dtype, self.dictionary.data(), self.codes.unsafe_get(index))
}

///|
fn DictionaryColumn::is_null(
  self : DictionaryColumn,
  index : Int32,
) -> Bool raise @types.DataError {
  if index < 0 || index >= self.len() {
    raise @types.DataError::IndexOutOfBounds(index)
  }
  !self.validity.is_valid_total(index)
}

///|
fn DictionaryColumn::get(
  self : DictionaryColumn,
  index : Int32,
) -> @types.Scalar raise @types.DataError {
  if index < 0 || index >= self.len() {
    raise @types.DataError::IndexOutOfBounds(index)
  }
  if self.validity.is_valid_total(index) {
    self.scalar_at(index)
  } else {
    @types.Scalar::Null
  }
}

///|
/// Dense materialisation: expand codes into a fresh canonical buffer,
/// canonical placeholders included at every null slot. String expansion
/// copies the dictionary views into a dense `StringViewArray` once; the
/// constructor's payload check keeps this total.
fn DictionaryColumn::data(self : DictionaryColumn) -> ColumnData {
  let n = self.codes.length()
  match self.physical {
    DictionaryPhysical::I64 => {
      let dict = dictionary_i64(self.dictionary)
      let out = Array::make(n, 0L)
      for i in 0..<n {
        if self.validity.is_valid_total(i) {
          out.unsafe_set(i, dict.unsafe_get(self.codes.unsafe_get(i)))
        }
      }
      ColumnData::I64(out.exact_view())
    }
    DictionaryPhysical::F64 => {
      let dict = dictionary_f64(self.dictionary)
      let out = Array::make(n, 0.0)
      for i in 0..<n {
        if self.validity.is_valid_total(i) {
          out.unsafe_set(i, dict.unsafe_get(self.codes.unsafe_get(i)))
        }
      }
      ColumnData::F64(out.exact_view())
    }
    DictionaryPhysical::Bool => {
      let dict = dictionary_bool(self.dictionary)
      let out = Array::make(n, false)
      for i in 0..<n {
        if self.validity.is_valid_total(i) {
          out.unsafe_set(i, dict.unsafe_get(self.codes.unsafe_get(i)))
        }
      }
      ColumnData::Bool(out.exact_view())
    }
    DictionaryPhysical::Utf8 => {
      let dict = dictionary_utf8(self.dictionary)
      let picks : FixedArray[Int32] = FixedArray::make(n, -1)
      for i in 0..<n {
        if self.validity.is_valid_total(i) {
          picks.unsafe_set(i, self.codes.unsafe_get(i))
        }
      }
      ColumnData::Utf8(dense_dictionary_utf8(dict, picks))
    }
    DictionaryPhysical::Dec => {
      let dict = dictionary_dec(self.dictionary)
      let out = Array::make(n, @types.Dec128::nan())
      for i in 0..<n {
        if self.validity.is_valid_total(i) {
          out.unsafe_set(i, dict.unsafe_get(self.codes.unsafe_get(i)))
        }
      }
      ColumnData::Dec(out.exact_view())
    }
  }
}

///|
fn DictionaryColumn::to_builtin(self : DictionaryColumn) -> BuiltinColumn {
  { dtype: self.dtype, data: self.data(), validity: self.validity, }
}

///|
/// Cast the small value set once and keep every row's code and validity when
/// the cast succeeds over all entries. A cast that refuses an entry the dense
/// column would not reach (an unused or null-only dictionary entry) falls back
/// to materialising the dense column and casting that, so error behaviour
/// stays the dense twin's.
fn DictionaryColumn::cast(
  self : DictionaryColumn,
  target : @types.DataType,
) -> ColumnStorage raise @types.DataError {
  let casted : Result[BuiltinColumn, @types.DataError] = Ok(
    self.dictionary.cast(target),
  ) catch {
    e => Err(e)
  }
  match casted {
    Ok(d) => {
      let physical = dictionary_physical(target).unwrap_or(
        DictionaryPhysical::I64,
      )
      ColumnStorage::Dictionary({
        dtype: target,
        physical,
        dictionary: d,
        codes: self.codes,
        validity: self.validity,
      })
    }
    Err(_) => ColumnStorage::Builtin(self.to_builtin().cast(target))
  }
}

///|
/// The cells as a dense `Scalar?` array — the helper the Parquet page walk
/// uses when a chunk carries any PLAIN page and has to fall back from codes
/// to a dense rebuild.
pub fn DictionaryColumn::to_cells(
  self : DictionaryColumn,
) -> Array[@types.Scalar?] {
  let n = self.codes.length()
  let out : Array[@types.Scalar?] = Array::make(n, None)
  for i in 0..<n {
    if self.validity.is_valid_total(i) {
      out.unsafe_set(i, Some(self.scalar_at(i)))
    }
  }
  out
}

///|
/// Zero-copy sub-view: codes and validity share their windows, the
/// dictionary is shared wholesale.
fn DictionaryColumn::slice(
  self : DictionaryColumn,
  start : Int32,
  end : Int32,
) -> DictionaryColumn {
  let n = end - start
  {
    dtype: self.dtype,
    physical: self.physical,
    dictionary: self.dictionary,
    codes: self.codes.clamped_view(start~, end~),
    validity: self.validity.slice_view(start, n),
  }
}

///|
/// Gather codes by already-validated in-range indices, keeping the value set
/// shared; a null source slot stays null with code `0`.
fn DictionaryColumn::take_unchecked(
  self : DictionaryColumn,
  indices : ArrayView[Int32],
) -> DictionaryColumn {
  let m = indices.length()
  let out : Array[Int32] = Array::make(m, 0)
  let bits = @buffer.BitmapBuilder::new(m)
  for k in 0..<m {
    let j = indices.unsafe_get(k)
    if self.validity.is_valid_total(j) {
      out.unsafe_set(k, self.codes.unsafe_get(j))
      bits.push(true)
    } else {
      bits.push(false)
    }
  }
  {
    dtype: self.dtype,
    physical: self.physical,
    dictionary: self.dictionary,
    codes: out.exact_view(),
    validity: bits.finish(),
  }
}
