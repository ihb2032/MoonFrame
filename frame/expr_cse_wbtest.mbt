// Whitebox pins for the compiled expression evaluator's common-subexpression
// elimination, its register reference counts, and its key coverage.

///|
test "CSE shares a repeated pure subtree across expressions" {
  let df = DataFrame::DataFrame([Series::from_ints("v", [1, 2, 3])])
  let shared = @expr.col("v") + @expr.lit_int(1L)
  let exprs = [
    (shared * @expr.lit_int(2L)).with_alias("a"),
    (shared * @expr.lit_int(3L)).with_alias("b"),
  ]
  let program = compile_program(exprs)
  // Naive postorder has 6 nodes per expression (col, lit, add, lit, mul,
  // alias) = 12; sharing `col`, `lit(1)`, and the `add` leaves 9 unique ops.
  assert_eq(program.ops.length(), 9)
  let state = program.start(df, identity_scope(3))
  let a = program.value(state, 0)
  let b = program.value(state, 1)
  assert_true(
    a.to_scalars() ==
    [@types.Scalar::Int(4), @types.Scalar::Int(6), @types.Scalar::Int(8)],
  )
  assert_true(
    b.to_scalars() ==
    [@types.Scalar::Int(6), @types.Scalar::Int(9), @types.Scalar::Int(12)],
  )
  // The shared add's register (op 2) was consumed by both roots and released
  // once its last use ran; the root registers stay alive for their outputs.
  assert_eq(state.next_op, 9)
  assert_eq(state.uses[2], 0)
  assert_eq(state.regs[2].len(), 0)
  assert_eq(state.uses[program.roots[0]], 1)
  assert_eq(state.uses[program.roots[1]], 1)
}

///|
test "CSE never collapses signed-zero float literals or impure nodes" {
  let zero = @expr.col("f").eq(@expr.lit_float(0.0))
  let neg_zero = @expr.col("f").eq(@expr.lit_float(-0.0))
  let program = compile_program([zero, neg_zero])
  // Both comparisons survive as distinct ops (their float keys differ by sign
  // bit), while the shared `col("f")` is one register.
  assert_true(program.roots[0] != program.roots[1])
  assert_eq(program.ops.length(), 5)
  // A quantile payload exercises the aggregate key encoder and shares when
  // repeated identically.
  let q1 = @expr.col("f").quantile(0.5)
  let q2 = @expr.col("f").quantile(0.5)
  let qprog = compile_program([q1, q2])
  assert_eq(qprog.roots[0], qprog.roots[1])
  assert_eq(qprog.ops.length(), 2)
}

///|
test "duplicate output names still win over a later failing expression" {
  let df = DataFrame::DataFrame([Series::from_ints("v", [1, 2])])
  let same = @expr.col("v") + @expr.lit_int(1L)
  let later = @expr.col("missing").sum()
  let result = Ok(ignore(df.select([same, same, later]))) catch { e => Err(e) }
  assert_true(result is Err(@types.DataError::DuplicateColumn("v")))
}
