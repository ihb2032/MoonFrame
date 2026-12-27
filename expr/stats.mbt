// Row-group statistics pruning: a conservative check whether a predicate may
// evaluate true for at least one row of a row group whose column statistics
// are known. Anything the check cannot prove is treated as "may match"; an
// `And` / `Or` / `Not` tree combines the per-node possibilities. Bounds only
// prune when the literal and bound share one scalar kind (Int, Float, Bool,
// Date, Timestamp), so coercion and decimal orderings stay with the engine.

///|
/// One node's possibility pair: whether some row in the group can make the
/// predicate true, and whether some row can make it false (null counts as
/// false in the filter's three-valued Boolean view).
priv struct StatsOutcome {
  may_true : Bool
  may_false : Bool
}

///|
fn stats_unknown() -> StatsOutcome {
  { may_true: true, may_false: true, }
}

///|
fn stats_column(
  stats : Array[(String, @types.Scalar?, @types.Scalar?, Int64?)],
  name : String,
) -> (@types.Scalar?, @types.Scalar?, Int64?)? {
  for entry in stats {
    let (col, min, max, nulls) = entry
    if col == name {
      return Some((min, max, nulls))
    }
  }
  None
}

///|
fn stats_cmp_i64(x : Int64, y : Int64) -> Int32 {
  if x < y {
    -1
  } else if x > y {
    1
  } else {
    0
  }
}

///|
/// Total order of two scalars of the same supported flat kind, or `None`
/// when the kinds differ or a float is NaN. `false < true` matches the
/// comparison kernel's Bool order.
fn stats_scalar_order(a : @types.Scalar, b : @types.Scalar) -> Int32? {
  if a is @types.Scalar::Int(x) {
    if b is @types.Scalar::Int(y) {
      return Some(stats_cmp_i64(x, y))
    }
    return None
  }
  if a is @types.Scalar::Float(x) {
    if b is @types.Scalar::Float(y) {
      if x.is_nan() || y.is_nan() {
        return None
      }
      if x < y {
        return Some(-1)
      } else if x > y {
        return Some(1)
      } else {
        return Some(0)
      }
    }
    return None
  }
  if a is @types.Scalar::Bool(x) {
    if b is @types.Scalar::Bool(y) {
      if x == y {
        return Some(0)
      } else if !x {
        return Some(-1)
      } else {
        return Some(1)
      }
    }
    return None
  }
  if a is @types.Scalar::Date(x) {
    if b is @types.Scalar::Date(y) {
      return Some(stats_cmp_i64(x, y))
    }
    return None
  }
  if a is @types.Scalar::Timestamp(x) {
    if b is @types.Scalar::Timestamp(y) {
      return Some(stats_cmp_i64(x, y))
    }
    return None
  }
  None
}

///|
/// The comparison after swapping a literal-left / column-right expression
/// to the column-left orientation.
fn stats_swap_op(op : @ir.BinOp) -> @ir.BinOp? {
  match op {
    @ir.BinOp::Eq => Some(@ir.BinOp::Eq)
    @ir.BinOp::Ne => Some(@ir.BinOp::Ne)
    @ir.BinOp::Lt => Some(@ir.BinOp::Gt)
    @ir.BinOp::Le => Some(@ir.BinOp::Ge)
    @ir.BinOp::Gt => Some(@ir.BinOp::Lt)
    @ir.BinOp::Ge => Some(@ir.BinOp::Le)
    @ir.BinOp::Add
    | @ir.BinOp::Sub
    | @ir.BinOp::Mul
    | @ir.BinOp::Div
    | @ir.BinOp::FloorDiv
    | @ir.BinOp::Mod
    | @ir.BinOp::Pow
    | @ir.BinOp::Atan2
    | @ir.BinOp::Hypot
    | @ir.BinOp::And
    | @ir.BinOp::Or => None
  }
}

///|
/// Whether a single comparison `col <op> lit` may be true for the group.
/// `None` means the statistics cannot decide.
fn stats_compare_may_true(
  op : @ir.BinOp,
  min : @types.Scalar,
  max : @types.Scalar,
  lit : @types.Scalar,
) -> Bool? {
  let min_minus_max = stats_scalar_order(min, max)
  let min_minus_lit = stats_scalar_order(min, lit)
  let max_minus_lit = stats_scalar_order(max, lit)
  match (min_minus_max, min_minus_lit, max_minus_lit) {
    (Some(span), Some(lo), Some(hi)) => {
      if span > 0 {
        return None
      }
      match op {
        @ir.BinOp::Eq => Some(lo <= 0 && hi >= 0)
        @ir.BinOp::Ne => Some(!(lo == 0 && hi == 0))
        @ir.BinOp::Lt => Some(lo < 0)
        @ir.BinOp::Le => Some(lo <= 0)
        @ir.BinOp::Gt => Some(hi > 0)
        @ir.BinOp::Ge => Some(hi >= 0)
        _ => None
      }
    }
    _ => None
  }
}

