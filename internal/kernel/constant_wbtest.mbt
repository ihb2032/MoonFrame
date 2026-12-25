// Whitebox pins for the Constant fast paths in the binary expression
// kernels: numeric arithmetic, comparison, and the broadcast helper that
// turns a length-1 literal / aggregation into a Constant column. Every
// specialised result is checked against the dense path's cells, so the
// scalar loop, null handling, dtype promotion and error shapes stay exactly
// the general kernels' semantics.

///|
fn const_s(
  name : String,
  dtype : @types.DataType,
  value : @types.Scalar,
  n : Int32,
) -> Series {
  Series::from_constant(name, dtype, value, n).unwrap()
}

///|
fn dense_i(v : Int64?, n : Int32) -> Series {
  Series::from_int_options("d", Array::make(n, v))
}

///|
fn dense_f(v : Double?, n : Int32) -> Series {
  Series::from_float_options("d", Array::make(n, v))
}

///|
fn dense_b(v : Bool?, n : Int32) -> Series {
  Series::from_bool_options("d", Array::make(n, v))
}

///|
fn dense_s(v : String?, n : Int32) -> Series raise @types.DataError {
  Series::from_string_options("d", Array::make(n, v))
}

///|
fn dense_date(v : Int64?, n : Int32) -> Series {
  Series::from_date_options("d", Array::make(n, v))
}

///|
fn dense_ts(v : Int64?, n : Int32) -> Series {
  Series::from_timestamp_options("d", Array::make(n, v))
}

///|
fn dense_dur(v : Int64?, n : Int32) -> Series {
  Series::from_duration_options("d", Array::make(n, v))
}

///|
fn dense_dec(v : @types.Dec128?, n : Int32) -> Series {
  Series::from_decimals("d", Array::make(n, v))
}

///|
fn list_dtype() -> @types.DataType {
  @types.DataType::List(@types.DataType::Int)
}

///|
fn list_val(cells : Array[@types.Scalar]) -> @types.Scalar {
  @types.Scalar::List(@types.ListValue::ListValue(cells))
}

