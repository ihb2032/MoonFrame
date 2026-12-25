///|
/// A constant column: every slot holds the same scalar (or every slot is
/// null) for a fixed length and logical dtype. The whole column is three
/// fields — dtype, length, one cell — so a broadcast literal or aggregation
/// costs `O(1)` storage, slicing and taking only change the length, and a
/// binary kernel can read the scalar once and run a tight loop over the
/// other operand instead of streaming a full constant buffer.
///
/// Only flat dtypes (the five physical buffer kinds) are represented here;
/// nested `List` / `Struct` columns and the valueless `Null` dtype have no
/// constant form (`ConstantColumn::new` returns `None` for them), and a
/// `String` constant is admitted only when repeating it `len` times fits the
/// string layout's payload bound, so materialising its data buffer can never
/// refuse.
///
/// `ColumnStorage::data` / `validity` materialise an ordinary buffer and
/// bitmap on demand for the unspecialised consumers, so every generic path
/// keeps working unchanged while the specialised paths (broadcast, slices,
/// takes, binary numeric/compare kernels, reductions) stay allocation-free.
#derive(Debug)
pub struct ConstantColumn {
  priv dtype : @types.DataType
  priv physical : ConstantPhysical
  priv cell : ConstantCell
  priv len : Int32
}

///|
pub extend ConstantColumn with Debug::{to_repr}

///|
/// The five flat physical buffer kinds a constant column can materialise.
#derive(Debug)
priv enum ConstantPhysical {
  I64
  F64
  Bool
  Utf8
  Dec
}

///|
/// The single cell a `ConstantColumn` repeats, in the column's physical
/// representation. An I64 rider (Date / Timestamp / Duration) stores its
/// raw count here and reconstructs its scalar through the dtype registry.
#derive(Debug)
priv enum ConstantCell {
  Null
  Int(Int64)
  Float(Double)
  Bool(Bool)
  String(String)
  Decimal(@types.Dec128)
}

// ── Construction ──────────────────────────────────────────────────────

///|
/// Build a constant column of `len` cells holding `value`, under `dtype`.
/// `Scalar::Null` builds an all-null column. Returns `None` when the dtype
/// has no flat physical buffer (`Null` / `List` / `Struct`), when `value` is
/// a nested scalar, when a non-null value's dtype differs from `dtype`, or
/// when repeating a long `String` would pass the string payload bound.
/// Negative lengths clamp to zero.
pub fn ConstantColumn::new(
  dtype : @types.DataType,
  value : @types.Scalar,
  len : Int32,
) -> ConstantColumn? {
  let n = if len < 0 { 0 } else { len }
  let physical = match dtype.physical() {
    Some(@types.PhysicalType::I64) => ConstantPhysical::I64
    Some(@types.PhysicalType::F64) => ConstantPhysical::F64
    Some(@types.PhysicalType::Bool) => ConstantPhysical::Bool
    Some(@types.PhysicalType::Utf8) => ConstantPhysical::Utf8
    Some(@types.PhysicalType::Dec) => ConstantPhysical::Dec
    None => return None
  }
  let cell : ConstantCell = match value {
    @types.Scalar::Null => Null
    @types.Scalar::Int(v) =>
      if dtype is @types.DataType::Int {
        Int(v)
      } else {
        return None
      }
    @types.Scalar::Float(v) =>
      if dtype is @types.DataType::Float {
        Float(v)
      } else {
        return None
      }
    @types.Scalar::Bool(v) =>
      if dtype is @types.DataType::Bool {
        Bool(v)
      } else {
        return None
      }
    @types.Scalar::String(s) =>
      if dtype is @types.DataType::String &&
        @buffer.StringViewArray::repeat_fits(s, n) {
        String(s)
      } else {
        return None
      }
    @types.Scalar::Date(v) =>
      if dtype is @types.DataType::Date {
        Int(v)
      } else {
        return None
      }
    @types.Scalar::Timestamp(v) =>
      if dtype is @types.DataType::Timestamp {
        Int(v)
      } else {
        return None
      }
    @types.Scalar::Duration(v) =>
      if dtype is @types.DataType::Duration {
        Int(v)
      } else {
        return None
      }
    @types.Scalar::Decimal(v) =>
      if dtype is @types.DataType::Decimal {
        Decimal(v)
      } else {
        return None
      }
    @types.Scalar::List(_) | @types.Scalar::Struct(_) => return None
  }
  Some({ dtype, physical, cell, len: n, })
}

// ── Inspection ────────────────────────────────────────────────────────

///|
fn ConstantColumn::dtype(self : ConstantColumn) -> @types.DataType {
  self.dtype
}

///|
fn ConstantColumn::len(self : ConstantColumn) -> Int32 {
  self.len
}

///|
fn ConstantColumn::is_empty(self : ConstantColumn) -> Bool {
  self.len == 0
}

///|
/// Whether every slot is valid (a non-null cell).
fn ConstantColumn::is_valid(self : ConstantColumn) -> Bool {
  match self.cell {
    Null => false
    _ => true
  }
}

///|
fn ConstantColumn::null_count(self : ConstantColumn) -> Int32 {
  if self.is_valid() {
    0
  } else {
    self.len
  }
}

///|
/// The scalar every valid slot holds (`Scalar::Null` for an all-null
/// column). I64 riders rebuild their own scalar through the registry.
pub fn ConstantColumn::value(self : ConstantColumn) -> @types.Scalar {
  match self.cell {
    Null => @types.Scalar::Null
    Int(v) =>
      match self.dtype.i64_rider_scalar(v) {
        Some(s) => s
        None => @types.Scalar::Int(v)
      }
    Float(v) => @types.Scalar::Float(v)
    Bool(v) => @types.Scalar::Bool(v)
    String(s) => @types.Scalar::String(s)
    Decimal(v) => @types.Scalar::Decimal(v)
  }
}

