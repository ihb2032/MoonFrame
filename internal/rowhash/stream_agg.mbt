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
/// Whether two key-cell arrays are the same key tuple under the canonical
/// key equality (`scalar_key_equal`).
fn stream_cells_equal(
  a : Array[@types.Scalar],
  b : Array[@types.Scalar],
) -> Bool {
  for i in 0..<a.length() {
    if !scalar_key_equal(a[i], b[i]) {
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
/// Find the group a key tuple belongs to, inserting a new group (the next
/// first-appearance id) and copying the tuple's cells when absent.
fn StreamGroups::lookup_or_insert(
  self : StreamGroups,
  cells : Array[@types.Scalar],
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
      self.rep.push(cells.copy())
      self.hashes.push(hash)
      self.slots.unsafe_set(slot, assigned)
      self.ngroups = assigned + 1
      found = assigned
    } else if self.hashes[gid] == hash &&
      stream_cells_equal(cells, self.rep[gid]) {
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
      ignore(self.lookup_or_insert([], HASH_EMPTY))
    }
    return gids
  }
  let hashes = row_hashes(keys, n)
  let scratch : Array[@types.Scalar] = Array::make(
    self.nkeys,
    @types.Scalar::Null,
  )
  for i in 0..<n {
    for ci in 0..<self.nkeys {
      scratch[ci] = @column.storage_get_total(keys[ci].storage(), i)
    }
    gids[i] = self.lookup_or_insert(scratch, hashes.unsafe_get(i))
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
  Sum(@types.Scalar, Array[@types.Scalar])
  Mean(Array[Double], Array[Int64])
  Variance(Bool, Array[Double], Array[Double], Array[Int64], Array[Bool])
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
/// One addition over a sum accumulator's scalar representation: wrapping
/// `Int64` addition, `Double` addition, or exact `Dec128` addition. A cell
/// from an unexpected dtype leaves the accumulator untouched (the schema —
/// and so the column dtype — is fixed by the first batch).
fn add_scalar(acc : @types.Scalar, cell : @types.Scalar) -> @types.Scalar {
  if acc is @types.Scalar::Int(a) {
    if cell is @types.Scalar::Int(b) {
      return @types.Scalar::Int(a + b)
    }
  } else if acc is @types.Scalar::Float(a) {
    if cell is @types.Scalar::Float(b) {
      return @types.Scalar::Float(a + b)
    }
  } else if acc is @types.Scalar::Decimal(a) {
    if cell is @types.Scalar::Decimal(b) {
      return @types.Scalar::Decimal(a.add(b))
    }
  }
  acc
}

///|
/// The widening numeric cell reader the mean and variance accumulators
/// share: `Int` widens to `Double`, `Float` reads directly, and a null (or
/// any other cell) contributes nothing.
fn numeric_double(cell : @types.Scalar) -> Double? {
  if cell is @types.Scalar::Int(v) {
    Some(v.to_double())
  } else if cell is @types.Scalar::Float(v) {
    Some(v)
  } else {
    None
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
          Some({ state: Sum(@types.Scalar::Int(0L), []), })
        @column.ColumnData::F64(_) =>
          Some({ state: Sum(@types.Scalar::Float(0.0), []), })
        @column.ColumnData::Dec(_) =>
          Some({
            state: Sum(@types.Scalar::Decimal(@types.Dec128::zero()), []),
          })
        _ => None
      }
    @series.ReduceOp::Mean =>
      match storage.data() {
        @column.ColumnData::I64(_) if storage.dtype().is_numeric() =>
          Some({ state: Mean([], []), })
        @column.ColumnData::F64(_) => Some({ state: Mean([], []), })
        _ => None
      }
    @series.ReduceOp::Var =>
      match storage.data() {
        @column.ColumnData::I64(_) if storage.dtype().is_numeric() =>
          Some({ state: Variance(false, [], [], [], []), })
        @column.ColumnData::F64(_) =>
          Some({ state: Variance(false, [], [], [], []), })
        _ => None
      }
    @series.ReduceOp::Std =>
      match storage.data() {
        @column.ColumnData::I64(_) if storage.dtype().is_numeric() =>
          Some({ state: Variance(true, [], [], [], []), })
        @column.ColumnData::F64(_) =>
          Some({ state: Variance(true, [], [], [], []), })
        _ => None
      }
    @series.ReduceOp::Median
    | @series.ReduceOp::Quantile(_, _)
    | @series.ReduceOp::NUnique
    | @series.ReduceOp::ArgMin
    | @series.ReduceOp::ArgMax
    | @series.ReduceOp::Mode => None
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
    Sum(zero, sums) => {
      ensure_groups(sums, ngroups, zero)
      for i in 0..<n {
        let cell = @column.storage_get_total(storage, i)
        if cell is @types.Scalar::Null {
          continue
        }
        let g = group_of[i]
        sums[g] = add_scalar(sums[g], cell)
      }
    }
    Mean(sums, counts) => {
      ensure_groups(sums, ngroups, 0.0)
      ensure_groups(counts, ngroups, 0L)
      for i in 0..<n {
        if numeric_double(@column.storage_get_total(storage, i)) is Some(x) {
          let g = group_of[i]
          sums[g] = sums[g] + x
          counts[g] = counts[g] + 1
        }
      }
    }
    Variance(_, means, m2s, counts, saws) => {
      ensure_groups(means, ngroups, 0.0)
      ensure_groups(m2s, ngroups, 0.0)
      ensure_groups(counts, ngroups, 0L)
      ensure_groups(saws, ngroups, false)
      for i in 0..<n {
        if numeric_double(@column.storage_get_total(storage, i)) is Some(x) {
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
}

///|
/// Project one reduced cell per group in group-id order, mirroring the
/// shared reducers' cell and null rules: `count` non-null counts, `sum` the
/// additive identity on an all-null group, `mean` null without present
/// cells, `variance` / `std` null under two present cells with the finite
/// saturation rescue, `min` / `max` null when no non-null non-NaN cell was
/// seen, and `first` / `last` the positional group cell (null included).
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
    Sum(_, sums) =>
      for g in 0..<ngroups {
        cells[g] = sums[g]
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
  }
  cells
}
