///|
/// Apache Arrow style columnar storage used by `Series`.
///
/// The column splits values from validity. `data` is a typed array of raw
/// values (no `Option` boxing); `validity` is a bit-packed `Bitmap` where
/// `1 = valid, 0 = null`, matching Arrow's binary layout. Null slots in
/// `data` carry a per-dtype placeholder (`I64 = 0`, `F64 = 0.0`,
/// `Bool = false`, `Utf8 = ""`, `Dec = Dec128::nan()`). The cell-at-a-time API consults `validity`
/// first — `get` answers `Null` rather than `0`, and every `Scalar` a caller
/// receives is masked that way — so no placeholder reaches a value the library
/// hands out. The bulk reader does not mask, and cannot: `data()` returns the
/// dense buffer as it is, placeholders included, paired with the validity that
/// says which slots mean anything. Reading one without the other is the
/// mistake it exists to make possible (a vectorized kernel walks both), and
/// `placeholders_normalized` is what
/// asserts the buffer keeps the canonical placeholder at every null slot.
///
/// A `ColumnStorage` abstraction (plus a `NumericColumn` for
/// unboxed-numeric fast paths) sits above this layer at the `Series` backend
/// seam — a `Series` simply holds one of the two backends
/// behind it, and reaches this one through `ColumnStorage`.
///
/// Numeric columns are 64-bit: the `I64` variant stores `Int64` and the
/// `F64` variant stores `Double`, matching `Scalar`'s payloads, so
/// reductions neither silently overflow nor lose precision.
#derive(Debug)
pub struct BuiltinColumn {
  /// The logical dtype the column carries — the *identity* half of the
  /// column, independent of the `data` variant (the *representation* half):
  /// a `Date` column is `I64`-typed cells under a `Date` dtype, which is the
  /// whole point of the split. Set by every constructor; the invariant that
  /// `dtype` agrees with the `data` variant (`dtype.physical()` for flat
  /// buffers, or `List` / `Struct` for nested columns) is
  /// constructor-guaranteed.
  priv dtype : @types.DataType
  priv data : ColumnData
  priv validity : @buffer.Bitmap
}

///|

///|
pub extend BuiltinColumn with Debug::{to_repr}

///|
/// Backing storage discriminated by dtype. The element type is the raw
/// value; nullability is tracked in the enclosing column's `validity`
/// bitmap.
#derive(Debug)
pub(all) enum ColumnData {
  I64(ArrayView[Int64])
  F64(ArrayView[Double])
  Bool(ArrayView[Bool])
  Utf8(@buffer.StringViewArray)
  Dec(ArrayView[@types.Dec128])
  List(ListArray)
  Struct(StructArray)
}

///|

///|
pub extend ColumnData with Debug::{to_repr}

// ── Constructors ──────────────────────────────────────────────────────

///|
/// Transfer ownership of a freshly built `Int` buffer and its validity mask
/// into a column without copying. The caller guarantees
/// `validity.len() == data.length()` and that every null slot holds the `0`
/// placeholder.
pub fn BuiltinColumn::from_raw_ints(
  data : ArrayView[Int64],
  validity : @buffer.Bitmap,
) -> BuiltinColumn {
  { dtype: @types.DataType::Int, data: I64(data), validity, }
}

///|
/// Build an `Int` column where `None` entries are nulls. `None` slots
/// receive `0` as the data placeholder; public APIs never expose it.
pub fn BuiltinColumn::from_int_options(values : Array[Int64?]) -> BuiltinColumn {
  let b = ColumnBuilder::new_i64(@types.DataType::Int, values.length())
  for v in values {
    match v {
      Some(x) => b.push_i64(x, true)
      None => b.push_i64(0L, false)
    }
  }
  b.finish()
}

///|
/// Build a `Float` column from raw values (no nulls). `values` is copied, so
/// the column owns its data and is unaffected by later mutation of the array.
pub fn BuiltinColumn::from_floats(values : Array[Double]) -> BuiltinColumn {
  {
    dtype: @types.DataType::Float,
    data: F64(values.copy()),
    validity: @buffer.Bitmap::all_valid(values.length()),
  }
}

