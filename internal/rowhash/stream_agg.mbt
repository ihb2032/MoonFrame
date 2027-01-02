///|
/// Incremental streaming grouping and per-group aggregation state: the
/// cross-batch half of a grouped reduction.
///
/// A built `RowTable` owns one row range and answers a whole frame; a plan
/// whose input arrives in batches (a flow run feeding an aggregation) needs
/// the same grouping to persist across batches. `StreamGroups` assigns
/// global first-appearance group ids as batches arrive under the same
/// canonical key normalization `RowTable` uses — nulls, folded floats,
/// decimal key parts and nested keys included — keeping each group's
/// representative key cells for the final output. `StreamAgg` keeps one
/// composable reduction's per-group state (count, sum, mean, variance / std,
/// min / max, first / last), updated once per row with the same accumulation
/// order and dtype rules as the shared reducers so the drained cells agree
/// with a whole-frame reduction cell for cell.

///|
/// The open-addressed capacity starts here; it doubles at 2/3 load.
const STREAM_GROUPS_INITIAL_CAPACITY : Int32 = 16

///|
/// Cross-batch grouping state. Group ids follow first appearance across all
/// pushed batches; a key-tuple lookup hashes the new batch's rows with the
/// columnar row hash and confirms a slot hit by comparing the row's cell
/// scalars against the group's stored representative cells under the shared
/// canonical key equality.
pub struct StreamGroups {
  priv nkeys : Int32
  priv mut ngroups : Int32
  priv rep : Array[Array[@types.Scalar]]
  priv hashes : Array[UInt64]
  priv mut slots : FixedArray[Int32]
}

///|
/// A fresh grouping over rows whose keys have `nkeys` columns.
pub fn StreamGroups::new(nkeys : Int32) -> StreamGroups {
  {
    nkeys,
    ngroups: 0,
    rep: [],
    hashes: [],
    slots: FixedArray::make(STREAM_GROUPS_INITIAL_CAPACITY, -1),
  }
}

///|
/// Groups assigned so far — the per-group state arrays' live length.
pub fn StreamGroups::ngroups(self : StreamGroups) -> Int32 {
  self.ngroups
}

///|
/// Whether a cell of a flat column data buffer at `index` is the same key as
/// the scalar `expected` under the canonical key normalization (`I64` riders
/// share one value bucket, floats collapse NaN and signed zero, decimals
/// compare canonical key parts, strings compare decoded text).
fn data_cell_equals_scalar(
  data : @column.ColumnData,
  index : Int32,
  expected : @types.Scalar,
) -> Bool {
  match data {
    @column.ColumnData::I64(a) =>
      match scalar_key_int(expected) {
        Some(v) => a.unsafe_get(index) == v
        None => false
      }
    @column.ColumnData::F64(a) =>
      if expected is @types.Scalar::Float(v) {
        float_key_bits(a.unsafe_get(index)) == float_key_bits(v)
      } else {
        false
      }
    @column.ColumnData::Bool(a) =>
      if expected is @types.Scalar::Bool(v) {
        a.unsafe_get(index) == v
      } else {
        false
      }
    @column.ColumnData::Utf8(a) =>
      if expected is @types.Scalar::String(v) {
        a.get(index) == v
      } else {
        false
      }
    @column.ColumnData::Dec(a) =>
      if expected is @types.Scalar::Decimal(v) {
        decimal_key_equal(a.unsafe_get(index), v)
      } else {
        false
      }
    @column.ColumnData::List(_) | @column.ColumnData::Struct(_) => false
  }
}

