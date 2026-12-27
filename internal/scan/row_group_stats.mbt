///|
/// Whether a pushed-down predicate may evaluate true for at least one row of
/// a row group with the given per-column statistics (`(name, min, max,
/// null_count)`, missing bounds `None`) and `rows` rows. Conservative:
/// unsupported predicates, dtypes and missing statistics answer `true`, so
/// a `false` result is the only answer that lets a columnar scan skip the
/// group outright.
pub fn row_group_may_match(
  predicate : @expr.Expr,
  stats : Array[(String, @types.Scalar?, @types.Scalar?, Int64?)],
  rows : Int64,
) -> Bool {
  let owned = stats.copy()
  predicate.may_match_group_stats(owned, rows)
}
