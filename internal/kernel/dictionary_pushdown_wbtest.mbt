// Whitebox pins for Dictionary-domain kernel pushdown: constant comparisons,
// `is_in` membership and string operations evaluate over the small value set
// once and map row codes, matching the dense kernels cell for cell.

///|
test "dictionary constant comparisons push down over the value set" {
  let ds = kernel_dict_series(
    "s",
    @types.DataType::String,
    [
      @types.Scalar::String("US"),
      @types.Scalar::String("CN"),
      @types.Scalar::String("us"),
    ],
    [(0, true), (1, true), (0, true), (1, false), (1, true)],
  )
  let dense_s = Series::from_string_options("s", [
    Some("US"),
    Some("CN"),
    Some("US"),
    None,
    Some("CN"),
  ])
  for
    verb in [
      @ir.BinOp::Eq,
      @ir.BinOp::Ne,
      @ir.BinOp::Lt,
      @ir.BinOp::Le,
      @ir.BinOp::Gt,
      @ir.BinOp::Ge,
    ] {
    for lit_value in ["US", "CN", "us"] {
      let lit = Series::from_strings("lit", [lit_value])
      assert_eq(
        eval_binary(verb, ds, lit).to_scalars(),
        eval_binary(verb, dense_s, lit).to_scalars(),
      )
      assert_eq(
        eval_binary(verb, lit, ds).to_scalars(),
        eval_binary(verb, lit, dense_s).to_scalars(),
      )
    }
  }
  let di = kernel_dict_series(
    "i",
    @types.DataType::Int,
    [@types.Scalar::Int(10), @types.Scalar::Int(20)],
    [(1, true), (0, true), (1, false), (0, true)],
  )
  let dense_i = Series::from_int_options("i", [
    Some(20),
    Some(10),
    None,
    Some(10),
  ])
  let lit_i = Series::from_ints("lit", [15L])
  for verb in [@ir.BinOp::Eq, @ir.BinOp::Lt, @ir.BinOp::Ge] {
    assert_eq(
      eval_binary(verb, di, lit_i).to_scalars(),
      eval_binary(verb, dense_i, lit_i).to_scalars(),
    )
    assert_eq(
      eval_binary(verb, lit_i, di).to_scalars(),
      eval_binary(verb, lit_i, dense_i).to_scalars(),
    )
  }
  let db = kernel_dict_series(
    "b",
    @types.DataType::Bool,
    [@types.Scalar::Bool(true), @types.Scalar::Bool(false)],
    [(0, true), (1, true), (0, false)],
  )
  let dense_b = Series::from_bool_options("b", [Some(true), Some(false), None])
  let lit_b = Series::from_bools("lit", [true])
  assert_eq(
    eval_binary(@ir.BinOp::Eq, db, lit_b).to_scalars(),
    eval_binary(@ir.BinOp::Eq, dense_b, lit_b).to_scalars(),
  )
}

///|
test "dictionary is_in evaluates membership over the value set once" {
  let ds = kernel_dict_series(
    "s",
    @types.DataType::String,
    [
      @types.Scalar::String("US"),
      @types.Scalar::String("CN"),
      @types.Scalar::String("JP"),
    ],
    [(0, true), (1, true), (0, true), (1, false), (2, true)],
  )
  let dense_s = Series::from_string_options("s", [
    Some("US"),
    Some("CN"),
    Some("US"),
    None,
    Some("JP"),
  ])
  let members : Array[@types.Scalar] = [
    @types.Scalar::String("US"),
    @types.Scalar::Null,
    @types.Scalar::String("JP"),
  ]
  assert_eq(
    eval_is_in(ds, members.exact_view()).to_scalars(),
    eval_is_in(dense_s, members.exact_view()).to_scalars(),
  )
  let empty_members : Array[@types.Scalar] = []
  assert_eq(
    eval_is_in(ds, empty_members.exact_view()).to_scalars(),
    eval_is_in(dense_s, empty_members.exact_view()).to_scalars(),
  )
  // Cross-type members leave the fast set and take the exact general path.
  let di = kernel_dict_series(
    "i",
    @types.DataType::Int,
    [@types.Scalar::Int(1), @types.Scalar::Int(2)],
    [(0, true), (1, true), (0, false)],
  )
  let dense_i = Series::from_int_options("i", [Some(1), Some(2), None])
  let cross : Array[@types.Scalar] = [
    @types.Scalar::Float(2.0),
    @types.Scalar::Int(1),
  ]
  assert_eq(
    eval_is_in(di, cross.exact_view()).to_scalars(),
    eval_is_in(dense_i, cross.exact_view()).to_scalars(),
  )
  // Float NaN members match nothing, nulls propagate, zero signs fold.
  let df = kernel_dict_series(
    "f",
    @types.DataType::Float,
    [
      @types.Scalar::Float(0.0),
      @types.Scalar::Float(1.5),
      @types.Scalar::Float(0.0 / 0.0),
    ],
    [(0, true), (1, true), (2, true), (0, false)],
  )
  let dense_f = Series::from_float_options("f", [
    Some(0.0),
    Some(1.5),
    Some(0.0 / 0.0),
    None,
  ])
  let f_members : Array[@types.Scalar] = [
    @types.Scalar::Float(-0.0),
    @types.Scalar::Float(0.0 / 0.0),
  ]
  assert_eq(
    eval_is_in(df, f_members.exact_view()).to_scalars(),
    eval_is_in(dense_f, f_members.exact_view()).to_scalars(),
  )
}