///|
test "constant numeric arithmetic matches the dense binary path" {
  let n = 4
  let int_other = Series::from_int_options("b", [
    Some(2),
    None,
    Some(5),
    Some(1),
  ])
  let float_other = Series::from_float_options("b", [
    Some(2.5),
    None,
    Some(3.0),
    Some(1.5),
  ])
  let ops : Array[@ir.BinOp] = [
    @ir.BinOp::Add,
    @ir.BinOp::Sub,
    @ir.BinOp::Mul,
    @ir.BinOp::Div,
    @ir.BinOp::FloorDiv,
    @ir.BinOp::Mod,
    @ir.BinOp::Pow,
    @ir.BinOp::Atan2,
    @ir.BinOp::Hypot,
  ]
  for op in ops {
    // Int constant on the left / right against a nullable Int column.
    let c_left = const_s("a", @types.DataType::Int, @types.Scalar::Int(10), n)
    let d_left = dense_i(Some(10), n)
    assert_eq(
      eval_binary(op, c_left, int_other).to_scalars(),
      eval_binary(op, d_left, int_other).to_scalars(),
    )
    let c_right = const_s("b", @types.DataType::Int, @types.Scalar::Int(3), n)
    let d_right = dense_i(Some(3), n)
    assert_eq(
      eval_binary(op, int_other, c_right).to_scalars(),
      eval_binary(op, int_other, d_right).to_scalars(),
    )
    // Float constant on the left / right against a nullable Float column.
    let cf_left = const_s(
      "a",
      @types.DataType::Float,
      @types.Scalar::Float(2.0),
      n,
    )
    let df_left = dense_f(Some(2.0), n)
    assert_eq(
      eval_binary(op, cf_left, float_other).to_scalars(),
      eval_binary(op, df_left, float_other).to_scalars(),
    )
    let cf_right = const_s(
      "b",
      @types.DataType::Float,
      @types.Scalar::Float(1.5),
      n,
    )
    let df_right = dense_f(Some(1.5), n)
    assert_eq(
      eval_binary(op, float_other, cf_right).to_scalars(),
      eval_binary(op, float_other, df_right).to_scalars(),
    )
    // Mixed Int / Float both directions.
    let ci = const_s("a", @types.DataType::Int, @types.Scalar::Int(4), n)
    assert_eq(
      eval_binary(op, ci, float_other).to_scalars(),
      eval_binary(op, dense_i(Some(4), n), float_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, int_other, cf_right).to_scalars(),
      eval_binary(op, int_other, df_right).to_scalars(),
    )
    assert_eq(
      eval_binary(op, cf_left, int_other).to_scalars(),
      eval_binary(op, df_left, int_other).to_scalars(),
    )
  }
  // All-null constants null every result cell, on both output dtypes.
  for op in ops {
    let null_i = const_s("a", @types.DataType::Int, @types.Scalar::Null, n)
    let null_f = const_s("a", @types.DataType::Float, @types.Scalar::Null, n)
    let want_i = eval_binary(op, dense_i(None, n), int_other).to_scalars()
    let want_f = eval_binary(op, dense_f(None, n), float_other).to_scalars()
    assert_eq(eval_binary(op, null_i, int_other).to_scalars(), want_i)
    assert_eq(eval_binary(op, int_other, null_i).to_scalars(), want_i)
    assert_eq(eval_binary(op, null_f, float_other).to_scalars(), want_f)
    assert_eq(eval_binary(op, float_other, null_f).to_scalars(), want_f)
  }
  // A zero divisor nulls the Int floor-division / modulo cells on either side.
  for op in [@ir.BinOp::FloorDiv, @ir.BinOp::Mod] {
    let zero_divisor = Series::from_ints("b", [2, 0, 5, 1])
    let c10 = const_s("a", @types.DataType::Int, @types.Scalar::Int(10), n)
    assert_eq(
      eval_binary(op, c10, zero_divisor).to_scalars(),
      eval_binary(op, dense_i(Some(10), n), zero_divisor).to_scalars(),
    )
    let zero_const = const_s(
      "b",
      @types.DataType::Int,
      @types.Scalar::Int(0),
      n,
    )
    assert_eq(
      eval_binary(op, Series::from_ints("a", [10, 20, 30, 40]), zero_const).to_scalars(),
      eval_binary(
        op,
        Series::from_ints("a", [10, 20, 30, 40]),
        dense_i(Some(0), n),
      ).to_scalars(),
    )
  }
  // Result backends match: an all-valid numeric result converges to Numeric,
  // a nullable one stays Builtin. The all-valid cases also exercise the
  // raw-buffer fast loops for Int, Float and mixed dtype pairs on both sides.
  let all_int = Series::from_ints("b", [2, 3, 5, 1])
  let all_float = Series::from_floats("f", [0.5, 1.5, 2.5, 3.5])
  let c10 = const_s("a", @types.DataType::Int, @types.Scalar::Int(10), n)
  let cf = const_s("a", @types.DataType::Float, @types.Scalar::Float(1.5), n)
  assert_eq(
    eval_binary(@ir.BinOp::Add, c10, all_int).storage_kind(),
    @column.StorageKind::Numeric,
  )
  assert_eq(
    eval_binary(@ir.BinOp::Add, all_int, c10).to_scalars(),
    eval_binary(@ir.BinOp::Add, all_int, dense_i(Some(10), n)).to_scalars(),
  )
  assert_eq(
    eval_binary(@ir.BinOp::Mul, cf, all_float).to_scalars(),
    eval_binary(@ir.BinOp::Mul, dense_f(Some(1.5), n), all_float).to_scalars(),
  )
  assert_eq(
    eval_binary(@ir.BinOp::Mul, all_float, cf).to_scalars(),
    eval_binary(@ir.BinOp::Mul, all_float, dense_f(Some(1.5), n)).to_scalars(),
  )
  assert_eq(
    eval_binary(@ir.BinOp::Add, c10, all_float).to_scalars(),
    eval_binary(@ir.BinOp::Add, dense_i(Some(10), n), all_float).to_scalars(),
  )
  assert_eq(
    eval_binary(@ir.BinOp::Add, all_float, c10).to_scalars(),
    eval_binary(@ir.BinOp::Add, all_float, dense_i(Some(10), n)).to_scalars(),
  )
  assert_eq(
    eval_binary(@ir.BinOp::Add, cf, all_int).to_scalars(),
    eval_binary(@ir.BinOp::Add, dense_f(Some(1.5), n), all_int).to_scalars(),
  )
  assert_eq(
    eval_binary(@ir.BinOp::Add, all_int, cf).to_scalars(),
    eval_binary(@ir.BinOp::Add, all_int, dense_f(Some(1.5), n)).to_scalars(),
  )
  assert_eq(
    eval_binary(@ir.BinOp::Div, c10, all_int).to_scalars(),
    eval_binary(@ir.BinOp::Div, dense_i(Some(10), n), all_int).to_scalars(),
  )
  // Every fast-path operator / orientation / dtype pair agrees with the
  // dense general path on all-valid operands.
  for op in [@ir.BinOp::Add, @ir.BinOp::Sub, @ir.BinOp::Mul, @ir.BinOp::Div] {
    let d10 = dense_i(Some(10), n)
    let df = dense_f(Some(1.5), n)
    assert_eq(
      eval_binary(op, c10, all_int).to_scalars(),
      eval_binary(op, d10, all_int).to_scalars(),
    )
    assert_eq(
      eval_binary(op, all_int, c10).to_scalars(),
      eval_binary(op, all_int, d10).to_scalars(),
    )
    assert_eq(
      eval_binary(op, cf, all_float).to_scalars(),
      eval_binary(op, df, all_float).to_scalars(),
    )
    assert_eq(
      eval_binary(op, all_float, cf).to_scalars(),
      eval_binary(op, all_float, df).to_scalars(),
    )
    assert_eq(
      eval_binary(op, c10, all_float).to_scalars(),
      eval_binary(op, d10, all_float).to_scalars(),
    )
    assert_eq(
      eval_binary(op, all_float, c10).to_scalars(),
      eval_binary(op, all_float, d10).to_scalars(),
    )
    assert_eq(
      eval_binary(op, cf, all_int).to_scalars(),
      eval_binary(op, df, all_int).to_scalars(),
    )
    assert_eq(
      eval_binary(op, all_int, cf).to_scalars(),
      eval_binary(op, all_int, df).to_scalars(),
    )
  }
  assert_eq(
    eval_binary(@ir.BinOp::Add, c10, int_other).storage_kind(),
    @column.StorageKind::Builtin,
  )
  let null_i = const_s("a", @types.DataType::Int, @types.Scalar::Null, n)
  assert_eq(
    eval_binary(@ir.BinOp::Add, null_i, all_int).storage_kind(),
    @column.StorageKind::Builtin,
  )
}

