// Whitebox pins for the constant-folding walk's structural contracts.

///|
/// The shared rebuild keeps the walk-excluded shapes verbatim — the closure
/// carriers and the childless leaves never enter the fold with children to
/// rebuild, so their identity arms are defensive. Pinned here directly so
/// the contract (an excluded node handed to the rebuild comes back
/// unchanged, whatever children are attributed to it) is stated as a test
/// rather than left as an unreachable line.
test "rebuild: the walk-excluded shapes come back verbatim" {
  let shapes : Array[@ir.ExprNode] = [
    @ir.ExprNode::Col("a"),
    @ir.ExprNode::Lit(@types.Scalar::Int(1)),
    @ir.ExprNode::LitSeries(@series.Series::from_ints("s", [1, 2])),
    @ir.ExprNode::Map("m", [], _ => @types.Scalar::Null),
    @ir.ExprNode::MapBatches("mb", [], false, _ => {
      @series.Series::from_ints("r", [1])
    }),
  ]
  for shape in shapes {
    // `each_child` is the cross-package face of the descent; count through it,
    // since the array form stays inside the AST's own package.
    let mut visited = 0
    shape.rebuild_children([]).each_child(_ => visited = visited + 1)
    assert_eq(visited, 0)
  }
}

///|
/// The shared rebuild returns each new shape's children to the right slots —
/// `Diff`'s single child and step count, `Clip`'s operand and whichever
/// bounds exist (an omitted side stays absent, a present one lands in its
/// own slot, never shifted into the other's).
test "rebuild: diff and clip rebuild over their children" {
  let a : @ir.ExprNode = @ir.ExprNode::Col("a")
  let lit0 : @ir.ExprNode = @ir.ExprNode::Lit(@types.Scalar::Int(0))
  let lit1 : @ir.ExprNode = @ir.ExprNode::Lit(@types.Scalar::Int(1))
  // The pattern binds fresh names and compares them against the originals:
  // a bare `is Diff(lit0, 3)` would re-bind `lit0` and test only the shape.
  // The comparison is physical identity — the rebuild places the kids
  // array's own nodes, and `ExprNode` carries no `Eq`.
  assert_true(
    @ir.ExprNode::Diff(a, 3).rebuild_children([lit0])
    is @ir.ExprNode::Diff(k, 3) &&
    physical_equal(k, lit0),
  )
  assert_true(
    @ir.ExprNode::Clip(a, Some(a), None).rebuild_children([lit0, lit1])
    is @ir.ExprNode::Clip(k0, Some(k1), None) &&
    physical_equal(k0, lit0) &&
    physical_equal(k1, lit1),
  )
  assert_true(
    @ir.ExprNode::Clip(a, None, Some(a)).rebuild_children([lit0, lit1])
    is @ir.ExprNode::Clip(k0, None, Some(k1)) &&
    physical_equal(k0, lit0) &&
    physical_equal(k1, lit1),
  )
  assert_true(
    @ir.ExprNode::Clip(a, Some(a), Some(a)).rebuild_children([lit0, lit1, a])
    is @ir.ExprNode::Clip(k0, Some(k1), Some(k2)) &&
    physical_equal(k0, lit0) &&
    physical_equal(k1, lit1) &&
    physical_equal(k2, a),
  )
}

///|
/// The Bool proof covers the operator tags that can only produce a Bool when
/// they succeed, and refuses the rest — each alternative pinned so a new
/// member or a missing guarantee surfaces here.
test "bool_valued: the Bool-producing tags and their refusals" {
  let a : @ir.ExprNode = @ir.ExprNode::Col("a")
  let binops : Array[@ir.BinOp] = [
    @ir.BinOp::Eq,
    @ir.BinOp::Ne,
    @ir.BinOp::Lt,
    @ir.BinOp::Le,
    @ir.BinOp::Gt,
    @ir.BinOp::Ge,
    @ir.BinOp::And,
    @ir.BinOp::Or,
  ]
  for op in binops {
    assert_true(bool_valued(@ir.ExprNode::Binary(op, a, a)))
  }
  assert_false(bool_valued(@ir.ExprNode::Binary(@ir.BinOp::Add, a, a)))
  let unops : Array[@ir.UnOp] = [
    @ir.UnOp::Not,
    @ir.UnOp::IsNull,
    @ir.UnOp::IsNotNull,
    @ir.UnOp::IsNan,
    @ir.UnOp::IsNotNan,
    @ir.UnOp::IsFinite,
    @ir.UnOp::IsInfinite,
  ]
  for op in unops {
    assert_true(bool_valued(@ir.ExprNode::Unary(op, a)))
  }
  assert_false(bool_valued(@ir.ExprNode::Unary(@ir.UnOp::Neg, a)))
  let strops : Array[@ir.StrOp] = [
    @ir.StrOp::Contains("x"),
    @ir.StrOp::StartsWith("x"),
    @ir.StrOp::EndsWith("x"),
    @ir.StrOp::ContainsRegex("x"),
  ]
  for op in strops {
    assert_true(bool_valued(@ir.ExprNode::Str(op, a)))
  }
  assert_false(bool_valued(@ir.ExprNode::Str(@ir.StrOp::LenBytes, a)))
  assert_true(bool_valued(@ir.ExprNode::IsIn(a, [@types.Scalar::Int(1)])))
  assert_true(
    bool_valued(@ir.ExprNode::IsBetween(a, a, a, @types.ClosedInterval::Both)),
  )
  let cmp : @ir.ExprNode = @ir.ExprNode::Binary(@ir.BinOp::Gt, a, a)
  assert_true(bool_valued(@ir.ExprNode::Alias(cmp, "flag")))
  assert_false(bool_valued(@ir.ExprNode::Alias(a, "flag")))
  assert_false(bool_valued(a))
  assert_false(bool_valued(@ir.ExprNode::Lit(@types.Scalar::Int(1))))
}

