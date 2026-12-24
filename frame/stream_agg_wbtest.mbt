///|
/// The empty-cursor arm of the streaming aggregation runner: a cursor that
/// yields no batch at all takes the whole-frame path over the same 0×0
/// assembled frame the blocking span drains to, so the first error matches.
test "run_stream_agg on an empty cursor mirrors the blocking path" {
  let cursor = @scan.BatchCursor::cursor(() => None)
  let keys = [@expr.col("k")]
  let exprs = [@expr.col("v").count().with_alias("c")]
  let got = Ok(run_stream_agg(cursor, Explicit(keys, exprs))) catch {
    e => Err(e)
  }
  let expected = Ok(DataFrame::from_parts([], 0).group_by(keys).agg(exprs)) catch {
    e => Err(e)
  }
  assert_eq(got, expected)
}