///|
test "constant numeric gates: both constants, non-numeric, and unary" {
  // Two constants fall through to the dense pair, preserving cells.
  let a = const_s("a", @types.DataType::Int, @types.Scalar::Int(7), 3)
  let b = const_s("b", @types.DataType::Int, @types.Scalar::Int(5), 3)
  assert_eq(
    eval_binary(@ir.BinOp::Add, a, b).to_scalars(),
    eval_binary(@ir.BinOp::Add, dense_i(Some(7), 3), dense_i(Some(5), 3)).to_scalars(),
  )
  // A non-numeric constant does not take the numeric path; the general
  // kernel raises the same TypeMismatch as its dense twin.
  let const_bool = const_s(
    "a",
    @types.DataType::Bool,
    @types.Scalar::Bool(true),
    3,
  )
  let dense_bool = dense_b(Some(true), 3)
  let ints = Series::from_ints("i", [1, 2, 3])
  assert_eq(
    Ok(eval_binary(@ir.BinOp::Add, const_bool, ints)) catch {
      e => Err(e)
    },
    Ok(eval_binary(@ir.BinOp::Add, dense_bool, ints)) catch {
      e => Err(e)
    },
  )
  assert_eq(
    Ok(eval_binary(@ir.BinOp::Add, ints, const_bool)) catch {
      e => Err(e)
    },
    Ok(eval_binary(@ir.BinOp::Add, ints, dense_bool)) catch {
      e => Err(e)
    },
  )
  // Unary numeric kernels materialise a Constant operand and agree with the
  // dense column.
  let ci = const_s("a", @types.DataType::Int, @types.Scalar::Int(5), 3)
  assert_eq(
    eval_unary(@ir.UnOp::Neg, ci).to_scalars(),
    eval_unary(@ir.UnOp::Neg, Series::from_ints("a", [5, 5, 5])).to_scalars(),
  )
  let cf = const_s("a", @types.DataType::Float, @types.Scalar::Float(-2.5), 3)
  assert_eq(
    eval_unary(@ir.UnOp::Abs, cf).to_scalars(),
    eval_unary(@ir.UnOp::Abs, Series::from_floats("a", [-2.5, -2.5, -2.5])).to_scalars(),
  )
  assert_eq(
    eval_unary(@ir.UnOp::IsNan, cf).to_scalars(),
    eval_unary(@ir.UnOp::IsNan, Series::from_floats("a", [-2.5, -2.5, -2.5])).to_scalars(),
  )
}

