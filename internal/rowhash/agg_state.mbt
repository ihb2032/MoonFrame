///|
/// In-place streaming aggregation state for grouped reductions.
///
/// When the reduction is composable over a column (`count`, `sum`, `mean`,
/// `min`, `max`, `variance`, `std`, `first`, `last`) and the column's flat
/// buffer fits the fast state, `stream_aggregate` walks the source rows once,
/// indexes each row's group via the row table's `group_of` vector and updates
/// one flat per-group state array — never materialising the group member
/// lists. It returns `None` for reductions that need the whole group (median,
/// quantile, mode, n-unique, arg-min / arg-max) or for physical shapes the
/// streaming state does not cover (nested `min`/`max`, non-numeric
/// `sum`/`mean`/`variance`), leaving the caller's per-group reducer path to
/// answer with the identical semantics.
///
/// The arithmetic mirrors the shared reduction kernel cell for cell (the same
/// left-to-right accumulation, NaN propagation or skip, decimal addition and
/// Welford updates), so streaming and windowed results agree bit for bit.

///|
const NO_ROW : Int32 = -1

///|
/// Build one `Scalar` per group from per-group representative row indices
/// (`-1` means no representative / null cell), lifting through `scalar_of` so
/// `I64` riders (`Date`, `Timestamp`, `Duration`) keep their dtype.
fn cells_at_rows(
  storage : @column.ColumnStorage,
  rows : FixedArray[Int32],
) -> Array[@types.Scalar] {
  let ng = rows.length()
  let cells : Array[@types.Scalar] = Array::make(ng, @types.Scalar::Null)
  let dtype = storage.dtype()
  let data = storage.data()
  for g in 0..<ng {
    let row = rows.unsafe_get(g)
    if row >= 0 {
      cells.unsafe_set(g, @column.scalar_of(dtype, data, row))
    }
  }
  cells
}

///|
/// Count each group's present rows (`count`, total over every dtype).
fn stream_count(
  storage : @column.ColumnStorage,
  group_of : ArrayView[Int32],
  nrows : Int32,
  ng : Int32,
) -> Array[@types.Scalar] {
  let validity = storage.validity()
  let counts = FixedArray::make(ng, 0)
  for i in 0..<nrows {
    if @buffer.Bitmap::is_valid_total(validity, i) {
      let g = group_of[i]
      counts.unsafe_set(g, counts.unsafe_get(g) + 1)
    }
  }
  let cells : Array[@types.Scalar] = Array::make(ng, @types.Scalar::Null)
  for g in 0..<ng {
    cells.unsafe_set(g, @types.Scalar::Int(counts.unsafe_get(g).to_int64()))
  }
  cells
}

///|
/// First or last row of each group (`first` / `last` are positional: the
/// first / last *row*'s cell, null when that row is null).
fn stream_first_last(
  storage : @column.ColumnStorage,
  group_of : ArrayView[Int32],
  nrows : Int32,
  ng : Int32,
  want_first : Bool,
) -> Array[@types.Scalar] {
  let picked = FixedArray::make(ng, NO_ROW)
  for i in 0..<nrows {
    let g = group_of[i]
    if want_first {
      if picked.unsafe_get(g) < 0 {
        picked.unsafe_set(g, i)
      }
    } else {
      picked.unsafe_set(g, i)
    }
  }
  let cells : Array[@types.Scalar] = Array::make(ng, @types.Scalar::Null)
  for g in 0..<ng {
    let row = picked.unsafe_get(g)
    if row >= 0 {
      cells.unsafe_set(g, @column.storage_get_total(storage, row))
    }
  }
  cells
}