///|
/// Whether row `row` of one key column equals the stored representative
/// scalar `expected` under the canonical key equality without materialising
/// the row's scalar cell. Flat dense and dictionary columns compare typed
/// buffers directly; nested columns fall back to the recursive canonical
/// scalar comparison.
fn column_cell_equals_scalar(
  column : @series.Series,
  row : Int32,
  expected : @types.Scalar,
) -> Bool {
  let storage = column.storage()
  let valid = @buffer.Bitmap::is_valid_total(storage.validity(), row)
  if expected is @types.Scalar::Null {
    return !valid
  }
  if !valid {
    return false
  }
  match storage {
    @column.ColumnStorage::Dictionary(d) =>
      data_cell_equals_scalar(
        d.dictionary_data(),
        d.codes().unsafe_get(row),
        expected,
      )
    @column.ColumnStorage::Builtin(_)
    | @column.ColumnStorage::Numeric(_)
    | @column.ColumnStorage::Constant(_) => {
      let data = storage.data()
      match data {
        @column.ColumnData::I64(_)
        | @column.ColumnData::F64(_)
        | @column.ColumnData::Bool(_)
        | @column.ColumnData::Utf8(_)
        | @column.ColumnData::Dec(_) =>
          data_cell_equals_scalar(data, row, expected)
        @column.ColumnData::List(_) | @column.ColumnData::Struct(_) =>
          scalar_key_equal(@column.storage_get_total(storage, row), expected)
      }
    }
  }
}

///|
/// Whether row `row` of the key columns `keys` is the same key tuple as the
/// stored representative `cells` under the canonical key equality.
fn stream_row_equals_cells(
  keys : ArrayView[@series.Series],
  row : Int32,
  cells : Array[@types.Scalar],
) -> Bool {
  for ci in 0..<cells.length() {
    if !column_cell_equals_scalar(keys[ci], row, cells[ci]) {
      return false
    }
  }
  true
}

///|
/// Rebuild the slot array at `capacity` (a power of two) from the stored
/// per-group hashes.
fn StreamGroups::regroup(self : StreamGroups, capacity : Int32) -> Unit {
  let slots = FixedArray::make(capacity, -1)
  let mask = capacity - 1
  let mask_u = mask.reinterpret_as_uint().to_uint64()
  for gid in 0..<self.ngroups {
    let mut slot = (self.hashes[gid] & mask_u).to_int()
    while slots.unsafe_get(slot) >= 0 {
      slot = (slot + 1) & mask
    }
    slots.unsafe_set(slot, gid)
  }
  self.slots = slots
}

///|
/// Find the group row `row` of `keys` belongs to, inserting a new group (the
/// next first-appearance id) and copying the row's key cells into the
/// representative table when absent. A slot hit confirms equality directly
/// against the stored representative cells through the typed column buffers;
/// only a new group materialises scalar cells.
fn StreamGroups::lookup_or_insert_row(
  self : StreamGroups,
  keys : ArrayView[@series.Series],
  row : Int32,
  hash : UInt64,
) -> Int32 {
  if (self.ngroups + 1) * 3 > self.slots.length() * 2 {
    self.regroup(self.slots.length() * 2)
  }
  let mask = self.slots.length() - 1
  let mask_u = mask.reinterpret_as_uint().to_uint64()
  let mut slot = (hash & mask_u).to_int()
  let mut found = -1
  while found < 0 {
    let gid = self.slots.unsafe_get(slot)
    if gid < 0 {
      let assigned = self.ngroups
      let cells : Array[@types.Scalar] = Array::make(
        self.nkeys,
        @types.Scalar::Null,
      )
      for ci in 0..<self.nkeys {
        cells[ci] = @column.storage_get_total(keys[ci].storage(), row)
      }
      self.rep.push(cells)
      self.hashes.push(hash)
      self.slots.unsafe_set(slot, assigned)
      self.ngroups = assigned + 1
      found = assigned
    } else if self.hashes[gid] == hash &&
      stream_row_equals_cells(keys, row, self.rep[gid]) {
      found = gid
    } else {
      slot = (slot + 1) & mask
    }
  }
  found
}