///|
test "constant comparisons match the dense kernels for every dtype" {
  let n = 4
  let verbs : Array[@ir.BinOp] = [
    @ir.BinOp::Eq,
    @ir.BinOp::Ne,
    @ir.BinOp::Lt,
    @ir.BinOp::Le,
    @ir.BinOp::Gt,
    @ir.BinOp::Ge,
  ]
  // Int / Float / mixed numeric.
  let int_other = Series::from_int_options("i", [
    Some(1),
    None,
    Some(5),
    Some(-2),
  ])
  let float_other = Series::from_float_options("f", [
    Some(1.5),
    None,
    Some(5.0),
    Some(-2.5),
  ])
  for op in verbs {
    let ci = const_s("c", @types.DataType::Int, @types.Scalar::Int(2), n)
    assert_eq(
      eval_binary(op, ci, int_other).to_scalars(),
      eval_binary(op, dense_i(Some(2), n), int_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, int_other, ci).to_scalars(),
      eval_binary(op, int_other, dense_i(Some(2), n)).to_scalars(),
    )
    let cf = const_s("c", @types.DataType::Float, @types.Scalar::Float(1.5), n)
    assert_eq(
      eval_binary(op, cf, float_other).to_scalars(),
      eval_binary(op, dense_f(Some(1.5), n), float_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, float_other, cf).to_scalars(),
      eval_binary(op, float_other, dense_f(Some(1.5), n)).to_scalars(),
    )
    // Int constant vs Float column, and Float constant vs Int column.
    assert_eq(
      eval_binary(op, ci, float_other).to_scalars(),
      eval_binary(op, dense_i(Some(2), n), float_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, int_other, cf).to_scalars(),
      eval_binary(op, int_other, dense_f(Some(1.5), n)).to_scalars(),
    )
    assert_eq(
      eval_binary(op, cf, int_other).to_scalars(),
      eval_binary(op, dense_f(Some(1.5), n), int_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, float_other, ci).to_scalars(),
      eval_binary(op, float_other, dense_i(Some(2), n)).to_scalars(),
    )
  }
  // Bool.
  let bool_other = Series::from_bool_options("b", [
    Some(true),
    None,
    Some(false),
    Some(true),
  ])
  for op in verbs {
    let cb = const_s("c", @types.DataType::Bool, @types.Scalar::Bool(true), n)
    assert_eq(
      eval_binary(op, cb, bool_other).to_scalars(),
      eval_binary(op, dense_b(Some(true), n), bool_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, bool_other, cb).to_scalars(),
      eval_binary(op, bool_other, dense_b(Some(true), n)).to_scalars(),
    )
  }
  // String (short inline and long payload cells).
  let str_other = Series::from_string_options("s", [
    Some("b"),
    None,
    Some("aa"),
    Some("abc"),
  ])
  let long = "abcdefghijklmnopqrst"
  for op in verbs {
    let cs = const_s(
      "c",
      @types.DataType::String,
      @types.Scalar::String("abc"),
      n,
    )
    assert_eq(
      eval_binary(op, cs, str_other).to_scalars(),
      eval_binary(op, dense_s(Some("abc"), n), str_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, str_other, cs).to_scalars(),
      eval_binary(op, str_other, dense_s(Some("abc"), n)).to_scalars(),
    )
    let cl = const_s(
      "c",
      @types.DataType::String,
      @types.Scalar::String(long),
      n,
    )
    assert_eq(
      eval_binary(op, cl, str_other).to_scalars(),
      eval_binary(op, dense_s(Some(long), n), str_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, str_other, cl).to_scalars(),
      eval_binary(op, str_other, dense_s(Some(long), n)).to_scalars(),
    )
  }
  // Temporal riders.
  let date_other = Series::from_date_options("d", [
    Some(1),
    None,
    Some(9),
    Some(5),
  ])
  let ts_other = Series::from_timestamp_options("t", [
    Some(1),
    None,
    Some(9),
    Some(5),
  ])
  let dur_other = Series::from_duration_options("r", [
    Some(1),
    None,
    Some(9),
    Some(5),
  ])
  for op in verbs {
    let cd = const_s("c", @types.DataType::Date, @types.Scalar::Date(5), n)
    assert_eq(
      eval_binary(op, cd, date_other).to_scalars(),
      eval_binary(op, dense_date(Some(5), n), date_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, date_other, cd).to_scalars(),
      eval_binary(op, date_other, dense_date(Some(5), n)).to_scalars(),
    )
    let ct = const_s(
      "c",
      @types.DataType::Timestamp,
      @types.Scalar::Timestamp(5),
      n,
    )
    assert_eq(
      eval_binary(op, ct, ts_other).to_scalars(),
      eval_binary(op, dense_ts(Some(5), n), ts_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, ts_other, ct).to_scalars(),
      eval_binary(op, ts_other, dense_ts(Some(5), n)).to_scalars(),
    )
    let cr = const_s(
      "c",
      @types.DataType::Duration,
      @types.Scalar::Duration(5),
      n,
    )
    assert_eq(
      eval_binary(op, cr, dur_other).to_scalars(),
      eval_binary(op, dense_dur(Some(5), n), dur_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, dur_other, cr).to_scalars(),
      eval_binary(op, dur_other, dense_dur(Some(5), n)).to_scalars(),
    )
  }
  // Decimal constants take the general fallback and still agree cell for
  // cell; a null constant nulls every verdict.
  let dec_a = @types.Dec128::parse_opt("2.5").unwrap()
  let dec_b = @types.Dec128::parse_opt("5.0").unwrap()
  let dec_other = Series::from_decimals("d", [
    Some(dec_a),
    None,
    Some(dec_b),
    Some(dec_a),
  ])
  for op in verbs {
    let cdec = const_s(
      "c",
      @types.DataType::Decimal,
      @types.Scalar::Decimal(dec_a),
      n,
    )
    assert_eq(
      eval_binary(op, cdec, dec_other).to_scalars(),
      eval_binary(op, dense_dec(Some(dec_a), n), dec_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, dec_other, cdec).to_scalars(),
      eval_binary(op, dec_other, dense_dec(Some(dec_a), n)).to_scalars(),
    )
  }
  let null_i = const_s("c", @types.DataType::Int, @types.Scalar::Null, n)
  for op in verbs {
    assert_eq(
      eval_binary(op, null_i, int_other).to_scalars(),
      eval_binary(op, dense_i(None, n), int_other).to_scalars(),
    )
    assert_eq(
      eval_binary(op, int_other, null_i).to_scalars(),
      eval_binary(op, int_other, dense_i(None, n)).to_scalars(),
    )
  }
  // All-valid other operands take the raw all-valid Bool output path.
  let all_int = Series::from_ints("i", [1, 2, 3, 4])
  let c2 = const_s("c", @types.DataType::Int, @types.Scalar::Int(2), n)
  for op in verbs {
    assert_eq(
      eval_binary(op, c2, all_int).to_scalars(),
      eval_binary(op, dense_i(Some(2), n), all_int).to_scalars(),
    )
    assert_eq(
      eval_binary(op, all_int, c2).to_scalars(),
      eval_binary(op, all_int, dense_i(Some(2), n)).to_scalars(),
    )
  }
  // Incomparable dtypes still raise the general TypeMismatch.
  let cs = const_s("c", @types.DataType::String, @types.Scalar::String("x"), n)
  let dense_str = dense_s(Some("x"), n)
  assert_eq(
    Ok(eval_binary(@ir.BinOp::Eq, cs, int_other)) catch {
      e => Err(e)
    },
    Ok(eval_binary(@ir.BinOp::Eq, dense_str, int_other)) catch {
      e => Err(e)
    },
  )
}