///|
/// Streaming `min` / `max` for the flat physical types, with the shared
/// rules: nulls skipped, `Float` / `Decimal` NaN skipped, `Bool` ordered
/// `false < true`, `String` lexicographically, `Decimal` by its total order,
/// and `I64` riders lifted through `scalar_of`. Nested columns return `None`
/// and take the caller's `cmp_scalar_total` reducer instead.
fn stream_extremum(
  storage : @column.ColumnStorage,
  group_of : ArrayView[Int32],
  nrows : Int32,
  ng : Int32,
  want_min : Bool,
) -> Array[@types.Scalar]? {
  let validity = storage.validity()
  let best = FixedArray::make(ng, NO_ROW)
  match storage.data() {
    @column.ColumnData::I64(a) => {
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          let cur = best.unsafe_get(g)
          if cur < 0 || (if want_min { a[i] < a[cur] } else { a[i] > a[cur] }) {
            best.unsafe_set(g, i)
          }
        }
      }
      Some(cells_at_rows(storage, best))
    }
    @column.ColumnData::F64(a) => {
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) && !a[i].is_nan() {
          let g = group_of[i]
          let cur = best.unsafe_get(g)
          if cur < 0 || (if want_min { a[i] < a[cur] } else { a[i] > a[cur] }) {
            best.unsafe_set(g, i)
          }
        }
      }
      Some(cells_at_rows(storage, best))
    }
    @column.ColumnData::Bool(a) => {
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          let cur = best.unsafe_get(g)
          if cur < 0 ||
            (if want_min { !a[i] && a[cur] } else { a[i] && !a[cur] }) {
            best.unsafe_set(g, i)
          }
        }
      }
      Some(cells_at_rows(storage, best))
    }
    @column.ColumnData::Utf8(a) => {
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          let cur = best.unsafe_get(g)
          if cur < 0 {
            best.unsafe_set(g, i)
          } else {
            let c = @text.compare_string_lex(a.get(i), a.get(cur))
            if want_min {
              if c < 0 {
                best.unsafe_set(g, i)
              }
            } else if c > 0 {
              best.unsafe_set(g, i)
            }
          }
        }
      }
      Some(cells_at_rows(storage, best))
    }
    @column.ColumnData::Dec(a) => {
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) && !a[i].is_nan() {
          let g = group_of[i]
          let cur = best.unsafe_get(g)
          if cur < 0 {
            best.unsafe_set(g, i)
          } else {
            let c = a[i].cmp_total(a[cur])
            if want_min {
              if c < 0 {
                best.unsafe_set(g, i)
              }
            } else if c > 0 {
              best.unsafe_set(g, i)
            }
          }
        }
      }
      Some(cells_at_rows(storage, best))
    }
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => None
  }
}

///|
/// Streaming `sum`: exact wrapping `Int64` sum for `Int`, `Double` sum for
/// `Float`, exact decimal addition for `Decimal`; every other column returns
/// `None` so the caller's `reducer_for` raises its `TypeMismatch`.
fn stream_sum(
  storage : @column.ColumnStorage,
  group_of : ArrayView[Int32],
  nrows : Int32,
  ng : Int32,
) -> Array[@types.Scalar]? {
  let validity = storage.validity()
  match storage.data() {
    @column.ColumnData::I64(a) => {
      if !storage.dtype().is_summable() {
        return None
      }
      let sums = FixedArray::make(ng, 0L)
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          sums.unsafe_set(g, sums.unsafe_get(g) + a[i])
        }
      }
      let cells : Array[@types.Scalar] = Array::make(ng, @types.Scalar::Null)
      for g in 0..<ng {
        cells.unsafe_set(g, @types.Scalar::Int(sums.unsafe_get(g)))
      }
      Some(cells)
    }
    @column.ColumnData::F64(a) => {
      let sums = FixedArray::make(ng, 0.0)
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          sums.unsafe_set(g, sums.unsafe_get(g) + a[i])
        }
      }
      let cells : Array[@types.Scalar] = Array::make(ng, @types.Scalar::Null)
      for g in 0..<ng {
        cells.unsafe_set(g, @types.Scalar::Float(sums.unsafe_get(g)))
      }
      Some(cells)
    }
    @column.ColumnData::Dec(a) => {
      let sums = FixedArray::make(ng, @types.Dec128::zero())
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          sums.unsafe_set(g, sums.unsafe_get(g).add(a[i]))
        }
      }
      let cells : Array[@types.Scalar] = Array::make(ng, @types.Scalar::Null)
      for g in 0..<ng {
        cells.unsafe_set(g, @types.Scalar::Decimal(sums.unsafe_get(g)))
      }
      Some(cells)
    }
    @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => None
  }
}

