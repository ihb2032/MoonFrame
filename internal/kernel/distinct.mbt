// The occurrence family of the positional verbs — `unique_counts`,
// `is_first_distinct`, `is_last_distinct` — three readings of one pass
// over the column's key-normalised cells. Total over every dtype (the
// `KeyCell` normalisation `unique` / `group_by` / `join` share: `NaN` one
// bucket, `-0.0` folding into `+0.0`, a null an ordinary value), with
// nulls reporting their own bucket's statistics.

///|
/// Which maps the caller's reading needs — the pass builds only those
/// per-key hash maps over the single `key_cells()` pass (a reading that never
/// consults occurrence counts never maintains them).
priv enum DistinctRead {
  Counts
  FirstAt
  LastAt
}

///|
/// The distinct-count and first/last-occurrence family's shared single
/// pass — occurrence counts and first / last positions per key, keyed by
/// the same `KeyCell` normalisation `unique` / `group_by` use (`NaN` one
/// bucket, `-0.0` folding into `+0.0`, a null an ordinary value). The keys
/// are extracted once via `operand.key_cells()` and the caller's reading
/// names the map(s) to build. Total over every dtype; nulls report
/// their own bucket's statistics (a null cell's count is the null count,
/// and the first null is first-distinct).
fn distinct_pass(
  operand : Series,
  read : DistinctRead,
) -> (
  Array[@series.KeyCell],
  @flat_map.FlatHashMap[@series.KeyCell, Int64],
  @flat_map.FlatHashMap[@series.KeyCell, Int32],
  @flat_map.FlatHashMap[@series.KeyCell, Int32],
) {
  let n = operand.len()
  // Read the key-normalised cells straight off the buffer — no boxed
  // `Scalar` layer between the column and its keys, the same single
  // spelling of "one key cell" `group_by` / `join` / `unique` read.
  let keys = operand.key_cells()
  let count : @flat_map.FlatHashMap[@series.KeyCell, Int64] = @flat_map.FlatHashMap::FlatHashMap([],
  )
  let first_at : @flat_map.FlatHashMap[@series.KeyCell, Int32] = @flat_map.FlatHashMap::FlatHashMap([],
  )
  let last_at : @flat_map.FlatHashMap[@series.KeyCell, Int32] = @flat_map.FlatHashMap::FlatHashMap([],
  )
  let want_counts = read is Counts
  let want_first = read is FirstAt
  let want_last = read is LastAt
  for i in 0..<n {
    let k = keys[i]
    if want_counts {
      ignore(count.set(k, count.get(k).unwrap_or(0L) + 1L))
    }
    if want_first && !first_at.contains(k) {
      ignore(first_at.set(k, i))
    }
    if want_last {
      ignore(last_at.set(k, i))
    }
  }
  (keys, count, first_at, last_at)
}

///|
/// How many times each cell's own value occurs in the column — an `Int`
/// per cell, in order.
fn eval_unique_counts(operand : Series) -> Series {
  let (keys, count, _, _) = distinct_pass(operand, Counts)
  let out : Array[Int64?] = keys.map(k => Some(count.get(k).unwrap_or(0L)))
  @series.Series::from_int_options(operand.name(), out)
}

///|
/// Whether each cell is its value's **first** occurrence — a `Bool` per
/// cell.
fn eval_is_first_distinct(operand : Series) -> Series {
  let (keys, _, first_at, _) = distinct_pass(operand, FirstAt)
  let out : Array[Bool?] = Array::makei(keys.length(), i => {
    Some(first_at.get(keys[i]).unwrap_or(-1) == i)
  })
  @series.Series::from_bool_options(operand.name(), out)
}

///|
/// Whether each cell is its value's **last** occurrence — the trailing
/// mirror of `eval_is_first_distinct`.
fn eval_is_last_distinct(operand : Series) -> Series {
  let (keys, _, _, last_at) = distinct_pass(operand, LastAt)
  let out : Array[Bool?] = Array::makei(keys.length(), i => {
    Some(last_at.get(keys[i]).unwrap_or(-1) == i)
  })
  @series.Series::from_bool_options(operand.name(), out)
}