///|
/// Transfer ownership of a freshly built `Float` buffer and its validity mask
/// into a column without copying. The caller guarantees
/// `validity.len() == data.length()` and the `0.0` placeholder at null slots.
pub fn BuiltinColumn::from_raw_floats(
  data : ArrayView[Double],
  validity : @buffer.Bitmap,
) -> BuiltinColumn {
  { dtype: @types.DataType::Float, data: F64(data), validity, }
}

///|
/// Build a `Float` column where `None` entries are nulls. `None` slots
/// receive `0.0` as the data placeholder.
pub fn BuiltinColumn::from_float_options(
  values : Array[Double?],
) -> BuiltinColumn {
  let b = ColumnBuilder::new_f64(values.length())
  for v in values {
    match v {
      Some(x) => b.push_f64(x, true)
      None => b.push_f64(0.0, false)
    }
  }
  b.finish()
}

///|
/// Build a `Bool` column from raw values (no nulls). `values` is copied, so
/// the column owns its data and is unaffected by later mutation of the array.
pub fn BuiltinColumn::from_bools(values : Array[Bool]) -> BuiltinColumn {
  {
    dtype: @types.DataType::Bool,
    data: Bool(values.copy()),
    validity: @buffer.Bitmap::all_valid(values.length()),
  }
}

///|
/// Transfer ownership of a freshly built `Bool` buffer and its validity mask
/// into a column without copying. The caller guarantees
/// `validity.len() == data.length()` and the `false` placeholder at null slots.
pub fn BuiltinColumn::from_raw_bools(
  data : ArrayView[Bool],
  validity : @buffer.Bitmap,
) -> BuiltinColumn {
  { dtype: @types.DataType::Bool, data: Bool(data), validity, }
}

///|
/// Build a `Bool` column where `None` entries are nulls. `None` slots
/// receive `false` as the data placeholder.
pub fn BuiltinColumn::from_bool_options(values : Array[Bool?]) -> BuiltinColumn {
  let b = ColumnBuilder::new_bool(values.length())
  for v in values {
    match v {
      Some(x) => b.push_bool(x, true)
      None => b.push_bool(false, false)
    }
  }
  b.finish()
}

///|
/// Build a `String` column from raw values (no nulls). `values` is copied, so
/// the column owns its data and is unaffected by later mutation of the array.
/// Raises `InvalidOperation` past the string layout's payload bound
/// (`StringViewArray::from_strings`'s `2^31 - 1` bytes).
pub fn BuiltinColumn::from_strings(
  values : Array[String],
) -> BuiltinColumn raise @types.DataError {
  {
    dtype: @types.DataType::String,
    data: Utf8(@buffer.StringViewArray::from_strings(values)),
    validity: @buffer.Bitmap::all_valid(values.length()),
  }
}

///|
/// Transfer ownership of a freshly built string-view buffer and its validity
/// mask into a `String` column without copying. The caller guarantees
/// `validity.len() == data.len()` and the empty-cell placeholder at null slots.
pub fn BuiltinColumn::from_raw_utf8(
  data : @buffer.StringViewArray,
  validity : @buffer.Bitmap,
) -> BuiltinColumn {
  { dtype: @types.DataType::String, data: Utf8(data), validity, }
}

///|
/// Build a `String` column where `None` entries are nulls. `None` slots
/// receive `""` as the data placeholder. Raises `InvalidOperation` past the
/// string layout's payload bound (`StringViewArray::from_strings`'s
/// `2^31 - 1` bytes).
pub fn BuiltinColumn::from_string_options(
  values : Array[String?],
) -> BuiltinColumn raise @types.DataError {
  {
    dtype: @types.DataType::String,
    data: Utf8(@buffer.StringViewArray::from_string_options(values)),
    validity: @buffer.Bitmap::from_options(values),
  }
}

