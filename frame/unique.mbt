///|
/// Which row of a set of duplicates `DataFrame::unique` keeps. Two rows are
/// duplicates under the same composite
/// `KeyCell` encoding `group_by` / `join` use (a `Float` `NaN` equals `NaN`,
/// `-0.0` folds into `+0.0`, and a **null** cell is an ordinary value).
///
/// - `First` keeps the earliest occurrence of each distinct row;
/// - `Last` keeps the latest;
/// - `None` keeps only rows that have **no** duplicate at all — every row of a
///   duplicated set is dropped.
///
/// The kept rows always come out in ascending original-row order, so the result
/// is deterministic without a sort regardless of strategy.
#derive(Eq, Debug)
pub(all) enum KeepStrategy {
  First
  Last
  None
}

///|
pub extend KeepStrategy with Eq::{equal, not_equal}

///|
pub extend KeepStrategy with Debug::{to_repr}

///|
/// Drop duplicate rows. Two rows are
/// duplicates when every cell is equal under the same composite `KeyCell`
/// encoding `group_by` and `join` use: a `Float`
/// `NaN` equals `NaN`, `-0.0` folds into `+0.0`, and — like a `group_by` key — a
/// **null** cell is an ordinary value, so two rows that are null in the same
/// places (and equal elsewhere) are duplicates.
///
/// `keep` selects which occurrence survives (default `First`): `First` / `Last`
/// keep one representative per distinct row, `None` keeps only rows with no
/// duplicate at all. Result rows keep their **first-appearance** order (`First`),
/// their last-occurrence order (`Last`), or their original order among the
/// survivors (`None`) — always ascending by original row index, so the output
/// is deterministic without a sort. When duplicate rows are dropped, a column
/// that becomes all-valid may converge onto the `Numeric` fast-path backend —
/// exactly as `gather` does, since the backend is a function of the
/// gathered content, not the source; the schema, values, and frame invariants
/// are unchanged.
///
/// `subset` picks the columns whose values form the duplicate key;
/// omitted, every column takes part. The output always carries **all**
/// columns either way — a subset narrows what counts as a duplicate, not what
/// is returned. Like `drop` / `drop_nulls`, each `subset` entry is consulted by
/// its **output name** only and never evaluated: pass bare `col(name)`
/// references — a computed key such as `col(a) + col(b)` resolves to its
/// leftmost column name, not the computed value. An explicitly empty `subset`
/// gives every row the same (empty)
/// key, so `First` / `Last` keep one row and `None` keeps none unless the frame
/// has a single row.
///
/// Raises `ColumnNotFound(name)` on the first `subset` name absent from the
/// frame, reported before any per-row work. With no `subset` the resolution
/// cannot fail — the names come straight from the frame — so the all-columns
/// form still never fails on a valid frame. A frame whose kept set is all of
/// `[0, n)` — every row distinct, so no strategy drops anything — is returned
/// unchanged (the gather would be a no-op), as is a 0-row frame.
pub fn DataFrame::unique(
  self : DataFrame,
  subset? : Array[@expr.Expr],
  keep~ : KeepStrategy = KeepStrategy::First,
) -> DataFrame raise @types.DataError {
  let n = self.nrows()
  let key_cols = match subset {
    None => self.columns
    // Resolve the key columns first, in `subset` order, so an unknown name
    // surfaces as `ColumnNotFound` before any per-row work runs — the shared
    // name-only resolution `drop` / `drop_nulls` also use.
    Some(keys) => self.resolve_subset_columns(keys)
  }
  // Partition the rows by the key columns with the columnar row table: each
  // row's group id is assigned on first appearance, so the kept rows follow
  // from the group membership without a per-row key array.
  let table = @rowhash.RowTable::build_for_grouping(key_cols, n)
  let ng = table.ngroups()
  let group_of = table.group_of_rows()
  let kept : Array[Int32] = []
  match keep {
    // First-appearance dedup: keep the first row index of each group; the
    // representatives are already ascending in first-appearance order.
    KeepStrategy::First => {
      let is_first = FixedArray::make(n, false)
      for gid in 0..<ng {
        is_first.unsafe_set(table.representative(gid), true)
      }
      for i in 0..<n {
        if is_first.unsafe_get(i) {
          kept.push(i)
        }
      }
    }
    // Keep the last occurrence: record the latest row per group, then walk in
    // order and keep `i` where it *is* that latest row — survivors stay
    // ascending by original position.
    KeepStrategy::Last => {
      let last = FixedArray::make(ng, -1)
      for i in 0..<n {
        last.unsafe_set(group_of[i], i)
      }
      let is_last = FixedArray::make(n, false)
      for gid in 0..<ng {
        is_last.unsafe_set(last.unsafe_get(gid), true)
      }
      for i in 0..<n {
        if is_last.unsafe_get(i) {
          kept.push(i)
        }
      }
    }
    // Keep only rows whose group has exactly one row.
    KeepStrategy::None => {
      let counts = FixedArray::make(ng, 0)
      for i in 0..<n {
        let gid = group_of[i]
        counts.unsafe_set(gid, counts.unsafe_get(gid) + 1)
      }
      for i in 0..<n {
        if counts.unsafe_get(group_of[i]) == 1 {
          kept.push(i)
        }
      }
    }
  }
  // Nothing dropped (every row distinct, or a 0-row frame): return `self`
  // rather than rebuild it, mirroring `gather`'s no-op copy.
  if kept.length() == n {
    return self
  }
  // `kept` is a strict subset of `[0, n)` by construction, so the per-column
  // gather is in-bounds with no bounds check (unlike the public `gather`), and
  // the frame is rebuilt directly — no raise from here on. (The verb itself is
  // still fallible: resolving `subset` above can raise `ColumnNotFound`.)
  let new_cols = self.columns.map(c => c.gather_series(kept))
  self.with_same_schema(new_cols, kept.length())
}