///|
/// Assign each row of one batch its global group id. Row order is the
/// batch's own, and a group's id is fixed the first time its key tuple is
/// seen across the push sequence. An empty key list groups every row into
/// the single grand-total group (created by the first non-empty batch).
pub fn StreamGroups::insert_batch(
  self : StreamGroups,
  keys : ArrayView[@series.Series],
  nrows : Int32,
) -> Array[Int32] {
  let n = if nrows < 0 { 0 } else { nrows }
  let gids : Array[Int32] = Array::make(n, 0)
  if n == 0 {
    return gids
  }
  if self.nkeys == 0 {
    if self.ngroups == 0 {
      ignore(self.lookup_or_insert_row([], 0, HASH_EMPTY))
    }
    return gids
  }
  let hashes = row_hashes(keys, n)
  for i in 0..<n {
    gids[i] = self.lookup_or_insert_row(keys, i, hashes.unsafe_get(i))
  }
  gids
}

///|
/// The representative key cells of column `key_index`, one per group in
/// group-id order — the cells the final key output column is built from.
pub fn StreamGroups::representative_cells(
  self : StreamGroups,
  key_index : Int32,
) -> Array[@types.Scalar] {
  let cells : Array[@types.Scalar] = Array::make(
    self.ngroups,
    @types.Scalar::Null,
  )
  for gid in 0..<self.ngroups {
    cells[gid] = self.rep[gid][key_index]
  }
  cells
}

///|
/// Per-group state of one composable reduction over a batch stream. The
/// variant fixes the op and the physical shape accepted at creation;
/// `push` extends every state array to the current group count before
/// folding a batch's rows, and `finish` projects one cell per group using
/// the same rules as the shared reducers.
pub struct StreamAgg {
  priv state : StreamAggState
}

///|
/// The reduction-specific accumulator arrays. Every array is indexed by the
/// global group id.
priv enum StreamAggState {
  Count(Array[Int64])
  First(Array[@types.Scalar], Array[Bool])
  Last(Array[@types.Scalar])
  Extrema(Bool, Array[@types.Scalar], Array[Bool])
  SumInts(Array[Int64])
  SumFloats(Array[Double])
  SumDecimals(Array[@types.Dec128])
  Mean(Array[Double], Array[Int64])
  Variance(Bool, Array[Double], Array[Double], Array[Int64], Array[Bool])
  // `arg_min` / `arg_max`: want-min flag, best cells, each best cell's
  // group-local row position (`-1` until a non-null non-NaN cell is seen),
  // and each group's row counter (the position the next row takes).
  ArgExtrema(Bool, Array[@types.Scalar], Array[Int64], Array[Int64])
  // `n_unique`: each group's distinct-value count, and the seen
  // (group, value) cells shared across batches.
  NUnique(Array[Int64], @flat_map.FlatHashSet[DistinctKey])
  // `mode`: each group's winning cell, the winner's count (`0` until a
  // candidate appears) and first-occurrence position, each group's row
  // counter, and the (group, value) frequency table.
  Mode(
    Array[@types.Scalar],
    Array[Int64],
    Array[Int64],
    Array[Int64],
    @flat_map.FlatHashMap[DistinctKey, ModeEntry],
  )
  // `median` / `quantile`: the order statistic the window reads, each
  // group's collected present non-NaN values (the inner arrays grow as the
  // stream advances), and each group's saw-NaN flag.
  OrderStatistic(OrderStatKind, Array[Array[Double]], Array[Bool])
}

///|
/// Which order statistic an `OrderStatistic` accumulator answers: the
/// median, or the `q`-th quantile under an interpolation. `Quantile`'s `q`
/// is already inside `[0, 1]` — `StreamAgg::create` declines out-of-range
/// values so the buffered path answers with the reducer's exact error.
priv enum OrderStatKind {
  Median
  Quantile(Double, @series.QuantileInterpolation)
}

///|
/// Grow `arr` to `len` with copies of `fill` (the per-group identity for
/// the state it carries).
fn[T] ensure_groups(arr : Array[T], len : Int32, fill : T) -> Unit {
  while arr.length() < len {
    arr.push(fill)
  }
}

