// Whitebox tests for `GroupedDataFrame`. Its fields are `priv`, so a
// corrupted handle can only be planted from inside the package — exactly the
// internal-bug case `agg`'s re-validation guards against, raising
// `InvalidOperation` rather than letting a fold abort on a bad handle.

///|
test "agg rejects an in-package-corrupted groups handle" {
  let base = DataFrame::DataFrame([
    @series.Series::from_strings("region", ["east", "west", "east"]),
    @series.Series::from_ints("quantity", [10, 5, 2]),
  ])
  let good = base.group_by([@expr.col("region")])
  // An empty group chain.
  let emptied = GroupedDataFrame::{
    source: good.source,
    key_columns: good.key_columns,
    table: good.table,
    groups: @rowhash.GroupIndex::build([], 1),
  }
  assert_true(
    (Ok(emptied.agg([@expr.col("quantity").sum()])) catch { e => Err(e) })
    is Err(@types.DataError::InvalidOperation(_)),
  )
  // A row index outside the source height.
  let stray = GroupedDataFrame::{
    source: base.head(1),
    key_columns: good.key_columns,
    table: good.table,
    groups: @rowhash.GroupIndex::build([0, 0], 1),
  }
  assert_true(
    (Ok(stray.agg([@expr.col("quantity").sum()])) catch { e => Err(e) })
    is Err(@types.DataError::InvalidOperation(_)),
  )
}