///|
test "dictionary string operations evaluate once over the value set" {
  let long = "REGION-us-abcdefghijklmnopqrst"
  let ds = kernel_dict_series(
    "s",
    @types.DataType::String,
    [
      @types.Scalar::String("us"),
      @types.Scalar::String(long),
      @types.Scalar::String("cn"),
    ],
    [(0, true), (1, true), (2, true), (0, false), (1, true)],
  )
  let dense = Series::from_string_options("s", [
    Some("us"),
    Some(long),
    Some("cn"),
    None,
    Some(long),
  ])
  let ops : Array[@ir.StrOp] = [
    @ir.StrOp::ToUppercase,
    @ir.StrOp::ToLowercase,
    @ir.StrOp::Contains("us"),
    @ir.StrOp::StartsWith("us"),
    @ir.StrOp::LenChars,
    @ir.StrOp::LenBytes,
    @ir.StrOp::ReplaceAll("u", "X"),
    @ir.StrOp::Extract("([A-Z]+)-([a-z]+)", 2),
  ]
  for op in ops {
    let got = eval_str(op, ds)
    assert_eq(got.to_scalars(), eval_str(op, dense).to_scalars())
  }
  // String-valued transforms stay a Dictionary over the transformed set.
  let upper = eval_str(@ir.StrOp::ToUppercase, ds)
  assert_eq(upper.storage_kind(), @column.StorageKind::Dictionary)
  assert_eq(upper.get(0), @types.Scalar::String("US"))
  assert_eq(upper.get(3), @types.Scalar::Null)
  // Extract can null a whole dictionary entry: those rows become null.
  let extracted = eval_str(@ir.StrOp::Extract("([A-Z]+)-([a-z]+)", 2), ds)
  assert_eq(extracted.get(0), @types.Scalar::Null)
  assert_eq(extracted.get(1), @types.Scalar::String("us"))
  // Empty dictionary / all-null rows and non-String refusal match dense.
  let empty = kernel_dict_series("e", @types.DataType::String, [], [
    (0, false),
    (0, false),
  ])
  let dense_empty = Series::from_string_options("e", [None, None])
  assert_eq(
    eval_str(@ir.StrOp::ToUppercase, empty).to_scalars(),
    eval_str(@ir.StrOp::ToUppercase, dense_empty).to_scalars(),
  )
  let ints = kernel_dict_series(
    "i",
    @types.DataType::Int,
    [@types.Scalar::Int(1)],
    [(0, true)],
  )
  let dense_i = Series::from_ints("i", [1])
  assert_eq(
    Ok(eval_str(@ir.StrOp::ToUppercase, ints)) catch {
      e => Err(e)
    },
    Ok(eval_str(@ir.StrOp::ToUppercase, dense_i)) catch {
      e => Err(e)
    },
  )
}

///|
test "dictionary cast is evaluated on the value set and stays transparent" {
  let ds = kernel_dict_series(
    "s",
    @types.DataType::String,
    [@types.Scalar::String("2"), @types.Scalar::String("3")],
    [(1, true), (0, false), (0, true)],
  )
  let dense = Series::from_string_options("s", [Some("3"), None, Some("2")])
  let casted = ds.cast(@types.DataType::Int)
  assert_eq(casted.storage_kind(), @column.StorageKind::Dictionary)
  assert_eq(casted.to_scalars(), dense.cast(@types.DataType::Int).to_scalars())
}