///|
/// Every algebraic rule and both sides of its guard, pinned directly at the
/// node level so the rewrite table cannot drift without a failure here.
test "simplify_algebraic: identities and their guards" {
  let col_a : @ir.ExprNode = @ir.ExprNode::Col("a")
  let int_lit : @ir.ExprNode = @ir.ExprNode::Lit(@types.Scalar::Int(1))
  let true_lit : @ir.ExprNode = @ir.ExprNode::Lit(@types.Scalar::Bool(true))
  let false_lit : @ir.ExprNode = @ir.ExprNode::Lit(@types.Scalar::Bool(false))
  let cmp : @ir.ExprNode = @ir.ExprNode::Binary(@ir.BinOp::Gt, col_a, int_lit)
  // Redundant aliases: Col(name) aliased to name, and a same-name alias
  // over an alias.
  assert_true(
    simplify_algebraic(@ir.ExprNode::Alias(col_a, "a"))
    is Some(@ir.ExprNode::Col(name)) &&
    name == "a",
  )
  assert_true(simplify_algebraic(@ir.ExprNode::Alias(col_a, "b")) is None)
  let inner_alias = @ir.ExprNode::Alias(cmp, "flag")
  assert_true(
    simplify_algebraic(@ir.ExprNode::Alias(inner_alias, "flag")) is Some(n) &&
    physical_equal(n, inner_alias),
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Alias(@ir.ExprNode::Alias(cmp, "m"), "n"))
    is None,
  )
  assert_true(simplify_algebraic(@ir.ExprNode::Alias(int_lit, "x")) is None)
  // Double negation and the validity-probe complements.
  assert_true(
    simplify_algebraic(
      @ir.ExprNode::Unary(
        @ir.UnOp::Not,
        @ir.ExprNode::Unary(@ir.UnOp::Not, cmp),
      ),
    )
    is Some(n) &&
    physical_equal(n, cmp),
  )
  assert_true(
    simplify_algebraic(
      @ir.ExprNode::Unary(
        @ir.UnOp::Not,
        @ir.ExprNode::Unary(@ir.UnOp::Not, col_a),
      ),
    )
    is None,
  )
  assert_true(
    simplify_algebraic(
      @ir.ExprNode::Unary(
        @ir.UnOp::Not,
        @ir.ExprNode::Unary(@ir.UnOp::IsNull, col_a),
      ),
    )
    is Some(@ir.ExprNode::Unary(@ir.UnOp::IsNotNull, n)) &&
    physical_equal(n, col_a),
  )
  assert_true(
    simplify_algebraic(
      @ir.ExprNode::Unary(
        @ir.UnOp::Not,
        @ir.ExprNode::Unary(@ir.UnOp::IsNotNull, col_a),
      ),
    )
    is Some(@ir.ExprNode::Unary(@ir.UnOp::IsNull, n)) &&
    physical_equal(n, col_a),
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Unary(@ir.UnOp::Not, col_a)) is None,
  )
  // Negated equality comparisons invert to the complementary comparison.
  let eq_node = @ir.ExprNode::Binary(@ir.BinOp::Eq, col_a, int_lit)
  let ne_node = @ir.ExprNode::Binary(@ir.BinOp::Ne, col_a, int_lit)
  assert_true(
    simplify_algebraic(@ir.ExprNode::Unary(@ir.UnOp::Not, eq_node))
    is Some(@ir.ExprNode::Binary(@ir.BinOp::Ne, l, r)) &&
    physical_equal(l, col_a) &&
    physical_equal(r, int_lit),
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Unary(@ir.UnOp::Not, ne_node))
    is Some(@ir.ExprNode::Binary(@ir.BinOp::Eq, l, r)) &&
    physical_equal(l, col_a) &&
    physical_equal(r, int_lit),
  )
  // Ordering comparisons stay negated: IEEE NaN makes `!(a < b)` differ
  // from `a >= b`.
  assert_true(
    simplify_algebraic(@ir.ExprNode::Unary(@ir.UnOp::Not, cmp)) is None,
  )
  // And / Or neutral literals on either side, with and without the proof.
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::And, true_lit, cmp))
    is Some(n) &&
    physical_equal(n, cmp),
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::And, true_lit, col_a))
    is None,
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::And, cmp, true_lit))
    is Some(n) &&
    physical_equal(n, cmp),
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::And, col_a, true_lit))
    is None,
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::And, false_lit, cmp))
    is None,
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::Or, false_lit, cmp))
    is Some(n) &&
    physical_equal(n, cmp),
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::Or, false_lit, col_a))
    is None,
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::Or, cmp, false_lit))
    is Some(n) &&
    physical_equal(n, cmp),
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::Or, col_a, false_lit))
    is None,
  )
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::Or, true_lit, cmp))
    is None,
  )
  // Any other node passes through untouched.
  assert_true(
    simplify_algebraic(@ir.ExprNode::Binary(@ir.BinOp::Add, col_a, int_lit))
    is None,
  )
}
