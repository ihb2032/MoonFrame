///|
test "rows_equal compares flat key columns and validity" {
  let ints = i64_keys([Some(1), None, Some(2)])
  assert_true(rows_equal([ints], 0, [ints], 0))
  assert_false(rows_equal([ints], 0, [ints], 2))
  assert_true(rows_equal([ints], 1, [ints], 1))
  let ints_b = i64_keys([Some(1), Some(2), Some(2)])
  assert_false(rows_equal([ints], 1, [ints_b], 1))
  assert_false(rows_equal([ints], 0, [ints_b], 1))

  let floats = f64_keys([
    Some(0.0 / 0.0),
    Some(-(0.0 / 0.0)),
    Some(-0.0),
    Some(0.0),
    Some(1.5),
    None,
  ])
  assert_true(rows_equal([floats], 0, [floats], 1))
  assert_true(rows_equal([floats], 2, [floats], 3))
  assert_false(rows_equal([floats], 0, [floats], 2))
  assert_false(rows_equal([floats], 0, [floats], 5))
  assert_true(rows_equal([floats], 5, [floats], 5))

  let bools = bool_keys([Some(true), Some(false), None])
  assert_true(rows_equal([bools], 0, [bools], 0))
  assert_false(rows_equal([bools], 0, [bools], 1))
  assert_true(rows_equal([bools], 2, [bools], 2))

  let strs = str_opt_keys([Some("a"), None, Some("a"), Some("b")])
  assert_true(rows_equal([strs], 0, [strs], 2))
  assert_false(rows_equal([strs], 0, [strs], 3))
  assert_false(rows_equal([strs], 0, [strs], 1))
  assert_true(rows_equal([strs], 1, [strs], 1))

  let decs = dec_keys([
    Some(dec_of("1.0")),
    Some(dec_of("1.00")),
    Some(@types.Dec128::nan()),
    Some(@types.Dec128::nan().neg()),
    Some(@types.Dec128::zero(neg=true)),
    Some(@types.Dec128::zero()),
    Some(dec_of("2")),
    None,
  ])
  assert_true(rows_equal([decs], 0, [decs], 1))
  assert_true(rows_equal([decs], 2, [decs], 3))
  assert_true(rows_equal([decs], 4, [decs], 5))
  assert_false(rows_equal([decs], 0, [decs], 6))
  assert_false(rows_equal([decs], 0, [decs], 7))
  assert_true(rows_equal([decs], 7, [decs], 7))
}

///|
test "rows_equal handles nested columns, shape mismatches and wildcard" {
  let lists = list_keys()
  assert_true(rows_equal([lists], 0, [lists], 3))
  assert_false(rows_equal([lists], 0, [lists], 2))
  assert_false(rows_equal([lists], 0, [lists], 1))
  assert_true(rows_equal([lists], 1, [lists], 1))

  let structs = struct_keys()
  assert_true(rows_equal([structs], 0, [structs], 3))
  assert_false(rows_equal([structs], 0, [structs], 2))
  assert_false(rows_equal([structs], 0, [structs], 1))

  let ints = i64_keys([Some(1)])
  let strs = str_keys(["a"])
  assert_false(rows_equal([ints], 0, [ints, strs], 0))
  assert_true(rows_equal([], 0, [], 0))
  // Mismatched physical variants compare unequal (defensive arm).
  let floats = f64_keys([Some(1.0)])
  assert_false(rows_equal([ints], 0, [floats], 0))
}
