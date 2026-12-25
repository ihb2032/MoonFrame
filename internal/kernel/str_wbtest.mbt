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

///|
test "starts_with prefix fast-reject and equal-prefix byte fallback" {
  let s = @series.Series::from_string_options("s", [
    Some("abcdef"),
    Some("abcxyz"),
    Some("abc"),
    Some("ab\u{0}\u{0}"),
    Some("ab"),
    None,
  ])
  // Patterns >= 4 ASCII bytes decide by the stored prefix first; cells whose
  // first four bytes match fall through to the byte scan.
  let shared_prefix = eval_str(@ir.StrOp::StartsWith("abcde"), s)
  assert_eq(shared_prefix.to_scalars(), [
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(false),
    @types.Scalar::Null,
  ])
  // NUL-padded prefix equality lets a shorter cell reach the byte scan,
  // where the length guard rejects it; the padded cell matches.
  let nul_prefix = eval_str(@ir.StrOp::StartsWith("ab\u{0}\u{0}"), s)
  assert_eq(nul_prefix.to_scalars(), [
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(false),
    @types.Scalar::Null,
  ])
}