///|
test "broadcast_series builds Constant columns and falls back for nested" {
  let cases : Array[(Series, @types.Scalar)] = [
    (Series::from_ints("lit", [5]), @types.Scalar::Int(5)),
    (Series::from_floats("lit", [1.5]), @types.Scalar::Float(1.5)),
    (Series::from_bools("lit", [true]), @types.Scalar::Bool(true)),
    (Series::from_strings("lit", ["abc"]), @types.Scalar::String("abc")),
    (
      Series::from_strings("lit", ["abcdefghijklmnopqrst"]),
      @types.Scalar::String("abcdefghijklmnopqrst"),
    ),
    (Series::from_date_options("lit", [Some(3)]), @types.Scalar::Date(3)),
    (
      Series::from_decimals("lit", [
        Some(@types.Dec128::parse_opt("1.5").unwrap()),
      ]),
      @types.Scalar::Decimal(@types.Dec128::parse_opt("1.5").unwrap()),
    ),
  ]
  for (s, value) in cases {
    let b = broadcast_series(s, 4)
    assert_eq(b.storage_kind(), @column.StorageKind::Constant)
    assert_eq(b.len(), 4)
    assert_eq(b.to_scalars(), Array::make(4, value))
    // A matching length passes through unchanged; zero rows stay Constant.
    assert_eq(broadcast_series(s, 1).storage_kind(), s.storage_kind())
    let zero = broadcast_series(s, 0)
    assert_eq(zero.storage_kind(), @column.StorageKind::Constant)
    assert_eq(zero.len(), 0)
  }
  // A null singleton broadcasts to an all-null Constant.
  let null_lit = Series::from_int_options("lit", [None])
  let null_b = broadcast_series(null_lit, 3)
  assert_eq(null_b.storage_kind(), @column.StorageKind::Constant)
  assert_eq(null_b.to_scalars(), [
    @types.Scalar::Null,
    @types.Scalar::Null,
    @types.Scalar::Null,
  ])
  // A nested singleton has no constant form: the helper falls back to a
  // dense gather and still broadcasts every row.
  let nested = Series::from_scalars(
    "l",
    [list_val([@types.Scalar::Int(1)])],
    dtype=list_dtype(),
  )
  let nb = broadcast_series(nested, 3)
  assert_eq(nb.storage_kind(), @column.StorageKind::Builtin)
  assert_eq(nb.to_scalars(), [
    list_val([@types.Scalar::Int(1)]),
    list_val([@types.Scalar::Int(1)]),
    list_val([@types.Scalar::Int(1)]),
  ])
  // A mismatched length still raises LengthMismatch.
  assert_eq(
    Ok(broadcast_series(Series::from_ints("x", [1, 2]), 3)) catch {
      e => Err(e)
    },
    Err(@types.DataError::LengthMismatch(3, 2)),
  )
  // Through eval_binary, a literal length-1 side broadcasts to a Constant
  // and the binary kernel consumes it directly.
  let lit = Series::from_ints("lit", [1])
  let col = Series::from_ints("col", [1, 2, 3])
  let sum = eval_binary(@ir.BinOp::Add, lit, col)
  assert_eq(sum.to_scalars(), [
    @types.Scalar::Int(2),
    @types.Scalar::Int(3),
    @types.Scalar::Int(4),
  ])
}

///|
test "mixed Numeric fast arms agree with the general path" {
  let ni = Series::from_ints("i", [1, 2, 3])
  let nf = Series::from_floats("f", [0.5, 1.5, 2.5])
  let bi = Series::from_int_options("i", [Some(1), Some(2), Some(3)])
  let bf = Series::from_float_options("f", [Some(0.5), Some(1.5), Some(2.5)])
  for op in [@ir.BinOp::Add, @ir.BinOp::Sub, @ir.BinOp::Mul] {
    assert_eq(
      eval_binary(op, ni, nf).to_scalars(),
      eval_binary(op, bi, bf).to_scalars(),
    )
    assert_eq(
      eval_binary(op, nf, ni).to_scalars(),
      eval_binary(op, bf, bi).to_scalars(),
    )
    assert_eq(
      eval_binary(op, nf, nf).to_scalars(),
      eval_binary(op, bf, bf).to_scalars(),
    )
  }
}