///|
/// Whether a cell is a non-finite-flavoured NaN that `min` / `max` skip:
/// only `Float` and `Decimal` cells can be NaN.
fn is_nan_scalar(cell : @types.Scalar) -> Bool {
  if cell is @types.Scalar::Float(v) {
    v.is_nan()
  } else if cell is @types.Scalar::Decimal(v) {
    v.is_nan()
  } else {
    false
  }
}

///|
/// Whether the column's physical data reads as numeric doubles: an `I64`
/// buffer whose logical dtype is numeric, or an `F64` buffer. The gate the
/// numeric streaming accumulators (mean, variance / std, median, quantile)
/// share, mirroring the eager reducers' numeric gate.
fn stream_numeric_storage(storage : @column.ColumnStorage) -> Bool {
  match storage.data() {
    @column.ColumnData::I64(_) => storage.dtype().is_numeric()
    @column.ColumnData::F64(_) => true
    _ => false
  }
}

///|
/// Create the incremental state for one composable reduction over `column`,
/// or `None` when the op is not one of the streaming ops or the column's
/// physical dtype has no streaming accumulator — the caller then falls back
/// to the whole-frame reduction path with its exact dtype diagnostics.
pub fn StreamAgg::create(
  column : @series.Series,
  op : @series.ReduceOp,
) -> StreamAgg? {
  let storage = column.storage()
  match op {
    @series.ReduceOp::Count => Some({ state: Count([]), })
    @series.ReduceOp::First => Some({ state: First([], []), })
    @series.ReduceOp::Last => Some({ state: Last([]), })
    @series.ReduceOp::Min => Some({ state: Extrema(true, [], []), })
    @series.ReduceOp::Max => Some({ state: Extrema(false, [], []), })
    @series.ReduceOp::Sum =>
      match storage.data() {
        @column.ColumnData::I64(_) if storage.dtype().is_summable() =>
          Some({ state: SumInts([]), })
        @column.ColumnData::F64(_) => Some({ state: SumFloats([]), })
        @column.ColumnData::Dec(_) => Some({ state: SumDecimals([]), })
        _ => None
      }
    @series.ReduceOp::Mean =>
      if stream_numeric_storage(storage) {
        Some({ state: Mean([], []), })
      } else {
        None
      }
    @series.ReduceOp::Var =>
      if stream_numeric_storage(storage) {
        Some({ state: Variance(false, [], [], [], []), })
      } else {
        None
      }
    @series.ReduceOp::Std =>
      if stream_numeric_storage(storage) {
        Some({ state: Variance(true, [], [], [], []), })
      } else {
        None
      }
    @series.ReduceOp::ArgMin => Some({ state: ArgExtrema(true, [], [], []), })
    @series.ReduceOp::ArgMax => Some({ state: ArgExtrema(false, [], [], []), })
    @series.ReduceOp::NUnique =>
      Some({ state: NUnique([], @flat_map.FlatHashSet::FlatHashSet([])), })
    @series.ReduceOp::Mode =>
      Some({
        state: Mode([], [], [], [], @flat_map.FlatHashMap::FlatHashMap([])),
      })
    @series.ReduceOp::Median =>
      if stream_numeric_storage(storage) {
        Some({ state: OrderStatistic(Median, [], []), })
      } else {
        None
      }
    @series.ReduceOp::Quantile(q, interpolation) =>
      if !(q >= 0.0 && q <= 1.0) || !stream_numeric_storage(storage) {
        None
      } else {
        Some({ state: OrderStatistic(Quantile(q, interpolation), [], []), })
      }
  }
}

