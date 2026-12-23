// The ranking selections — `top_k` / `bottom_k`: the `k` rows at one
// end of a `by` ordering, taken through the sort kernel rather than a
// partial-selection algorithm. Each is literally `sort` under the ranking
// direction with nulls pinned last, then `head(k)` — so the result order
// is deterministic by construction (the sorted order, ties stable in
// input order), and every rule the sort kernel
// documents (expression keys evaluated over the frame, dtype unification,
// `NaN` by the total order) applies verbatim.
//
// Nulls always rank last, at both ends and under `reverse` — non-null
// elements are always preferred. A `Float` `NaN` is a value, not a
// placement decision, and the total order places it larger than every
// other value: it ranks among the largest, so `top_k` surfaces a
// NaN-holding row ahead of every finite one (and `bottom_k` reaches NaNs
// only past them). A `k` past the row count
// saturates (the whole frame in sorted order, `head`'s clamp); `k = 0` is
// the empty frame; a negative `k` or an empty `by` `raise`s
// `InvalidOperation`, the one place the composition would otherwise be
// nonsense (`head(-n)`'s drop-from-the-far-end reading).

///|
/// The shared ranking window: the first `k` rows of `self` sorted by `by`
/// under `descending`, nulls pinned last. The keys arrive as a borrowed
/// view — the window reads them once (emptiness, then the sort's key
/// tuples) and never retains the caller's array.
fn DataFrame::rank_window(
  self : DataFrame,
  k : Int32,
  by : ArrayView[@expr.Expr],
  descending : Bool,
) -> DataFrame raise @types.DataError {
  if k < 0 {
    raise @types.DataError::InvalidOperation(
      "top_k / bottom_k need a non-negative k",
    )
  }
  if by.is_empty() {
    raise @types.DataError::InvalidOperation(
      "top_k / bottom_k need at least one ranking key",
    )
  }
  // The same key pipeline as `sort`: evaluate and broadcast each key once,
  // resolve it to its typed `SortKey` with nulls pinned last, then take the
  // first `k` rows of that stable order through the bounded top-k heap.
  let n = self.nrows()
  let scope = identity_scope(n)
  let sort_keys = by.map(e => {
    let column = @kernel.broadcast_series(eval_expr(e, self, scope), n)
    column.build_sort_key(descending, true)
  })
  let perm = @series.sort_keys_top_k(sort_keys, n, k)
  self.gather(perm)
}

///|
/// The `k` rows largest under `by`, in sorted
/// order — largest first. `reverse~` flips which end "top" names: the `k`
/// smallest, smallest first. Null-containing rows rank last at either end
/// and only surface when `k` reaches past the non-null rows.
pub fn DataFrame::top_k(
  self : DataFrame,
  k : Int32,
  by~ : Array[@expr.Expr],
  reverse~ : Bool = false,
) -> DataFrame raise @types.DataError {
  self.rank_window(k, by.exact_view(), !reverse)
}

///|
/// The `k` rows smallest under `by`, in
/// sorted order — smallest first. `reverse~` flips the end: the `k` largest,
/// largest first. The null and saturation rules mirror `top_k`.
pub fn DataFrame::bottom_k(
  self : DataFrame,
  k : Int32,
  by~ : Array[@expr.Expr],
  reverse~ : Bool = false,
) -> DataFrame raise @types.DataError {
  self.rank_window(k, by.exact_view(), reverse)
}