///|
/// Transfer ownership of a freshly built `I64` buffer under a logical rider
/// dtype and its validity mask into a column without copying. `dtype` fixes
/// the column's identity; the caller guarantees it is an `I64` rider,
/// `validity.len() == data.length()`, and the `0` placeholder at null slots.
pub fn BuiltinColumn::from_raw_i64_with_dtype(
  dtype : @types.DataType,
  data : ArrayView[Int64],
  validity : @buffer.Bitmap,
) -> BuiltinColumn {
  { dtype, data: I64(data), validity, }
}

///|
/// Build a column of an `I64`-riding logical dtype (a dtype whose registry
/// `physical` is `I64`: `Int`, or a date-like dtype such as `Date`) from
/// optional raw cells, `None` entries nulls with the `0` placeholder. `dtype`
/// fixes the column's *identity* — the cells are the same `Int64` buffer for
/// every `I64` rider; what differs is the per-dtype lift in `scalar_of`, which turns a
/// raw cell back into the dtype own `Scalar` on read. The caller must pass a
/// dtype whose physical is `I64`; the constructor does not check (a raise
/// here would have to be swallowed at the total rebuild paths, an untestable
/// dead arm). The agreement holds by construction because every caller
/// arrives one of two ways — through the `physical()` dispatch, which only
/// routes I64 buffers here, or as a constructor of one specific dtype — and
/// the read side is defensive regardless: a mismatched pair compares false
/// and its cells read back as the dtype's own (see `scalar_of`), never as a
/// silently reinterpreted buffer.
pub fn BuiltinColumn::from_i64_options(
  dtype : @types.DataType,
  values : Array[Int64?],
) -> BuiltinColumn {
  let b = ColumnBuilder::new_i64(dtype, values.length())
  for v in values {
    match v {
      Some(x) => b.push_i64(x, true)
      None => b.push_i64(0L, false)
    }
  }
  b.finish()
}

///|
/// Transfer ownership of a freshly built `Decimal` buffer and its validity
/// mask into a column without copying. The caller guarantees
/// `validity.len() == data.length()` and the `Dec128::nan()` placeholder at
/// null slots.
pub fn BuiltinColumn::from_raw_decs(
  data : ArrayView[@types.Dec128],
  validity : @buffer.Bitmap,
) -> BuiltinColumn {
  { dtype: @types.DataType::Decimal, data: Dec(data), validity, }
}

///|
/// Build a `Decimal` column from optional `Dec128` cells — the decimal
/// dtype's own physical buffer, `None` entries nulls with the NaN
/// placeholder (a null cell never reads its payload back: the validity
/// bitmap owns null-ness, the payload's shape is the reader's
/// business alone).
pub fn BuiltinColumn::from_dec_options(
  values : Array[@types.Dec128?],
) -> BuiltinColumn {
  let b = ColumnBuilder::new_decimal(values.length())
  for v in values {
    match v {
      Some(x) => b.push_decimal(x, true)
      None => b.push_decimal(@types.Dec128::nan(), false)
    }
  }
  b.finish()
}