///|
/// Fold one batch into the accumulators: `group_of[i]` is row `i`'s global
/// group id and `ngroups` the group count after the batch was inserted. The
/// state arrays grow to `ngroups` before the row loop; each op updates its
/// per-group state in batch row order, so consecutive batches accumulate in
/// the same intra-group order as one whole-frame pass.
pub fn StreamAgg::push(
  self : StreamAgg,
  column : @series.Series,
  group_of : ArrayView[Int32],
  ngroups : Int32,
) -> Unit {
  let storage = column.storage()
  let n = column.len()
  match self.state {
    Count(counts) => {
      ensure_groups(counts, ngroups, 0L)
      let validity = storage.validity()
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          counts[g] = counts[g] + 1
        }
      }
    }
    First(cells, seen) => {
      ensure_groups(cells, ngroups, @types.Scalar::Null)
      ensure_groups(seen, ngroups, false)
      for i in 0..<n {
        let g = group_of[i]
        if !seen[g] {
          seen[g] = true
          cells[g] = @column.storage_get_total(storage, i)
        }
      }
    }
    Last(cells) => {
      ensure_groups(cells, ngroups, @types.Scalar::Null)
      for i in 0..<n {
        cells[group_of[i]] = @column.storage_get_total(storage, i)
      }
    }
    Extrema(want_min, best, seen) => {
      ensure_groups(best, ngroups, @types.Scalar::Null)
      ensure_groups(seen, ngroups, false)
      for i in 0..<n {
        let cell = @column.storage_get_total(storage, i)
        if cell is @types.Scalar::Null || is_nan_scalar(cell) {
          continue
        }
        let g = group_of[i]
        if !seen[g] {
          seen[g] = true
          best[g] = cell
        } else {
          let c = @series.cmp_scalar_total(cell, best[g])
          if (want_min && c < 0) || (!want_min && c > 0) {
            best[g] = cell
          }
        }
      }
    }
    SumInts(sums) => {
      ensure_groups(sums, ngroups, 0L)
      let data = stream_i64_data(storage)
      let validity = storage.validity()
      for i in 0..<data.length() {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          sums[g] = sums[g] + data[i]
        }
      }
    }
    SumFloats(sums) => {
      ensure_groups(sums, ngroups, 0.0)
      let data = stream_f64_data(storage)
      let validity = storage.validity()
      for i in 0..<data.length() {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          sums[g] = sums[g] + data[i]
        }
      }
    }
    SumDecimals(sums) => {
      ensure_groups(sums, ngroups, @types.Dec128::zero())
      let data = stream_dec_data(storage)
      let validity = storage.validity()
      for i in 0..<data.length() {
        if @buffer.Bitmap::is_valid_total(validity, i) {
          let g = group_of[i]
          sums[g] = sums[g].add(data[i])
        }
      }
    }
    Mean(sums, counts) => {
      ensure_groups(sums, ngroups, 0.0)
      ensure_groups(counts, ngroups, 0L)
      let validity = storage.validity()
      match stream_numeric_source(storage) {
        Ints(data) =>
          for i in 0..<data.length() {
            if @buffer.Bitmap::is_valid_total(validity, i) {
              let g = group_of[i]
              sums[g] = sums[g] + data[i].to_double()
              counts[g] = counts[g] + 1
            }
          }
        Floats(data) =>
          for i in 0..<data.length() {
            if @buffer.Bitmap::is_valid_total(validity, i) {
              let g = group_of[i]
              sums[g] = sums[g] + data[i]
              counts[g] = counts[g] + 1
            }
          }
      }
    }
    Variance(_, means, m2s, counts, saws) => {
      ensure_groups(means, ngroups, 0.0)
      ensure_groups(m2s, ngroups, 0.0)
      ensure_groups(counts, ngroups, 0L)
      ensure_groups(saws, ngroups, false)
      let validity = storage.validity()
      match stream_numeric_source(storage) {
        Ints(data) =>
          for i in 0..<data.length() {
            if @buffer.Bitmap::is_valid_total(validity, i) {
              let x = data[i].to_double()
              let g = group_of[i]
              let cnt = counts[g] + 1
              counts[g] = cnt
              saws[g] = saws[g] || x.is_nan() || x.is_inf()
              let delta = x - means[g]
              let mean = means[g] + delta / cnt.to_double()
              means[g] = mean
              m2s[g] = m2s[g] + delta * (x - mean)
            }
          }
        Floats(data) =>
          for i in 0..<data.length() {
            if @buffer.Bitmap::is_valid_total(validity, i) {
              let x = data[i]
              let g = group_of[i]
              let cnt = counts[g] + 1
              counts[g] = cnt
              saws[g] = saws[g] || x.is_nan() || x.is_inf()
              let delta = x - means[g]
              let mean = means[g] + delta / cnt.to_double()
              means[g] = mean
              m2s[g] = m2s[g] + delta * (x - mean)
            }
          }
      }
    }
    ArgExtrema(want_min, best, best_ks, row_counts) => {
      ensure_groups(best, ngroups, @types.Scalar::Null)
      ensure_groups(best_ks, ngroups, -1L)
      ensure_groups(row_counts, ngroups, 0L)
      for i in 0..<n {
        let g = group_of[i]
        let k = row_counts[g]
        row_counts[g] = k + 1
        let cell = @column.storage_get_total(storage, i)
        if cell is @types.Scalar::Null || is_nan_scalar(cell) {
          continue
        }
        if best_ks[g] < 0 {
          best[g] = cell
          best_ks[g] = k
        } else {
          let c = @series.cmp_scalar_total(cell, best[g])
          if (want_min && c < 0) || (!want_min && c > 0) {
            best[g] = cell
            best_ks[g] = k
          }
        }
      }
    }
    NUnique(counts, seen) => {
      ensure_groups(counts, ngroups, 0L)
      for i in 0..<n {
        let g = group_of[i]
        let key = DistinctKey::{
          gid: g,
          cell: @column.storage_get_total(storage, i),
        }
        if !seen.contains(key) {
          ignore(seen.insert(key))
          counts[g] = counts[g] + 1
        }
      }
    }
    Mode(best_cells, best_counts, best_first_ks, row_counts, table) => {
      ensure_groups(best_cells, ngroups, @types.Scalar::Null)
      ensure_groups(best_counts, ngroups, 0L)
      ensure_groups(best_first_ks, ngroups, 0L)
      ensure_groups(row_counts, ngroups, 0L)
      for i in 0..<n {
        let g = group_of[i]
        let k = row_counts[g]
        row_counts[g] = k + 1
        let cell = @column.storage_get_total(storage, i)
        if cell is @types.Scalar::Null {
          continue
        }
        let key = DistinctKey::{ gid: g, cell, }
        let entry = match table.get(key) {
          Some(entry) =>
            ModeEntry::{
              count: entry.count + 1,
              first_k: entry.first_k,
              cell: entry.cell,
            }
          None => ModeEntry::{ count: 1L, first_k: k, cell, }
        }
        ignore(table.set(key, entry))
        if entry.count > best_counts[g] ||
          (entry.count == best_counts[g] && entry.first_k < best_first_ks[g]) {
          best_counts[g] = entry.count
          best_first_ks[g] = entry.first_k
          best_cells[g] = entry.cell
        }
      }
    }
    OrderStatistic(_, values, saw_nans) => {
      ensure_groups(saw_nans, ngroups, false)
      while values.length() < ngroups {
        values.push([])
      }
      let validity = storage.validity()
      match stream_numeric_source(storage) {
        Ints(data) =>
          for i in 0..<data.length() {
            if @buffer.Bitmap::is_valid_total(validity, i) {
              // An `Int` widens to a finite `Double`, so it is never a NaN.
              values[group_of[i]].push(data[i].to_double())
            }
          }
        Floats(data) =>
          for i in 0..<data.length() {
            if @buffer.Bitmap::is_valid_total(validity, i) {
              let x = data[i]
              let g = group_of[i]
              if x.is_nan() {
                saw_nans[g] = true
              } else {
                values[g].push(x)
              }
            }
          }
      }
    }
  }
}