///|
/// Streaming `mean`: `Int` widens to `Double` before summing (`Int64`
/// cannot wrap), `Float` sums directly, an empty / all-null group is null and
/// `NaN` propagates. Non-numeric columns return `None` so `reducer_for`
/// raises its `TypeMismatch`.
fn stream_mean(
  storage : @column.ColumnStorage,
  group_of : ArrayView[Int32],
  nrows : Int32,
  ng : Int32,
) -> Array[@types.Scalar]? {
  let validity = storage.validity()
  match storage.data() {
    @column.ColumnData::I64(a) => {
      if !storage.dtype().is_summable() {
        return None
      }
      let sums = FixedArray::make(ng, 0.0)
      let counts = FixedArray::make(ng, 0)
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          sums.unsafe_set(g, sums.unsafe_get(g) + a[i].to_double())
          counts.unsafe_set(g, counts.unsafe_get(g) + 1)
        }
      }
      let cells : Array[@types.Scalar] = Array::make(ng, @types.Scalar::Null)
      for g in 0..<ng {
        let cnt = counts.unsafe_get(g)
        if cnt > 0 {
          cells.unsafe_set(
            g,
            @types.Scalar::Float(sums.unsafe_get(g) / cnt.to_double()),
          )
        }
      }
      Some(cells)
    }
    @column.ColumnData::F64(a) => {
      let sums = FixedArray::make(ng, 0.0)
      let counts = FixedArray::make(ng, 0)
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          sums.unsafe_set(g, sums.unsafe_get(g) + a[i])
          counts.unsafe_set(g, counts.unsafe_get(g) + 1)
        }
      }
      let cells : Array[@types.Scalar] = Array::make(ng, @types.Scalar::Null)
      for g in 0..<ng {
        let cnt = counts.unsafe_get(g)
        if cnt > 0 {
          cells.unsafe_set(
            g,
            @types.Scalar::Float(sums.unsafe_get(g) / cnt.to_double()),
          )
        }
      }
      Some(cells)
    }
    @column.ColumnData::Dec(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => None
  }
}

///|
/// Turn the per-group Welford state into the `variance` / `std` cells: fewer
/// than two present cells is null, otherwise `m2 / (cnt - 1)` (square-rooted
/// for `std`) with the shared finite-input saturation rescue, so a finite
/// variance beyond `Double`'s range reads `+inf` rather than a `NaN` or a
/// negative value.
fn variance_cells(
  ng : Int32,
  counts : FixedArray[Int32],
  m2s : FixedArray[Double],
  saws : FixedArray[Bool],
  want_std : Bool,
) -> Array[@types.Scalar] {
  let cells : Array[@types.Scalar] = Array::make(ng, @types.Scalar::Null)
  for g in 0..<ng {
    let cnt = counts.unsafe_get(g)
    if cnt >= 2 {
      let raw = m2s.unsafe_get(g)
      let m2 = if !saws.unsafe_get(g) && !(raw >= 0.0) {
        @double.infinity
      } else {
        raw
      }
      let variance = m2 / (cnt - 1).to_double()
      cells.unsafe_set(
        g,
        @types.Scalar::Float(if want_std { variance.sqrt() } else { variance }),
      )
    }
  }
  cells
}