///|
/// Project already-computed result cells onto a column of `probe`'s dtype —
/// the bulk write side of the identity/representation meet whose read side is
/// `scalar_of`: each cell is "matching variant → `Some`, anything else
/// (including `Null`) → `None`", so an off-type cell becomes a null rather
/// than an error, and the caller (the reduction and map builders above this
/// package) never names a storage type. `probe` must be a storable dtype —
/// `Null` is a value-level concept with no physical backend, so it `raise`s
/// `Unsupported` (`name~` is the output column's name, carried only into that
/// diagnostic). The result is `Builtin`-backed; converging an all-valid
/// numeric result onto `Numeric` stays with the caller, who owns the
/// column's `Series` wrapping. Exhaustive over `DataType`, so a new dtype
/// fails compilation here until its projection is written. The nested
/// dtypes project through their own builders (`from_list_cells` /
/// `from_struct_cells`), which lay the cells out as Arrow lays a nested
/// column and call back here for each child.
pub fn BuiltinColumn::from_scalars(
  probe : @types.DataType,
  cells : Array[@types.Scalar],
  name~ : String,
) -> BuiltinColumn raise @types.DataError {
  let n = cells.length()
  match probe {
    @types.DataType::Int => {
      let b = ColumnBuilder::new_i64(probe, n)
      for c in cells {
        match c {
          @types.Scalar::Int(v) => b.push_i64(v, true)
          _ => b.push_i64(0L, false)
        }
      }
      b.finish()
    }
    @types.DataType::Float => {
      let b = ColumnBuilder::new_f64(n)
      for c in cells {
        match c {
          @types.Scalar::Float(v) => b.push_f64(v, true)
          _ => b.push_f64(0.0, false)
        }
      }
      b.finish()
    }
    @types.DataType::Bool => {
      let b = ColumnBuilder::new_bool(n)
      for c in cells {
        match c {
          @types.Scalar::Bool(v) => b.push_bool(v, true)
          _ => b.push_bool(false, false)
        }
      }
      b.finish()
    }
    @types.DataType::String =>
      BuiltinColumn::from_string_options(
        cells.map(c => {
          match c {
            @types.Scalar::String(v) => Some(v)
            _ => None
          }
        }),
      )
    @types.DataType::Date => {
      let b = ColumnBuilder::new_i64(probe, n)
      for c in cells {
        match c {
          @types.Scalar::Date(v) => b.push_i64(v, true)
          _ => b.push_i64(0L, false)
        }
      }
      b.finish()
    }
    @types.DataType::Timestamp => {
      let b = ColumnBuilder::new_i64(probe, n)
      for c in cells {
        match c {
          @types.Scalar::Timestamp(v) => b.push_i64(v, true)
          _ => b.push_i64(0L, false)
        }
      }
      b.finish()
    }
    @types.DataType::Decimal => {
      let b = ColumnBuilder::new_decimal(n)
      for c in cells {
        match c {
          @types.Scalar::Decimal(v) => b.push_decimal(v, true)
          _ => b.push_decimal(@types.Dec128::nan(), false)
        }
      }
      b.finish()
    }
    @types.DataType::Duration => {
      let b = ColumnBuilder::new_i64(probe, n)
      for c in cells {
        match c {
          @types.Scalar::Duration(v) => b.push_i64(v, true)
          _ => b.push_i64(0L, false)
        }
      }
      b.finish()
    }
    @types.DataType::Null =>
      raise @types.DataError::Unsupported(
        "cannot build a column of dtype Null: \{name}",
      )
    @types.DataType::List(element) =>
      BuiltinColumn::from_list_cells(element, cells, name~)
    @types.DataType::Struct(fields) =>
      BuiltinColumn::from_struct_cells(fields, cells, name~)
  }
}

///|
/// Build a list column of element dtype `element` from list cells — the
/// nested twin of the projections above, laid out as Arrow lays a list
/// out: every cell's elements concatenated into one child column, the
/// offsets saying where each cell's run begins and ends. A `Null` or an
/// off-type cell is a null *cell* (the outer validity says so, and its
/// offset run is empty); inside a list cell an element that does not fit
/// the element dtype's shape is a null *element* — the same "off-type
/// reads as null" rule, one level down, judged by `fits_value` so an
/// empty list still fits a nested element dtype (its own dtype names
/// `Null`, but nothing in it disagrees with the element dtype). The child
/// is built recursively, so the element dtype may itself be nested.
fn BuiltinColumn::from_list_cells(
  element : @types.DataType,
  cells : Array[@types.Scalar],
  name~ : String,
) -> BuiltinColumn raise @types.DataError {
  let offsets : Array[Int32] = []
  let inner : Array[@types.Scalar] = []
  let outer : Array[@types.Scalar?] = []
  for cell in cells {
    offsets.push(inner.length())
    match cell {
      @types.Scalar::List(v) => {
        outer.push(Some(cell))
        for element_cell in v.cells() {
          inner.push(
            if element.fits_value(element_cell) {
              element_cell
            } else {
              @types.Scalar::Null
            },
          )
        }
      }
      @types.Scalar::Int(_)
      | @types.Scalar::Float(_)
      | @types.Scalar::Bool(_)
      | @types.Scalar::String(_)
      | @types.Scalar::Date(_)
      | @types.Scalar::Timestamp(_)
      | @types.Scalar::Decimal(_)
      | @types.Scalar::Duration(_)
      | @types.Scalar::Struct(_)
      | @types.Scalar::Null => outer.push(None)
    }
  }
  offsets.push(inner.length())
  let child = BuiltinColumn::from_scalars(element, inner, name~)
  {
    dtype: @types.DataType::List(element),
    // The offsets were pushed in step with the child's cells, so the
    // constructor's layout rules hold by construction; its refusal names
    // the column all the same, for the caller that breaks the step.
    data: List(
      ListArray::from_parts(offsets, ColumnStorage::Builtin(child), name~),
    ),
    validity: @buffer.Bitmap::from_options(outer),
  }
}