///|
/// The raw `Int64` cell (Int and the `I64` temporal riders), or `None` for
/// a null cell or another cell kind. Kernel fast paths read this instead of
/// matching `Scalar`.
pub fn ConstantColumn::as_i64(self : ConstantColumn) -> Int64? {
  match self.cell {
    Int(v) => Some(v)
    _ => None
  }
}

///|
/// The `Double` cell of a `Float` constant, or `None` otherwise.
pub fn ConstantColumn::as_f64(self : ConstantColumn) -> Double? {
  match self.cell {
    Float(v) => Some(v)
    _ => None
  }
}

///|
/// The `Bool` cell of a `Bool` constant, or `None` otherwise.
pub fn ConstantColumn::as_bool(self : ConstantColumn) -> Bool? {
  match self.cell {
    Bool(v) => Some(v)
    _ => None
  }
}

///|
/// The string cell of a `String` constant, or `None` otherwise.
pub fn ConstantColumn::as_string(self : ConstantColumn) -> String? {
  match self.cell {
    String(v) => Some(v)
    _ => None
  }
}

///|
/// Whether slot `index` is valid, **total**: an out-of-range index is
/// `false`, matching `Bitmap::is_valid_total`.
fn ConstantColumn::is_valid_total(self : ConstantColumn, index : Int32) -> Bool {
  index >= 0 && index < self.len && self.is_valid()
}

///|
/// `true` when slot `index` is null; out-of-bounds `raise IndexOutOfBounds`.
fn ConstantColumn::is_null(
  self : ConstantColumn,
  index : Int32,
) -> Bool raise @types.DataError {
  if index < 0 || index >= self.len {
    raise @types.DataError::IndexOutOfBounds(index)
  }
  !self.is_valid()
}

///|
fn ConstantColumn::get(
  self : ConstantColumn,
  index : Int32,
) -> @types.Scalar raise @types.DataError {
  if index < 0 || index >= self.len {
    raise @types.DataError::IndexOutOfBounds(index)
  }
  self.value()
}

// ── Materialisation (the generic fallback every backend shares) ───────

///|
/// The validity bitmap this constant stands for: all-valid or all-null.
/// Synthesised on demand, like the `Numeric` arm's all-valid bitmap.
fn ConstantColumn::validity(self : ConstantColumn) -> @buffer.Bitmap {
  let all = @buffer.Bitmap::all_valid(self.len)
  if self.is_valid() || self.len == 0 {
    all
  } else {
    all.not()
  }
}

///|
/// The dense buffer this constant stands for, canonical null placeholders
/// included (`0` / `0.0` / `false` / `""` / `Decimal NaN`). Total: the
/// constructor already refused a string repeat that would pass the payload
/// bound.
fn ConstantColumn::data(self : ConstantColumn) -> ColumnData {
  let n = self.len
  match self.cell {
    Int(v) => ColumnData::I64(Array::make(n, v).exact_view())
    Float(v) => ColumnData::F64(Array::make(n, v).exact_view())
    Bool(v) => ColumnData::Bool(Array::make(n, v).exact_view())
    String(s) => ColumnData::Utf8(repeated_string_view(s, n))
    Decimal(v) => ColumnData::Dec(Array::make(n, v).exact_view())
    Null => self.null_data(n)
  }
}

///|
/// Placeholder buffers for an all-null constant, by physical kind.
fn ConstantColumn::null_data(self : ConstantColumn, n : Int32) -> ColumnData {
  match self.physical {
    ConstantPhysical::I64 => ColumnData::I64(Array::make(n, 0L).exact_view())
    ConstantPhysical::F64 => ColumnData::F64(Array::make(n, 0.0).exact_view())
    ConstantPhysical::Bool =>
      ColumnData::Bool(Array::make(n, false).exact_view())
    ConstantPhysical::Utf8 => ColumnData::Utf8(repeated_string_view("", n))
    ConstantPhysical::Dec =>
      ColumnData::Dec(Array::make(n, @types.Dec128::nan()).exact_view())
  }
}

///|
#coverage.skip
/// One string repeated `n` times as a view array. The constructor admitted
/// the column only after `StringViewArray::repeat_fits`, so `from_strings`
/// cannot refuse; the empty array only closes the Result.
fn repeated_string_view(value : String, n : Int32) -> @buffer.StringViewArray {
  let built : Result[@buffer.StringViewArray, @types.DataError] = Ok(
    @buffer.StringViewArray::from_strings(Array::make(n, value)),
  ) catch {
    e => Err(e)
  }
  match built {
    Ok(v) => v
    Err(_) => @buffer.StringViewArray::empty()
  }
}

///|
/// The `BuiltinColumn` this constant materialises to (data plus validity),
/// used by the unspecialised cross-dtype transforms (`cast`) and by `data` /
/// `validity` consumers that need a matching pair.
fn ConstantColumn::to_builtin(self : ConstantColumn) -> BuiltinColumn {
  { dtype: self.dtype, data: self.data(), validity: self.validity(), }
}

// ── Metadata transforms ───────────────────────────────────────────────

///|
/// A prefix/suffix-free view of the first `n` slots: a constant stays a
/// constant with the new length.
fn ConstantColumn::with_len(self : ConstantColumn, n : Int32) -> ConstantColumn {
  { dtype: self.dtype, physical: self.physical, cell: self.cell, len: n, }
}