///|
fn stats_node(
  node : @ir.ExprNode,
  stats : Array[(String, @types.Scalar?, @types.Scalar?, Int64?)],
  rows : Int64,
) -> StatsOutcome {
  match node {
    @ir.ExprNode::Alias(inner, _) => stats_node(inner, stats, rows)
    @ir.ExprNode::Lit(@types.Scalar::Bool(v)) =>
      if v {
        { may_true: true, may_false: false, }
      } else {
        { may_true: false, may_false: true, }
      }
    @ir.ExprNode::Unary(@ir.UnOp::Not, inner) => {
      let (it, if_) = stats_pair(inner, stats, rows)
      { may_true: if_, may_false: it, }
    }
    @ir.ExprNode::Unary(@ir.UnOp::IsNull, @ir.ExprNode::Col(name)) =>
      match stats_column(stats, name) {
        Some((_, _, Some(nulls))) =>
          { may_true: nulls > 0L, may_false: nulls < rows, }
        _ => stats_unknown()
      }
    @ir.ExprNode::Unary(@ir.UnOp::IsNotNull, @ir.ExprNode::Col(name)) =>
      match stats_column(stats, name) {
        Some((_, _, Some(nulls))) =>
          { may_true: nulls < rows, may_false: nulls > 0L, }
        _ => stats_unknown()
      }
    @ir.ExprNode::Binary(@ir.BinOp::And, left, right) => {
      let (lt, lf) = stats_pair(left, stats, rows)
      let (rt, rf) = stats_pair(right, stats, rows)
      { may_true: lt && rt, may_false: lf || rf, }
    }
    @ir.ExprNode::Binary(@ir.BinOp::Or, left, right) => {
      let (lt, lf) = stats_pair(left, stats, rows)
      let (rt, rf) = stats_pair(right, stats, rows)
      { may_true: lt || rt, may_false: lf && rf, }
    }
    @ir.ExprNode::Binary(op, @ir.ExprNode::Col(name), @ir.ExprNode::Lit(lit)) =>
      stats_column_comparison(op, name, lit, stats, rows)
    @ir.ExprNode::Binary(op, @ir.ExprNode::Lit(lit), @ir.ExprNode::Col(name)) =>
      match stats_swap_op(op) {
        Some(swapped) =>
          stats_column_comparison(swapped, name, lit, stats, rows)
        None => stats_unknown()
      }
    _ => stats_unknown()
  }
}

///|
fn stats_pair(
  node : @ir.ExprNode,
  stats : Array[(String, @types.Scalar?, @types.Scalar?, Int64?)],
  rows : Int64,
) -> (Bool, Bool) {
  let outcome = stats_node(node, stats, rows)
  (outcome.may_true, outcome.may_false)
}

///|
fn stats_column_comparison(
  op : @ir.BinOp,
  name : String,
  lit : @types.Scalar,
  stats : Array[(String, @types.Scalar?, @types.Scalar?, Int64?)],
  rows : Int64,
) -> StatsOutcome {
  if lit is @types.Scalar::Null {
    return stats_unknown()
  }
  match stats_column(stats, name) {
    None => stats_unknown()
    Some((min, max, nulls)) =>
      match (min, max) {
        (Some(lo), Some(hi)) =>
          match stats_compare_may_true(op, lo, hi, lit) {
            Some(may_true) => { may_true, may_false: true, }
            None => stats_unknown()
          }
        _ =>
          match nulls {
            Some(n) if n >= rows => { may_true: false, may_false: true, }
            _ => stats_unknown()
          }
      }
  }
}

///|
/// Whether a predicate may evaluate true for at least one row of a row
/// group with the given per-column statistics (`(name, min, max,
/// null_count)`, missing bounds `None`) and `rows` rows. The answer is
/// conservative: `false` guarantees every row would fail the filter; `true`
/// says a match is possible. Unsupported operators, dtypes and missing
/// statistics answer `true`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Expr::may_match_group_stats(
  self : Expr,
  stats : Array[(String, @types.Scalar?, @types.Scalar?, Int64?)],
  rows : Int64,
) -> Bool {
  stats_node(self.node, stats, rows).may_true
}