///|
/// The shared row-mask driver: one `Bool` cell per row, `true` where the
/// row's composite key — the same row key `unique` / `group_by` partition
/// on — occurs more than once (`duplicated`) or exactly once (`unique`).
/// Total over every frame: the row table partitions the columns directly,
/// with no dtype rules that could fail. The series is named after the
/// predicate that produced it, so a caller collecting both masks into one
/// frame gets distinct columns.
fn DataFrame::duplication_mask(
  self : DataFrame,
  name : String,
  want_duplicated : Bool,
) -> Series {
  let n = self.nrows()
  let table = @rowhash.RowTable::build_for_grouping(self.columns, n)
  let ng = table.ngroups()
  let group_of = table.group_of_rows()
  let counts = FixedArray::make(ng, 0)
  for i in 0..<n {
    let gid = group_of[i]
    counts.unsafe_set(gid, counts.unsafe_get(gid) + 1)
  }
  Series::from_bools(
    name,
    Array::makei(n, i => {
      let occurrences = counts.unsafe_get(group_of[i])
      if want_duplicated {
        occurrences > 1
      } else {
        occurrences == 1
      }
    }),
  )
}

///|
/// A `Bool` cell per row marking rows that duplicate some other row —
/// **every** occurrence of a repeated composite key is `true` (the
/// row-level mask over all columns; there is no per-column spelling).
/// Two rows are duplicates under the same composite
/// `KeyCell` encoding `unique` / `group_by` use. Total — never fails.
pub fn DataFrame::is_duplicated(self : DataFrame) -> Series {
  self.duplication_mask("is_duplicated", true)
}

///|
/// A `Bool` cell per row marking rows with no duplicate — the pointwise
/// complement of `is_duplicated`, sharing its key encoding and total
/// contract.
pub fn DataFrame::is_unique(self : DataFrame) -> Series {
  self.duplication_mask("is_unique", false)
}