///|
/// Build a struct column of the field set `fields` from struct cells —
/// one child column per field, every cell contributing one row to each.
/// A `Null` or an off-type cell is a null cell on every field; a cell
/// whose field at a position carries another name than the dtype spells
/// there, or a value that does not fit that field's dtype, contributes a
/// null to that field (the same off-type rule, one level down, judged by
/// `fits_value`). The children
/// are built recursively, so a field may itself be nested. Raises
/// `Unsupported` for a struct with no fields (a `0`-wide struct names
/// no column to build).
fn BuiltinColumn::from_struct_cells(
  fields : @types.Schema,
  cells : Array[@types.Scalar],
  name~ : String,
) -> BuiltinColumn raise @types.DataError {
  let width = fields.len()
  if width == 0 {
    raise @types.DataError::Unsupported(
      "cannot build a struct column with no fields: \{name}",
    )
  }
  let schema_fields = fields.fields()
  let outer : Array[@types.Scalar?] = []
  // One column of cells per field, gathered positionally.
  let per_field : Array[Array[@types.Scalar]] = Array::makei(width, _ => [])
  for cell in cells {
    match cell {
      @types.Scalar::Struct(v) => {
        outer.push(Some(cell))
        let given = v.fields()
        for fi in 0..<width {
          let field = schema_fields[fi]
          let placed : @types.Scalar = match given.get(fi) {
            Some(entry) =>
              if entry.name() == field.name() &&
                field.dtype().fits_value(entry.value()) {
                entry.value()
              } else {
                @types.Scalar::Null
              }
            None => @types.Scalar::Null
          }
          per_field[fi].push(placed)
        }
      }
      @types.Scalar::Int(_)
      | @types.Scalar::Float(_)
      | @types.Scalar::Bool(_)
      | @types.Scalar::String(_)
      | @types.Scalar::Date(_)
      | @types.Scalar::Timestamp(_)
      | @types.Scalar::Decimal(_)
      | @types.Scalar::Duration(_)
      | @types.Scalar::List(_)
      | @types.Scalar::Null => {
        outer.push(None)
        for fi in 0..<width {
          per_field[fi].push(@types.Scalar::Null)
        }
      }
    }
  }
  let children : Array[ColumnStorage] = []
  for fi in 0..<width {
    children.push(
      ColumnStorage::Builtin(
        BuiltinColumn::from_scalars(
          schema_fields[fi].dtype(),
          per_field[fi],
          name~,
        ),
      ),
    )
  }
  {
    dtype: @types.DataType::Struct(fields),
    data: Struct(StructArray::from_parts(children)),
    validity: @buffer.Bitmap::from_options(outer),
  }
}

// ── Inspection ────────────────────────────────────────────────────────

///|
/// The column's logical `DataType` — the identity the column was built with,
/// not something derived from the buffer (a `Date` column reads `Date`, though
/// its cells are `I64`-typed).
fn BuiltinColumn::dtype(self : BuiltinColumn) -> @types.DataType {
  self.dtype
}

///|
/// The raw backing storage, discriminated by dtype. `ColumnData` is
/// `pub(all)`, so the consumers that read a column in bulk (`series` and
/// the kernel layer, both through `ColumnStorage`) match the concrete element
/// type once and read every value totally, in a single vectorized pass. The
/// element arrays are the column own, shared rather than copied, and
/// read-only by rule — the seam guard refuses an assignment into one.
fn BuiltinColumn::data(self : BuiltinColumn) -> ColumnData {
  self.data
}

