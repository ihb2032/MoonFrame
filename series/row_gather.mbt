// The row-rebuild machine: turn a description of a row set — an index
// vector, sentinel row indices, a contiguous window, a predicate mask, a
// two-column merge — into a new `Series`. The `pub` entries are
// `#doc(hidden)` + `#internal(engine)` engine seams, with pinned signatures and
// consumers; none is on the supported surface.
// They serve the engine layers above, not the `Series` API. Consumers:
//
//   - `gather_series`     ← the row gathers of `frame` (reverse / unique /
//     window, the aggregation row collection, the expression engine) and
//     the kernel layer's broadcast kernels
//   - `gather_series_opt` +
//     `coalesce_columns`  ← `join`'s output assembly
//   - `mask_true_indices` ← `filter` and the predicate-absorbing file scans
//   - `slice_series`      ← head / tail / `DataFrame::slice`
//
// The shared loop underneath is `gather_by_rows` — one direct per-variant
// loop over the source buffer, reading a `-1`-sentinel row map and never
// boxing a per-row `Option` — with the two gather entries and
// `coalesce_columns` building on direct buffer reads. A new row-level verb
// starts here: describe its rows through one of these entries instead of
// touching a column buffer, and the rebuild keeps the content-determined
// backend invariant for free.

///|
/// The ascending positions where a `Bool` mask column is `true`, or `None`
/// when the column holds another dtype. A null cell is not a `true` — an
/// unknown is not a keep, the Kleene reading `filter` and the predicate-absorbed
/// file scans both want.
///
/// The result is a freshly built index array, which is the point: handing back
/// the mask's own `Array[Bool]` would give a caller in another package the
/// ability to write into a live column's buffer, and a `Series` is supposed to
/// be immutable once built. Deciding what a non-`Bool` predicate *means* stays
/// with the caller — hence `None` rather than a raise.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::mask_true_indices(self : Series) -> Array[Int32]? {
  // A constant Bool keeps the mask in O(1): all-`true` is every row index,
  // all-`false` or all-null is none. A constant of another dtype is not a
  // Bool mask, like any non-Bool column.
  if self.storage is @column.ColumnStorage::Constant(c) {
    if self.dtype() is @types.DataType::Bool {
      if c.value() is @types.Scalar::Bool(true) {
        return Some(Array::makei(self.len(), i => i))
      } else {
        return Some([])
      }
    } else {
      return None
    }
  }
  let cells = match self.storage.data() {
    @column.ColumnData::Bool(cells) => cells
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::Dec(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => return None
  }
  let validity = self.storage.validity()
  let cap = @buffer.Bitmap::count_ones(validity)
  let kept : Array[Int32] = Array::make(cap, 0)
  let valid_positions = @buffer.Bitmap::selected_indices_into(validity, kept)
  let mut out_len = 0
  for p in 0..<valid_positions {
    let i = kept[p]
    if cells[i] {
      kept.unsafe_set(out_len, i)
      out_len = out_len + 1
    }
  }
  if out_len < valid_positions {
    kept.truncate(out_len)
  }
  Some(kept)
}

