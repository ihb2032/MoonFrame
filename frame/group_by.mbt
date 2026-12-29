///|
/// A `DataFrame` partitioned into groups by one or more key expressions,
/// produced by `DataFrame::group_by` and consumed by `agg`. The fields are
/// `priv` (private to this package); the only way to build one is
/// `group_by`, which guarantees every stored row index is in
/// `[0, source.nrows())` and every group is non-empty. External code cannot
/// reach the live `key_columns` / `groups` arrays, so a handle cannot be
/// mutated out of those invariants; `agg` additionally rejects an
/// out-of-range handle with `InvalidOperation`.
///
///   * `source` — the frame being grouped (its columns back every
///     aggregation).
///   * `key_columns` — the materialised key columns, one per key
///     expression in the order passed to `group_by`, each already named by
///     the expression's output name (alias, else leftmost column reference,
///     else `"literal"`) and carrying its evaluated dtype and backend. They
///     head the `agg` output in this order; `agg` gathers one representative
///     cell per group from them.
///   * `table` — the row table partitioning every source row into its group
///     in first-appearance order (its per-row group ids back the streaming
///     aggregation accumulators).
///   * `groups` — the SoA member chains of those groups: first-appearance
///     group order, each group's rows in ascending order.
pub struct GroupedDataFrame {
  priv source : DataFrame
  priv key_columns : Array[Series]
  priv table : @rowhash.RowTable
  priv groups : @rowhash.GroupIndex
}

///|
/// Partition `self` into groups by the `keys` expressions — MoonFrame's
/// single `group_by` verb. Rows sharing the same key tuple land in the
/// same group; group order is **first appearance**, so the result is
/// deterministic and snapshot-stable without a sort.
///
/// Each key is an arbitrary expression, evaluated over the whole frame
/// under the evaluator's shared rules, exactly like a `sort` key: a bare
/// `col("region")` groups by an existing column, a derived key such as
/// `(col("a") + col("b"))` groups by the computed value, and a key that
/// reduces to a single cell (a literal, or an aggregation like
/// `col("x").sum()`) broadcasts over the frame — every row shares it, so it
/// collapses the frame into one group. The materialised key columns head
/// the `agg` output, each named by its expression's output name (alias,
/// else leftmost column reference, else `"literal"`) and keeping its
/// evaluated dtype.
///
/// Group identity is the row's columnar key cells under the row table's
/// canonical cell normalization (the same one `join` keys on), so:
///   * a `Float` `NaN` collapses into one group — `NaN` compares equal
///     for grouping (the same rule `join` keys on);
///     `-0.0` and `+0.0` likewise share a group;
///   * a **null** key cell forms its **own** group rather than being
///     dropped — the deliberate semantic difference from `join`, where a
///     null key matches nothing (`null != null`).
///
/// `keys` may hold one expression (`group_by([col("region")])`) or several
/// (`group_by([col("region"), col("product")])`). An empty `keys` list
/// places every row in a single group (a grand-total partition); a 0-row
/// frame yields zero groups regardless of `keys`.
///
/// Raises:
/// - `ColumnNotFound(name)` — a key expression references an absent column.
///   Reported on the first offending key, in `keys` order.
/// - `TypeMismatch(...)` — a key expression's dtypes don't unify. Reported
///   on the first offending key, in `keys` order.
/// - `LengthMismatch` — a key is neither frame-tall nor length-1, which only a
///   `lit_series` or a `map_batches` closure can produce (the shared length
///   contract). Reported on the first such key.
/// - `DuplicateColumn(name)` — two keys produce the same output name (which
///   would otherwise have `agg` emit two identically-named key columns and
///   fail late with a confusing collision). Reported at the second such
///   key, in `keys` order — mirroring `select`'s per-expression seen-check,
///   and after that key's own evaluation, so an evaluation error there wins
///   over the collision.
pub fn DataFrame::group_by(
  self : DataFrame,
  keys : Array[@expr.Expr],
) -> GroupedDataFrame raise @types.DataError {
  // Materialise each key expression into a key column, the route `pivot`
  // shares (`materialize_key_columns`): evaluate over the whole frame,
  // broadcast a length-1 (literal / aggregation) key up to frame height,
  // name by the expression's output name, and reject a name produced twice
  // — before `agg` could build two same-named key columns. Evaluation
  // raises `ColumnNotFound` / `TypeMismatch` / `LengthMismatch` on the
  // first offending key (in `keys` order); the seen-check raises
  // `DuplicateColumn` at the repeat, after that key's own evaluation (so
  // an evaluation error there surfaces first).
  let n = self.nrows()
  let scope = identity_scope(n)
  let key_columns = materialize_key_columns(keys, self, n, scope)
  // Partition the rows by the key columns with the columnar row table: the
  // first-appearance group ids stay on the table, and the SoA group chains
  // describe each group's ascending rows without per-group arrays.
  let table = @rowhash.RowTable::build_for_grouping(key_columns, n)
  let groups = table.group_index()
  { source: self, key_columns, table, groups, }
}
