// Whitebox pins for Dictionary-backed columns through the expression
// kernels: every binary/unary fast-path match falls through to the dense
// materialisation, and the results agree cell for cell with a dense twin.

///|
fn kernel_dict_series(
  name : String,
  dtype : @types.DataType,
  values : Array[@types.Scalar],
  slots : Array[(Int32, Bool)],
) -> Series raise {
  let dict = @column.BuiltinColumn::from_scalars(dtype, values, name="d")
  let b = @column.DictionaryBuilder::new(dict, slots.length())
  for slot in slots {
    let (code, valid) = slot
    b.push(code, valid)
  }
  Series::from_dictionary(name, b.finish())
}

///|
test "dictionary operands fall back to the dense kernels with equal cells" {
  let di = kernel_dict_series(
    "d",
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(0, true), (1, false), (1, true), (0, true)],
  )
  let dense_i = Series::from_int_options("d", [
    Some(10),
    None,
    Some(20),
    Some(10),
  ])
  let other_i = Series::from_ints("o", [2, 3, 4, 5])
  for
    op in [
      @ir.BinOp::Add,
      @ir.BinOp::Sub,
      @ir.BinOp::Mul,
      @ir.BinOp::Div,
      @ir.BinOp::FloorDiv,
      @ir.BinOp::Mod,
      @ir.BinOp::Pow,
      @ir.BinOp::Gt,
      @ir.BinOp::Eq,
    ] {
    assert_eq(
      eval_binary(op, di, other_i).to_scalars(),
      eval_binary(op, dense_i, other_i).to_scalars(),
    )
    assert_eq(
      eval_binary(op, other_i, di).to_scalars(),
      eval_binary(op, other_i, dense_i).to_scalars(),
    )
  }
  // A dictionary operand against a Constant also agrees.
  let c = const_s("c", @types.DataType::Int, @types.Scalar::Int(7), 4)
  assert_eq(
    eval_binary(@ir.BinOp::Add, c, di).to_scalars(),
    eval_binary(@ir.BinOp::Add, c, dense_i).to_scalars(),
  )
  // Unary numeric / probe kernels materialise the dictionary column.
  assert_eq(
    eval_unary(@ir.UnOp::Neg, di).to_scalars(),
    eval_unary(@ir.UnOp::Neg, dense_i).to_scalars(),
  )
  let df = kernel_dict_series(
    "f",
    @types.DataType::Float,
    [@types.Scalar::Float(1.5), @types.Scalar::Float(-2.5)],
    [(0, true), (1, true), (0, false)],
  )
  let dense_f = Series::from_float_options("f", [Some(1.5), Some(-2.5), None])
  assert_eq(
    eval_unary(@ir.UnOp::Abs, df).to_scalars(),
    eval_unary(@ir.UnOp::Abs, dense_f).to_scalars(),
  )
  assert_eq(
    eval_unary(@ir.UnOp::IsNan, df).to_scalars(),
    eval_unary(@ir.UnOp::IsNan, dense_f).to_scalars(),
  )
}