///|
/// The validity bitmap (`1 = valid`). Paired with `data` for callers that
/// read every slot in order: `validity().to_bools()` materialises the mask
/// once so a bounded loop indexes it totally, instead of catching a
/// per-slot `is_valid` raise. The bitmap is shared (read-only).
fn BuiltinColumn::validity(self : BuiltinColumn) -> @buffer.Bitmap {
  self.validity
}

///|
/// Number of cells.
fn BuiltinColumn::len(self : BuiltinColumn) -> Int32 {
  match self.data {
    I64(a) => a.length()
    F64(a) => a.length()
    Bool(a) => a.length()
    Utf8(a) => a.len()
    Dec(a) => a.length()
    List(a) => a.len()
    Struct(a) => a.len()
  }
}

///|
/// `true` when the column has no cells.
fn BuiltinColumn::is_empty(self : BuiltinColumn) -> Bool {
  self.len() == 0
}

///|
/// Number of null cells (the count of zero bits in `validity`).
fn BuiltinColumn::null_count(self : BuiltinColumn) -> Int32 {
  self.validity.null_count()
}

///|
/// `raise IndexOutOfBounds` if `index` is outside `[0, len)`.
fn BuiltinColumn::is_null(
  self : BuiltinColumn,
  index : Int32,
) -> Bool raise @types.DataError {
  self.validity.is_null(index)
}

///|
/// Read a single cell as a `Scalar`. Out-of-bounds index
/// `raise IndexOutOfBounds`.
fn BuiltinColumn::get(
  self : BuiltinColumn,
  index : Int32,
) -> @types.Scalar raise @types.DataError {
  if self.validity.is_null(index) {
    @types.Scalar::Null
  } else {
    scalar_of(self.dtype, self.data, index)
  }
}

///|
/// Lift one valid cell of a column's buffer to its logical `Scalar`. The
/// physical variants map to their payload `Scalar`s, except `I64` — the
/// buffer logical dtypes share — where the registry's rider lift
/// (`i64_rider_scalar`) decides; the identity/representation meet on the
/// read side lives there, and the write half is `from_i64_options`.
/// `index` must address a valid (present) slot — callers
/// check validity first, so no null placeholder can leak out as a value.
pub fn scalar_of(
  dtype : @types.DataType,
  data : ColumnData,
  index : Int32,
) -> @types.Scalar {
  match data {
    // The rider lift is the registry's (`i64_rider_scalar`); `Int` is its own
    // `I64` meaning, the lift's `None` arm.
    I64(a) =>
      match dtype.i64_rider_scalar(a[index]) {
        Some(s) => s
        None => @types.Scalar::Int(a[index])
      }
    F64(a) => @types.Scalar::Float(a[index])
    Bool(a) => @types.Scalar::Bool(a[index])
    Utf8(a) => @types.Scalar::String(a.get(index))
    Dec(a) => @types.Scalar::Decimal(a[index])
    // A nested cell reads its children's rows through the total reader,
    // so an element's null is the child's `Null` and nothing leaks from
    // a placeholder.
    List(a) => {
      let lo = a.offset(index)
      let hi = a.offset(index + 1)
      let cells : Array[@types.Scalar] = []
      for j in lo..<hi {
        cells.push(storage_get_total(a.child(), j))
      }
      @types.Scalar::List(@types.ListValue::ListValue(cells))
    }
    Struct(a) => {
      // The field names are the dtype's: a cell is positional, and the
      // dtype spells what each position is called.
      // A `Struct` body only ever sits under a `Struct` dtype (the
      // constructors pair them), so the dtype is the field names' home;
      // a body that reached here under another dtype — a column built
      // against its own dtype — reads as a struct whose fields carry no
      // name, rather than indexing past the empty list.
      let names = if dtype is @types.DataType::Struct(fields) {
        fields.field_names()
      } else {
        []
      }
      // Every child contributes one value to the cell, in field order.
      let values : Array[@types.FieldValue] = []
      for fi, column in a.children() {
        values.push(
          @types.FieldValue::FieldValue(
            names.get(fi).unwrap_or(""),
            storage_get_total(column, index),
          ),
        )
      }
      @types.Scalar::Struct(@types.StructValue::StructValue(values))
    }
  }
}