///|
/// Streaming sample variance / standard deviation (`ddof = 1`) over `Int`
/// (widened to `Double`) and `Float` columns, one Welford update per present
/// row exactly in the shared fold's order. Non-numeric and decimal columns
/// return `None` so the caller's `reducer_for` raises its `TypeMismatch`.
fn stream_variance(
  storage : @column.ColumnStorage,
  group_of : ArrayView[Int32],
  nrows : Int32,
  ng : Int32,
  want_std : Bool,
) -> Array[@types.Scalar]? {
  let validity = storage.validity()
  match storage.data() {
    @column.ColumnData::I64(a) => {
      if !storage.dtype().is_summable() {
        return None
      }
      let counts = FixedArray::make(ng, 0)
      let means = FixedArray::make(ng, 0.0)
      let m2s = FixedArray::make(ng, 0.0)
      let saws = FixedArray::make(ng, false)
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          let x = a[i].to_double()
          let cnt = counts.unsafe_get(g) + 1
          counts.unsafe_set(g, cnt)
          saws.unsafe_set(g, saws.unsafe_get(g) || x.is_nan() || x.is_inf())
          let delta = x - means.unsafe_get(g)
          let mean = means.unsafe_get(g) + delta / cnt.to_double()
          means.unsafe_set(g, mean)
          m2s.unsafe_set(g, m2s.unsafe_get(g) + delta * (x - mean))
        }
      }
      Some(variance_cells(ng, counts, m2s, saws, want_std))
    }
    @column.ColumnData::F64(a) => {
      let counts = FixedArray::make(ng, 0)
      let means = FixedArray::make(ng, 0.0)
      let m2s = FixedArray::make(ng, 0.0)
      let saws = FixedArray::make(ng, false)
      for i in 0..<nrows {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          let x = a[i]
          let cnt = counts.unsafe_get(g) + 1
          counts.unsafe_set(g, cnt)
          saws.unsafe_set(g, saws.unsafe_get(g) || x.is_nan() || x.is_inf())
          let delta = x - means.unsafe_get(g)
          let mean = means.unsafe_get(g) + delta / cnt.to_double()
          means.unsafe_set(g, mean)
          m2s.unsafe_set(g, m2s.unsafe_get(g) + delta * (x - mean))
        }
      }
      Some(variance_cells(ng, counts, m2s, saws, want_std))
    }
    @column.ColumnData::Dec(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => None
  }
}

///|
/// Try to compute a grouped reduction over `column` straight from the row
/// table's `group_of` vector, returning one `Scalar` per group. `Some` means
/// the composable streaming state handled the op and dtype; `None` leaves the
/// reduction to the caller's per-group reducer (whole-group statistics and
/// unsupported physical shapes).
pub fn stream_aggregate(
  column : @series.Series,
  table : RowTable,
  op : @series.ReduceOp,
) -> Array[@types.Scalar]? {
  let storage = column.storage()
  let nrows = table.nrows()
  let ng = table.ngroups()
  let group_of = table.group_of_rows()
  match op {
    @series.ReduceOp::Count => Some(stream_count(storage, group_of, nrows, ng))
    @series.ReduceOp::First =>
      Some(stream_first_last(storage, group_of, nrows, ng, true))
    @series.ReduceOp::Last =>
      Some(stream_first_last(storage, group_of, nrows, ng, false))
    @series.ReduceOp::Min => stream_extremum(storage, group_of, nrows, ng, true)
    @series.ReduceOp::Max =>
      stream_extremum(storage, group_of, nrows, ng, false)
    @series.ReduceOp::Sum => stream_sum(storage, group_of, nrows, ng)
    @series.ReduceOp::Mean => stream_mean(storage, group_of, nrows, ng)
    @series.ReduceOp::Var =>
      stream_variance(storage, group_of, nrows, ng, false)
    @series.ReduceOp::Std => stream_variance(storage, group_of, nrows, ng, true)
    @series.ReduceOp::Median
    | @series.ReduceOp::Quantile(_, _)
    | @series.ReduceOp::NUnique
    | @series.ReduceOp::ArgMin
    | @series.ReduceOp::ArgMax
    | @series.ReduceOp::Mode => None
  }
}
