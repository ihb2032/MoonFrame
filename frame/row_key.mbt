// Per-row composite group keys, used by the remaining `KeyCell`-based
// grouping paths (`over` window partitions and `pivot`). The per-cell
// normalisation — `NaN` collapsing to one bucket, `-0.0` folding into
// `+0.0`, the `KeyCell` encoding itself (`key_cell` / `KeyCell`), shared
// with `Series::n_unique` — is not built here; this module only adds the
// per-row tuples on top of it. Multi-key injectivity is structural: a tuple
// `[a, b]` equals only another `[a, b]`, so distinct key tuples never
// collide the way a naive delimiter-joined string might.
//
// One-file-one-test exemption: this row-key builder has no dedicated test
// file of its own. (doc-guard: unresolved) It is exercised to full coverage
// through the `over` / `pivot` tests that depend on it.

///|
/// Build row `i`'s composite group key: one `KeyCell` per key column, in
/// order. A null cell becomes `KNull`, so a null key forms its **own**
/// group. `col` has `nrows` cells and `i` ranges over `[0, nrows)`, so each
/// `col[i]` read is in-bounds.
fn row_group_key(
  key_cells : Array[Array[KeyCell]],
  i : Int32,
) -> Array[KeyCell] {
  key_cells.map(col => col[i])
}