///|
/// Read one cell of a column as a `Scalar`, total: an out-of-range
/// index and a null slot alike read as `Scalar::Null`. The raising `get`
/// is for the verb layer, whose callers want the bounds diagnostic; the
/// nested reads and the equality loop want an answer at every index
/// (their windows are already in range, so the clamp only replaces an
/// unreachable raise).
pub fn storage_get_total(
  column : ColumnStorage,
  index : Int32,
) -> @types.Scalar {
  match column {
    Builtin(c) =>
      if c.validity().is_valid_total(index) {
        scalar_of(c.dtype(), c.data(), index)
      } else {
        @types.Scalar::Null
      }
    Numeric(c) =>
      if index < 0 || index >= c.len() {
        @types.Scalar::Null
      } else {
        scalar_of(c.dtype(), c.data(), index)
      }
    Constant(c) =>
      if index < 0 || index >= c.len() {
        @types.Scalar::Null
      } else {
        c.value()
      }
    Dictionary(c) =>
      if !c.is_valid_total(index) {
        @types.Scalar::Null
      } else {
        c.scalar_at(index)
      }
  }
}

// ── Sub-views ─────────────────────────────────────────────────────────

///|
/// Total `[start, end)` slice — the raw sub-range core. Fixed-width buffers
/// (`I64` / `F64` / `Bool` / `Dec`) and the validity bitmap become zero-copy
/// views (`ArrayView::clamped_view` / `Bitmap::slice_view`); the UTF-8 buffer
/// shares its value bytes and rebuilds only the offsets window, and nested
/// columns keep their own slice contract. The caller must guarantee
/// `0 <= start <= end <= len`; `ColumnStorage::slice_total` clamps before
/// delegating, so this never reads out of bounds.
fn BuiltinColumn::slice_unchecked(
  self : BuiltinColumn,
  start : Int32,
  end : Int32,
) -> BuiltinColumn {
  let n = end - start
  let data_out : ColumnData = match self.data {
    I64(a) => I64(a.clamped_view(start~, end~))
    F64(a) => F64(a.clamped_view(start~, end~))
    Bool(a) => Bool(a.clamped_view(start~, end~))
    Utf8(a) => Utf8(a.slice_view(start, n))
    Dec(a) => Dec(a.clamped_view(start~, end~))
    List(a) => List(a.slice_view(start, n))
    Struct(a) => Struct(a.slice_view(start, n))
  }
  {
    dtype: self.dtype,
    data: data_out,
    validity: self.validity.slice_view(start, n),
  }
}

///|
/// Gather: produce a new column whose i-th entry is `self[indices[i]]`.
/// Any out-of-bounds index `raise IndexOutOfBounds(idx)`. The indices ride
/// a borrowed view — the gather reads them and never retains the caller's
/// array, and the borrow states that in the type.
fn BuiltinColumn::take(
  self : BuiltinColumn,
  indices : ArrayView[Int32],
) -> BuiltinColumn raise @types.DataError {
  validate_gather_indices(indices, self.len())
  let data_out : ColumnData = match self.data {
    I64(a) => I64(indices.map(i => a[i]))
    F64(a) => F64(indices.map(i => a[i]))
    Bool(a) => Bool(indices.map(i => a[i]))
    Utf8(a) => Utf8(a.take_view(indices))
    Dec(a) => Dec(indices.map(i => a[i]))
    List(a) => List(a.take_view(indices))
    Struct(a) => Struct(a.take_view(indices))
  }
  // Indices are already validated against the same `len`, so gather the
  // validity bits through the unchecked `take_view` — no second O(n) bounds
  // scan, and no unreachable raise arm.
  {
    dtype: self.dtype,
    data: data_out,
    validity: self.validity.take_view(indices),
  }
}