///|
/// Merge two equal-dtype, equal-length columns into one, taking `base`'s cell
/// where it is non-null and `fill`'s otherwise; a cell null on both sides
/// stays null. The coalesced join key: `base` is one side's key gathered over
/// the output rows, `fill` the other's, and on a matched row the two agree —
/// so the choice only shows where the row is present on a single side.
///
/// A column-level merge, so it lives beside the column rather than in the join
/// that wants it: the cells come out of `base`'s own buffer, and reading that
/// buffer is this package's business. `fill` is read through the total
/// `to_scalars`, and the caller's equal-dtype precondition is checked rather
/// than assumed — a mismatched fill would land its raw I64 cells through a
/// buffer that reads them back as a different logical dtype, silently.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::coalesce_columns(
  self : Series,
  fill : Series,
  name : String,
) -> Series raise @types.DataError {
  if fill.dtype() != self.dtype() {
    raise @types.DataError::TypeMismatch(
      @types.TypeMismatchDetail::Message(
        "coalesce fill carries \{fill.dtype()}, not the column's own \{self.dtype()}",
      ),
    )
  }
  // The equal-length half of the contract, checked rather than assumed: a
  // shorter fill would index past its own cells below (an abort, not a
  // raise) — the `dtype` half's twin, closed the same way. `gather_series`
  // hardens its out-of-range indices into null cells instead; a coalesce
  // has no null answer to give (the fill *is* the null answer), so it
  // refuses.
  if fill.len() != self.len() {
    raise @types.DataError::LengthMismatch(self.len(), fill.len())
  }
  let len = self.len()
  let base_valid = self.storage.validity()
  let fill_valid = fill.storage.validity()
  // A nested column merges cell by cell rather than buffer by buffer: its
  // body is children and offsets, with no one typed array to read a
  // coalesced cell out of, so each output cell takes one side's whole
  // value and the column rebuilds from the cells.
  if self.storage.data() is @column.ColumnData::List(_) ||
    self.storage.data() is @column.ColumnData::Struct(_) {
    let own = self.to_scalars()
    let fills = fill.to_scalars()
    let merged : Array[@types.Scalar] = Array::make(len, @types.Scalar::Null)
    for i in 0..<len {
      let cell = if @buffer.Bitmap::is_valid_total(base_valid, i) {
        own[i]
      } else {
        fills[i]
      }
      merged.unsafe_set(i, cell)
    }
    return Series::from_scalars(name, merged, dtype=self.dtype())
  }
  let rebuilt = match (self.storage.data(), fill.storage.data()) {
    (@column.ColumnData::I64(a), @column.ColumnData::I64(b)) => {
      // Date / Timestamp / Duration keys ride the same I64 buffer, so the
      // dtype identity flows through the builder exactly as it does on read.
      let builder = @column.ColumnBuilder::new_i64(self.dtype(), len)
      for i in 0..<len {
        if @buffer.Bitmap::is_valid_total(base_valid, i) {
          @column.ColumnBuilder::push_i64(builder, a[i], true)
        } else if @buffer.Bitmap::is_valid_total(fill_valid, i) {
          @column.ColumnBuilder::push_i64(builder, b[i], true)
        } else {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(builder))
    }
    (@column.ColumnData::F64(a), @column.ColumnData::F64(b)) => {
      let builder = @column.ColumnBuilder::new_f64(len)
      for i in 0..<len {
        if @buffer.Bitmap::is_valid_total(base_valid, i) {
          @column.ColumnBuilder::push_f64(builder, a[i], true)
        } else if @buffer.Bitmap::is_valid_total(fill_valid, i) {
          @column.ColumnBuilder::push_f64(builder, b[i], true)
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(builder))
    }
    (@column.ColumnData::Bool(a), @column.ColumnData::Bool(b)) => {
      let builder = @column.ColumnBuilder::new_bool(len)
      for i in 0..<len {
        if @buffer.Bitmap::is_valid_total(base_valid, i) {
          @column.ColumnBuilder::push_bool(builder, a[i], true)
        } else if @buffer.Bitmap::is_valid_total(fill_valid, i) {
          @column.ColumnBuilder::push_bool(builder, b[i], true)
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(builder))
    }
    (@column.ColumnData::Utf8(a), @column.ColumnData::Utf8(b)) => {
      let bits = @buffer.BitmapBuilder::new(len)
      let strings : Array[String] = Array::make(len, "")
      for i in 0..<len {
        if @buffer.Bitmap::is_valid_total(base_valid, i) {
          strings.unsafe_set(i, a.get(i))
          @buffer.BitmapBuilder::push(bits, true)
        } else if @buffer.Bitmap::is_valid_total(fill_valid, i) {
          strings.unsafe_set(i, b.get(i))
          @buffer.BitmapBuilder::push(bits, true)
        } else {
          @buffer.BitmapBuilder::push(bits, false)
        }
      }
      let utf8 = @buffer.StringViewArray::from_strings(strings)
      Series::from_builtin(
        name,
        @column.BuiltinColumn::from_raw_utf8(
          utf8,
          @buffer.BitmapBuilder::finish(bits),
        ),
      )
    }
    (@column.ColumnData::Dec(a), @column.ColumnData::Dec(b)) => {
      let builder = @column.ColumnBuilder::new_decimal(len)
      for i in 0..<len {
        if @buffer.Bitmap::is_valid_total(base_valid, i) {
          @column.ColumnBuilder::push_decimal(builder, a[i], true)
        } else if @buffer.Bitmap::is_valid_total(fill_valid, i) {
          @column.ColumnBuilder::push_decimal(builder, b[i], true)
        } else {
          @column.ColumnBuilder::push_decimal(
            builder,
            @types.Dec128::nan(),
            false,
          )
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(builder))
    }
    _ =>
      raise @types.DataError::InvalidOperation(
        "coalesce requires matching physical buffers: \{name}",
      )
  }
  rebuilt.try_column_to_numeric()
}

///|
/// Total contiguous slice `[start, start + len)`. Delegates to
/// `ColumnStorage::slice_total`, which keeps the source backend and returns
/// zero-copy views for fixed-width buffers and the validity bitmap (a String
/// column shares its value bytes and rebuilds only its offsets window; nested
/// columns keep their own slice contract) — the single slice path behind
/// `head` / `tail` / `DataFrame::slice` (no rebuild, no `Result`). The caller
/// guarantees `0 <= start` and `start + len <= self.len()`; `slice_total`
/// clamps anyway, so a stray bound can never abort.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::slice_series(
  self : Series,
  start : Int32,
  len : Int32,
) -> Series {
  { name: self.name, storage: self.storage.slice_total(start, start + len), }
}

///|
/// Rebuild a column by a row map: output cell `k` reads source row
/// `rows[k]` when it is a live index (`0 <= j < len` and valid in the source
/// bitmap), else a null cell. The loop is expanded per `ColumnData` variant
/// into direct buffer reads via `ColumnBuilder` (strings pack their validity
/// with `BitmapBuilder` and assemble the UTF-8 buffer once; nested columns
/// rebuild whole cells through `to_scalars` / `from_scalars`). No per-row
/// closure or `Option` box exists in the loop.
///
/// Package-private: the loops read the source's typed buffers directly, and
/// the seam other packages get is the finished `Series`.
fn Series::gather_by_rows(
  self : Series,
  name : String,
  rows : ArrayView[Int32],
) -> Series raise @types.DataError {
  let n = rows.length()
  let len = self.len()
  let validity = self.storage.validity()
  let rebuilt = match self.storage.data() {
    @column.ColumnData::I64(a) => {
      // The I64 arm carries the *dtype*, not the buffer variant, so a Date
      // column stays a Date through the rebuild.
      let builder = @column.ColumnBuilder::new_i64(self.dtype(), n)
      for k in 0..<n {
        let j = rows[k]
        if j >= 0 && j < len && @buffer.Bitmap::is_valid_total(validity, j) {
          @column.ColumnBuilder::push_i64(builder, a[j], true)
        } else {
          @column.ColumnBuilder::push_i64(builder, 0L, false)
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(builder))
    }
    @column.ColumnData::F64(a) => {
      let builder = @column.ColumnBuilder::new_f64(n)
      for k in 0..<n {
        let j = rows[k]
        if j >= 0 && j < len && @buffer.Bitmap::is_valid_total(validity, j) {
          @column.ColumnBuilder::push_f64(builder, a[j], true)
        } else {
          @column.ColumnBuilder::push_f64(builder, 0.0, false)
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(builder))
    }
    @column.ColumnData::Bool(a) => {
      let builder = @column.ColumnBuilder::new_bool(n)
      for k in 0..<n {
        let j = rows[k]
        if j >= 0 && j < len && @buffer.Bitmap::is_valid_total(validity, j) {
          @column.ColumnBuilder::push_bool(builder, a[j], true)
        } else {
          @column.ColumnBuilder::push_bool(builder, false, false)
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(builder))
    }
    @column.ColumnData::Utf8(a) => {
      // Gather the views directly: valid rows pick their source index, every
      // missing / out-of-range / null slot passes -1 so `take_view` emits
      // the empty placeholder without decoding or re-encoding any cell.
      let picks : FixedArray[Int32] = FixedArray::make(n, -1)
      let bits = @buffer.BitmapBuilder::new(n)
      for k in 0..<n {
        let j = rows[k]
        if j >= 0 && j < len && @buffer.Bitmap::is_valid_total(validity, j) {
          picks.unsafe_set(k, j)
          @buffer.BitmapBuilder::push(bits, true)
        } else {
          @buffer.BitmapBuilder::push(bits, false)
        }
      }
      Series::from_builtin(
        name,
        @column.BuiltinColumn::from_raw_utf8(
          a.take_view(picks.exact_view()),
          @buffer.BitmapBuilder::finish(bits),
        ),
      )
    }
    @column.ColumnData::Dec(a) => {
      let builder = @column.ColumnBuilder::new_decimal(n)
      for k in 0..<n {
        let j = rows[k]
        if j >= 0 && j < len && @buffer.Bitmap::is_valid_total(validity, j) {
          @column.ColumnBuilder::push_decimal(builder, a[j], true)
        } else {
          @column.ColumnBuilder::push_decimal(
            builder,
            @types.Dec128::nan(),
            false,
          )
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(builder))
    }
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => {
      let source = self.to_scalars()
      let out_cells : Array[@types.Scalar] = Array::make(n, @types.Scalar::Null)
      for k in 0..<n {
        let j = rows[k]
        if j >= 0 && j < len && @buffer.Bitmap::is_valid_total(validity, j) {
          out_cells.unsafe_set(k, source[j])
        }
      }
      Series::from_scalars(name, out_cells, dtype=self.dtype())
    }
  }
  rebuilt.try_column_to_numeric()
}

///|
/// Gather an all-valid `Numeric` source through an in-bounds row map straight
/// onto the `Numeric` backend: the fresh buffer is handed to the zero-copy
/// ownership constructors, with no validity bitmap, no `Option` box and no
/// `Builtin` round-trip. The caller has already scanned `rows` for in-bounds
/// indices.
fn gather_numeric_fast(
  name : String,
  column : @column.NumericColumn,
  rows : ArrayView[Int32],
) -> Series {
  let m = rows.length()
  match @column.NumericColumn::numeric_data(column) {
    @column.NumericData::Int(a) => {
      let out = FixedArray::make(m, 0L)
      for k in 0..<m {
        out.unsafe_set(k, a[rows[k]])
      }
      Series::new(
        name,
        @column.ColumnStorage::Numeric(
          @column.NumericColumn::from_raw_ints(out.exact_view()),
        ),
      )
    }
    @column.NumericData::Float(a) => {
      let out = FixedArray::make(m, 0.0)
      for k in 0..<m {
        out.unsafe_set(k, a[rows[k]])
      }
      Series::new(
        name,
        @column.ColumnStorage::Numeric(
          @column.NumericColumn::from_raw_floats(out.exact_view()),
        ),
      )
    }
  }
}

///|
/// A gather of a `Constant` source: every in-bounds slot still holds the one
/// value, so the result is the same constant at the gathered length. Any
/// negative / out-of-range index would produce a null cell, and an amplified
/// string past the payload bound needs the dense refusal — both fall back to
/// the row-by-row gather.
fn gather_constant(
  self : Series,
  c : @column.ConstantColumn,
  idx : ArrayView[Int32],
  out_name : String,
) -> Series raise @types.DataError {
  let len = self.len()
  let m = idx.length()
  let mut all_in_bounds = true
  for k in 0..<m {
    let j = idx[k]
    if j < 0 || j >= len {
      all_in_bounds = false
      break
    }
  }
  if all_in_bounds {
    match Series::from_constant(out_name, self.dtype(), c.value(), m) {
      Some(g) => g
      None => self.gather_by_rows(out_name, idx)
    }
  } else {
    self.gather_by_rows(out_name, idx)
  }
}

///|
/// Total gather: position `k` of the result is `s[idx[k]]`. The caller is
/// expected to pass indices in `[0, s.len())`; a stray index outside that
/// range yields a **null cell** at its position — never a panic — the same
/// on both storage backends, mirroring `Bitmap::take_view`'s hardening (a
/// caller that breaks the in-bounds contract still cannot abort). The
/// result is **canonical**: a `Numeric` source rebuilds straight onto the
/// `Numeric` fast path, and a `Builtin` source whose gathered rows leave it
/// all-valid re-converges onto `Numeric` too (via `try_column_to_numeric`),
/// so the backend is a function of the gathered content, not the source —
/// the invariant predicate pushdown relies on. Backs `drop_nulls` and the
/// row-gather DataFrame transforms. `Series::gather` keeps the same backend
/// invariant by a different route (`ColumnStorage::take`, which *raises* on an
/// out-of-range index rather than yielding a null cell).
///
/// The one raise a gather itself can produce is the string layout's payload
/// bound: gathering a string column with repeated indices can amplify past
/// `2^31 - 1` payload bytes, and the build refuses with `InvalidOperation`
/// (`StringViewArray::from_strings`'s bound) rather than wrapping an `Int32` total.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::gather_series(
  self : Series,
  idx : ArrayView[Int32],
) -> Series raise @types.DataError {
  let len = self.len()
  match self.storage {
    @column.ColumnStorage::Builtin(_) | @column.ColumnStorage::Dictionary(_) =>
      self.gather_by_rows(self.name, idx)
    @column.ColumnStorage::Numeric(c) => {
      let m = idx.length()
      let mut all_in_bounds = true
      for k in 0..<m {
        let j = idx[k]
        if j < 0 || j >= len {
          all_in_bounds = false
          break
        }
      }
      if all_in_bounds {
        gather_numeric_fast(self.name, c, idx)
      } else {
        self.gather_by_rows(self.name, idx)
      }
    }
    @column.ColumnStorage::Constant(c) =>
      gather_constant(self, c, idx, self.name)
  }
}

///|
/// Gather a column by sentinel row indices: output cell `k` is `s[idx[k]]`
/// when `idx[k] >= 0`, or a null cell when it is `-1` (and for an out-of-range
/// index or a null source slot, which stay abort-free like `gather_series`).
/// The `-1` sentinel is the internal row map `join`'s assembly passes. The
/// result is named `out_name` (so a colliding right column can be suffixed),
/// keeps the source dtype, and is canonical: a `Numeric` source with every
/// row matched takes the all-valid fast path straight onto `Numeric`, while
/// the remaining cases rebuild through `gather_by_rows`. The one raise is the
/// string layout's payload bound, as `gather_series`' — a gathered string
/// column past `2^31 - 1` payload bytes refuses with `InvalidOperation`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::gather_series_opt(
  self : Series,
  idx : FixedArray[Int32],
  out_name : String,
) -> Series raise @types.DataError {
  let len = self.len()
  let m = idx.length()
  let rows = idx.exact_view()
  match self.storage {
    @column.ColumnStorage::Builtin(_) | @column.ColumnStorage::Dictionary(_) =>
      self.gather_by_rows(out_name, rows)
    @column.ColumnStorage::Numeric(c) => {
      let mut all_matched = true
      for k in 0..<m {
        let j = idx[k]
        if j < 0 || j >= len {
          all_matched = false
          break
        }
      }
      if all_matched {
        gather_numeric_fast(out_name, c, rows)
      } else {
        self.gather_by_rows(out_name, rows)
      }
    }
    @column.ColumnStorage::Constant(c) =>
      gather_constant(self, c, rows, out_name)
  }
}
