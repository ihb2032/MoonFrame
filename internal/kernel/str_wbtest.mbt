///|
test "literal string predicates match non-ASCII patterns and over-long affixes" {
  let s = @series.Series::from_string_options("s", [
    Some("λbc"),
    Some("abc"),
    None,
    Some("λ"),
  ])
  let contains = eval_str(@ir.StrOp::Contains("λ"), s)
  assert_eq(contains.to_scalars(), [
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(false),
    @types.Scalar::Null,
    @types.Scalar::Bool(true),
  ])
  let prefix = eval_str(@ir.StrOp::StartsWith("λbc"), s)
  assert_eq(prefix.to_scalars(), [
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(false),
    @types.Scalar::Null,
    @types.Scalar::Bool(false),
  ])
  let suffix = eval_str(@ir.StrOp::EndsWith("λbc"), s)
  assert_eq(suffix.to_scalars(), [
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(false),
    @types.Scalar::Null,
    @types.Scalar::Bool(false),
  ])
  // ASCII patterns longer than the cell return false without slicing.
  let long_prefix = eval_str(@ir.StrOp::StartsWith("abcd"), s)
  assert_eq(long_prefix.to_scalars(), [
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(false),
    @types.Scalar::Null,
    @types.Scalar::Bool(false),
  ])
  let long_suffix = eval_str(@ir.StrOp::EndsWith("abcd"), s)
  assert_eq(long_suffix.to_scalars(), [
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(false),
    @types.Scalar::Null,
    @types.Scalar::Bool(false),
  ])
}