///|
/// Project one reduced cell per group in group-id order, mirroring the
/// shared reducers' cell and null rules: `count` non-null counts, `sum` the
/// additive identity on an all-null group, `mean` null without present
/// cells, `variance` / `std` null under two present cells with the finite
/// saturation rescue, `min` / `max` null when no non-null non-NaN cell was
/// seen, `first` / `last` the positional group cell (null included),
/// `arg_min` / `arg_max` the group-local position of the first extremum
/// (null when no non-null non-NaN cell was seen), `n_unique` the distinct
/// count over the canonical cell keys (a null row is one distinct value),
/// `mode` the most frequent first-appearing cell (null without a
/// candidate), and `median` / `quantile` the order statistic of the
/// collected present values under the shared reducers' rule (a seen `NaN`
/// propagates, no present value is null).
pub fn StreamAgg::finish(
  self : StreamAgg,
  ngroups : Int32,
) -> Array[@types.Scalar] {
  let cells : Array[@types.Scalar] = Array::make(ngroups, @types.Scalar::Null)
  match self.state {
    Count(counts) => {
      ensure_groups(counts, ngroups, 0L)
      for g in 0..<ngroups {
        cells[g] = @types.Scalar::Int(counts[g])
      }
    }
    First(cells_in, _) =>
      for g in 0..<ngroups {
        cells[g] = cells_in[g]
      }
    Last(cells_in) =>
      for g in 0..<ngroups {
        cells[g] = cells_in[g]
      }
    Extrema(_, best, seen) =>
      for g in 0..<ngroups {
        if seen[g] {
          cells[g] = best[g]
        }
      }
    SumInts(sums) =>
      for g in 0..<ngroups {
        cells[g] = @types.Scalar::Int(sums[g])
      }
    SumFloats(sums) =>
      for g in 0..<ngroups {
        cells[g] = @types.Scalar::Float(sums[g])
      }
    SumDecimals(sums) =>
      for g in 0..<ngroups {
        cells[g] = @types.Scalar::Decimal(sums[g])
      }
    Mean(sums, counts) =>
      for g in 0..<ngroups {
        let cnt = counts[g]
        if cnt > 0 {
          cells[g] = @types.Scalar::Float(sums[g] / cnt.to_double())
        }
      }
    Variance(want_std, _, m2s, counts, saws) =>
      for g in 0..<ngroups {
        let cnt = counts[g]
        if cnt >= 2 {
          let raw = m2s[g]
          let m2 = if !saws[g] && !(raw >= 0.0) {
            @double.infinity
          } else {
            raw
          }
          let variance = m2 / (cnt - 1).to_double()
          cells[g] = @types.Scalar::Float(
            if want_std {
              variance.sqrt()
            } else {
              variance
            },
          )
        }
      }
    ArgExtrema(_, _, best_ks, _) =>
      for g in 0..<ngroups {
        if best_ks[g] >= 0 {
          cells[g] = @types.Scalar::Int(best_ks[g])
        }
      }
    NUnique(counts, _) => {
      ensure_groups(counts, ngroups, 0L)
      for g in 0..<ngroups {
        cells[g] = @types.Scalar::Int(counts[g])
      }
    }
    Mode(best_cells, best_counts, _, _, _) =>
      for g in 0..<ngroups {
        if best_counts[g] > 0 {
          cells[g] = best_cells[g]
        }
      }
    OrderStatistic(kind, values, saw_nans) =>
      for g in 0..<ngroups {
        let vals = values[g]
        cells[g] = match kind {
          Median => @series.median_cell(vals, saw_nans[g])
          Quantile(q, interpolation) =>
            @series.quantile_cell(vals, saw_nans[g], q, interpolation)
        }
      }
  }
  cells
}
