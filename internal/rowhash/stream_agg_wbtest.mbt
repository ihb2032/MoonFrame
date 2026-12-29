///|
/// Compare two scalar cell arrays exactly (float NaN equals NaN, otherwise
/// float bits must agree so signed zeros are distinguished).
fn cells_exact(a : Array[@types.Scalar], b : Array[@types.Scalar]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    let same = match (a[i], b[i]) {
      (@types.Scalar::Null, @types.Scalar::Null) => true
      (@types.Scalar::Int(x), @types.Scalar::Int(y)) => x == y
      (@types.Scalar::Float(x), @types.Scalar::Float(y)) =>
        if x.is_nan() {
          y.is_nan()
        } else {
          x.reinterpret_as_uint64() == y.reinterpret_as_uint64()
        }
      (@types.Scalar::Bool(x), @types.Scalar::Bool(y)) => x == y
      (@types.Scalar::String(x), @types.Scalar::String(y)) => x == y
      (@types.Scalar::Date(x), @types.Scalar::Date(y)) => x == y
      (@types.Scalar::Timestamp(x), @types.Scalar::Timestamp(y)) => x == y
      (@types.Scalar::Duration(x), @types.Scalar::Duration(y)) => x == y
      (@types.Scalar::Decimal(x), @types.Scalar::Decimal(y)) =>
        decimal_key_equal(x, y)
      (@types.Scalar::List(x), @types.Scalar::List(y)) =>
        cells_exact(x.cells(), y.cells())
      (@types.Scalar::Struct(x), @types.Scalar::Struct(y)) => {
        let xs = x.fields()
        let ys = y.fields()
        xs.length() == ys.length() &&
        ({
          let mut same = true
          for i in 0..<xs.length() {
            if xs[i].name() != ys[i].name() ||
              !cells_exact([xs[i].value()], [ys[i].value()]) {
              same = false
            }
          }
          same
        })
      }
      _ => false
    }
    if !same {
      return false
    }
  }
  true
}

///|
fn nan() -> Double {
  0.0 / 0.0
}

///|
/// Feed `value` through `StreamAgg` in chunks alongside a key column and
/// compare the drained cells with the whole-frame `stream_aggregate` oracle
/// over a `RowTable` built over the same key column.
fn check_stream_agg(
  keys : @series.Series,
  value : @series.Series,
  op : @series.ReduceOp,
) -> Unit raise {
  let n = value.len()
  let table = RowTable::build([keys], n)
  let oracle = match stream_aggregate(value, table, op) {
    Some(cells) => cells
    None => fail("oracle unexpectedly declined")
  }
  let groups = StreamGroups::new(1)
  let acc = match StreamAgg::create(value, op) {
    Some(acc) => acc
    None => fail("stream state unexpectedly declined")
  }
  // Split into chunks at irregular boundaries so groups span batches.
  let cuts : Array[Int32] = [0, 2, 3, 6, 9, n]
  for c in 0..<(cuts.length() - 1) {
    let start = cuts[c]
    if start >= n {
      continue
    }
    let end = if cuts[c + 1] < n { cuts[c + 1] } else { n }
    let len = end - start
    let chunk_keys = keys.slice_series(start, len)
    let chunk_value = value.slice_series(start, len)
    let gids = groups.insert_batch([chunk_keys], len)
    acc.push(chunk_value, gids, groups.ngroups())
  }
  assert_eq(groups.ngroups(), table.ngroups())
  assert_true(cells_exact(acc.finish(groups.ngroups()), oracle))
}

///|
test "StreamGroups assigns the RowTable group ids across arbitrary batches" {
  // Multi-column keys with a null, folded floats (+0 / -0 / NaN payloads)
  // and repeated strings crossing batch boundaries.
  let ki = @series.Series::from_int_options("i", [
    Some(1L),
    None,
    Some(2L),
    Some(1L),
    None,
    Some(3L),
    Some(2L),
    Some(1L),
    Some(3L),
  ])
  let kf = @series.Series::from_float_options("f", [
    Some(0.0),
    Some(1.0),
    Some(-0.0),
    Some(0.0),
    Some(1.0),
    Some(nan()),
    Some(nan()),
    Some(-0.0),
    None,
  ])
  let ks = @series.Series::from_string_options("s", [
    Some("a"),
    Some("b"),
    Some("a"),
    None,
    Some("b"),
    Some("c"),
    Some("a"),
    Some("a"),
    Some("c"),
  ])
  let keys : Array[@series.Series] = [ki, kf, ks]
  let full = RowTable::build(keys, 9)
  let groups = StreamGroups::new(3)
  let cuts : Array[Int32] = [0, 2, 5, 5, 7, 9]
  for c in 0..<(cuts.length() - 1) {
    let start = cuts[c]
    let len = cuts[c + 1] - start
    if len == 0 {
      assert_true(groups.insert_batch([], 0).is_empty())
      continue
    }
    let slice : Array[@series.Series] = []
    for key in keys {
      slice.push(key.slice_series(start, len))
    }
    let gids = groups.insert_batch(slice, len)
    for i in 0..<len {
      assert_eq(gids[i], full.group_of_rows()[start + i])
    }
  }
  assert_eq(groups.ngroups(), full.ngroups())
  // Representative cells match the full table's representative row cells
  // under the canonical key equality.
  for key_index, key in keys {
    let cells = groups.representative_cells(key_index)
    for gi in 0..<groups.ngroups() {
      let rep = full.representative(gi)
      assert_true(
        scalar_key_equal(
          cells[gi],
          @column.storage_get_total(key.storage(), rep),
        ),
      )
    }
  }
}

///|
test "StreamGroups grows across many groups and groups keyless rows together" {
  // More distinct keys than the initial capacity's 2/3 load forces several
  // rehashes; the direct ids still follow first appearance.
  let distinct : Array[Int64] = []
  for i in 0..<60 {
    distinct.push(i.to_int64())
  }
  let keys = @series.Series::from_ints("k", distinct)
  let groups = StreamGroups::new(1)
  let first = groups.insert_batch([keys.slice_series(0, 30)], 30)
  let second = groups.insert_batch([keys.slice_series(30, 30)], 30)
  assert_eq(groups.ngroups(), 60)
  for i in 0..<30 {
    assert_eq(first[i], i)
    assert_eq(second[i], i + 30)
  }
  // Negative row counts clamp to zero rows.
  assert_true(groups.insert_batch([keys], -3).is_empty())

  // A keyless grouping puts every non-empty batch in group zero.
  let keyless = StreamGroups::new(0)
  assert_true(keyless.insert_batch([], 0).is_empty())
  assert_eq(keyless.ngroups(), 0)
  let gids = keyless.insert_batch([], 4)
  assert_eq(gids, [0, 0, 0, 0])
  assert_eq(keyless.ngroups(), 1)
  assert_eq(keyless.insert_batch([], 2), [0, 0])
  assert_eq(keyless.ngroups(), 1)
}

///|
test "StreamAgg agrees with the whole-frame oracle for every composable op" {
  let keys = @series.Series::from_ints("k", [1L, 1L, 1L, 2L, 2L, 2L, 3L, 3L, 4L])
  let ints = @series.Series::from_int_options("v", [
    Some(4L),
    None,
    Some(-2L),
    Some(7L),
    Some(5L),
    Some(1L),
    None,
    None,
    Some(0L),
  ])
  let floats = @series.Series::from_float_options("v", [
    Some(1.5),
    None,
    Some(2.5),
    Some(0.0),
    Some(-0.0),
    Some(nan()),
    None,
    None,
    Some(-3.25),
  ])
  let decs = @series.Series::from_decimals("v", [
    Some(dec_of("1.5")),
    None,
    Some(dec_of("2.25")),
    Some(@types.Dec128::nan()),
    Some(dec_of("0.5")),
    Some(dec_of("1.5")),
    None,
    None,
    Some(dec_of("-1")),
  ])
  let bools = @series.Series::from_bool_options("v", [
    Some(true),
    None,
    Some(false),
    Some(true),
    Some(true),
    Some(false),
    None,
    None,
    Some(true),
  ])
  let strings = @series.Series::from_string_options("v", [
    Some("b"),
    None,
    Some("a"),
    Some("c"),
    Some("a"),
    Some("d"),
    None,
    None,
    Some("a"),
  ])
  let int_ops : Array[@series.ReduceOp] = [
    @series.ReduceOp::Count,
    @series.ReduceOp::Sum,
    @series.ReduceOp::Min,
    @series.ReduceOp::Max,
    @series.ReduceOp::Mean,
    @series.ReduceOp::Var,
    @series.ReduceOp::Std,
    @series.ReduceOp::First,
    @series.ReduceOp::Last,
  ]
  for op in int_ops {
    check_stream_agg(keys, ints, op)
    check_stream_agg(keys, floats, op)
  }
  let dec_ops : Array[@series.ReduceOp] = [
    @series.ReduceOp::Count,
    @series.ReduceOp::Sum,
    @series.ReduceOp::Min,
    @series.ReduceOp::Max,
    @series.ReduceOp::First,
    @series.ReduceOp::Last,
  ]
  for op in dec_ops {
    check_stream_agg(keys, decs, op)
  }
  let total_ops : Array[@series.ReduceOp] = [
    @series.ReduceOp::Count,
    @series.ReduceOp::Min,
    @series.ReduceOp::Max,
    @series.ReduceOp::First,
    @series.ReduceOp::Last,
  ]
  for op in total_ops {
    check_stream_agg(keys, bools, op)
    check_stream_agg(keys, strings, op)
  }
}

///|
test "StreamAgg::create declines unsupported ops and physical dtypes" {
  let ints = @series.Series::from_ints("v", [1L, 2L, 3L, 4L, 5L, 6L])
  let floats = @series.Series::from_floats("v", [1.0, 2.0])
  let decs = @series.Series::from_decimals("v", [
    Some(dec_of("1")),
    Some(dec_of("2")),
  ])
  let bools = @series.Series::from_bools("v", [true, false])
  let strings = @series.Series::from_strings("v", ["a", "b"])
  let dates = @series.Series::from_date_options("v", [Some(1L), Some(2L)])
  // Median / quantile stream on numeric columns; an out-of-range q and a
  // non-numeric column decline to the buffered path's exact error.
  let order_ops : Array[@series.ReduceOp] = [
    @series.ReduceOp::Median,
    @series.ReduceOp::Quantile(0.5, @series.QuantileInterpolation::Linear),
  ]
  for op in order_ops {
    assert_true(StreamAgg::create(ints, op) is Some(_))
    assert_true(StreamAgg::create(floats, op) is Some(_))
    assert_true(StreamAgg::create(decs, op) is None)
    assert_true(StreamAgg::create(bools, op) is None)
    assert_true(StreamAgg::create(strings, op) is None)
    assert_true(StreamAgg::create(dates, op) is None)
  }
  assert_true(
    StreamAgg::create(
      ints,
      @series.ReduceOp::Quantile(1.5, @series.QuantileInterpolation::Nearest),
    )
    is None,
  )
  assert_true(
    StreamAgg::create(
      ints,
      @series.ReduceOp::Quantile(nan(), @series.QuantileInterpolation::Linear),
    )
    is None,
  )
  // Distinct / arg / mode stream over every physical dtype.
  let total_ops : Array[@series.ReduceOp] = [
    @series.ReduceOp::NUnique,
    @series.ReduceOp::ArgMin,
    @series.ReduceOp::ArgMax,
    @series.ReduceOp::Mode,
  ]
  for op in total_ops {
    assert_true(StreamAgg::create(ints, op) is Some(_))
    assert_true(StreamAgg::create(floats, op) is Some(_))
    assert_true(StreamAgg::create(decs, op) is Some(_))
    assert_true(StreamAgg::create(bools, op) is Some(_))
    assert_true(StreamAgg::create(strings, op) is Some(_))
    assert_true(StreamAgg::create(dates, op) is Some(_))
  }
  // Mean / variance / std refuse decimal, temporal and non-numeric columns.
  let numeric_ops : Array[@series.ReduceOp] = [
    @series.ReduceOp::Mean,
    @series.ReduceOp::Var,
    @series.ReduceOp::Std,
  ]
  for op in numeric_ops {
    assert_true(StreamAgg::create(ints, op) is Some(_))
    assert_true(StreamAgg::create(floats, op) is Some(_))
    assert_true(StreamAgg::create(decs, op) is None)
    assert_true(StreamAgg::create(bools, op) is None)
    assert_true(StreamAgg::create(strings, op) is None)
    assert_true(StreamAgg::create(dates, op) is None)
  }
  // Sum streams Int / Float / Decimal only.
  assert_true(StreamAgg::create(decs, @series.ReduceOp::Sum) is Some(_))
  assert_true(StreamAgg::create(bools, @series.ReduceOp::Sum) is None)
  assert_true(StreamAgg::create(strings, @series.ReduceOp::Sum) is None)
  assert_true(StreamAgg::create(dates, @series.ReduceOp::Sum) is None)
  // Temporal riders stream their order / total / positional ops.
  assert_true(StreamAgg::create(dates, @series.ReduceOp::Min) is Some(_))
  assert_true(StreamAgg::create(dates, @series.ReduceOp::Max) is Some(_))
  assert_true(StreamAgg::create(dates, @series.ReduceOp::Count) is Some(_))
  assert_true(StreamAgg::create(dates, @series.ReduceOp::First) is Some(_))
  assert_true(StreamAgg::create(dates, @series.ReduceOp::Last) is Some(_))
}

///|
test "StreamAgg variance rescue and scalar helpers cover their edge branches" {
  // Huge finite opposite values make the second Welford update overflow:
  // the finite-only saturation rescue reports +inf rather than a negative
  // variance / NaN.
  let keys = @series.Series::from_ints("k", [1L, 1L])
  let huge = @series.Series::from_floats("v", [1.0e308, -1.0e308])
  let groups = StreamGroups::new(1)
  let gids = groups.insert_batch([keys], 2)
  let var_acc = match StreamAgg::create(huge, @series.ReduceOp::Var) {
    Some(a) => a
    None => fail("var state expected")
  }
  var_acc.push(huge, gids, groups.ngroups())
  let var_cells = var_acc.finish(groups.ngroups())
  assert_true(var_cells[0] is @types.Scalar::Float(v) && v == @double.infinity)
  let std_acc = match StreamAgg::create(huge, @series.ReduceOp::Std) {
    Some(a) => a
    None => fail("std state expected")
  }
  std_acc.push(huge, gids, groups.ngroups())
  let std_cells = std_acc.finish(groups.ngroups())
  assert_true(std_cells[0] is @types.Scalar::Float(v) && v == @double.infinity)
  // The scalar helpers' fall-through branches: mismatched add leaves the
  // accumulator, the NaN probe ignores non-floating cells, and the numeric
  // reader yields None for a null cell.
  assert_true(
    add_scalar(@types.Scalar::Int(3L), @types.Scalar::Bool(true))
    is @types.Scalar::Int(3L),
  )
  assert_true(
    add_scalar(@types.Scalar::Bool(true), @types.Scalar::Bool(true))
    is @types.Scalar::Bool(true),
  )
  assert_false(is_nan_scalar(@types.Scalar::Int(1L)))
  assert_true(is_nan_scalar(@types.Scalar::Decimal(@types.Dec128::nan())))
  assert_false(is_nan_scalar(@types.Scalar::Decimal(dec_of("1.0"))))
  assert_true(numeric_double(@types.Scalar::Null) is None)
}

///|
test "typed stream key comparison matches canonical scalar keys" {
  let ints = @series.Series::from_int_options("i", [
    Some(7L),
    None,
    Some(9L),
    Some(7L),
  ])
  assert_true(column_cell_equals_scalar(ints, 0, @types.Scalar::Int(7L)))
  assert_false(column_cell_equals_scalar(ints, 0, @types.Scalar::Int(8L)))
  assert_true(column_cell_equals_scalar(ints, 1, @types.Scalar::Null))
  assert_false(column_cell_equals_scalar(ints, 0, @types.Scalar::Null))
  assert_false(column_cell_equals_scalar(ints, 1, @types.Scalar::Int(7L)))
  // The I64 riders share one value bucket in the canonical key equality.
  assert_true(column_cell_equals_scalar(ints, 0, @types.Scalar::Date(7L)))
  assert_false(column_cell_equals_scalar(ints, 0, @types.Scalar::Float(7.0)))
  let dates = @series.Series::from_date_options("d", [Some(5L), Some(6L)])
  assert_true(column_cell_equals_scalar(dates, 0, @types.Scalar::Date(5L)))
  assert_false(column_cell_equals_scalar(dates, 0, @types.Scalar::Date(6L)))
  assert_false(column_cell_equals_scalar(dates, 0, @types.Scalar::Bool(true)))

  let nan = 0.0 / 0.0
  let floats = @series.Series::from_float_options("f", [
    Some(nan),
    Some(-0.0),
    Some(1.5),
    None,
  ])
  assert_true(column_cell_equals_scalar(floats, 0, @types.Scalar::Float(nan)))
  assert_true(column_cell_equals_scalar(floats, 1, @types.Scalar::Float(0.0)))
  assert_false(column_cell_equals_scalar(floats, 2, @types.Scalar::Float(2.5)))
  assert_false(column_cell_equals_scalar(floats, 2, @types.Scalar::Int(1L)))
  assert_true(column_cell_equals_scalar(floats, 3, @types.Scalar::Null))

  let bools = @series.Series::from_bool_options("b", [
    Some(true),
    Some(false),
    None,
  ])
  assert_true(column_cell_equals_scalar(bools, 0, @types.Scalar::Bool(true)))
  assert_false(column_cell_equals_scalar(bools, 0, @types.Scalar::Bool(false)))
  assert_false(column_cell_equals_scalar(bools, 1, @types.Scalar::Int(0L)))

  let strs = @series.Series::from_string_options("s", [
    Some("alpha"),
    Some("beta"),
    None,
  ])
  assert_true(
    column_cell_equals_scalar(strs, 0, @types.Scalar::String("alpha")),
  )
  assert_false(
    column_cell_equals_scalar(strs, 0, @types.Scalar::String("beta")),
  )
  assert_false(column_cell_equals_scalar(strs, 1, @types.Scalar::Int(1L)))

  let decs = @series.Series::from_decimals("dec", [
    Some(dec_of("1.0")),
    Some(dec_of("2")),
    None,
  ])
  assert_true(
    column_cell_equals_scalar(decs, 0, @types.Scalar::Decimal(dec_of("1.00"))),
  )
  assert_false(
    column_cell_equals_scalar(decs, 1, @types.Scalar::Decimal(dec_of("1.0"))),
  )
  assert_false(column_cell_equals_scalar(decs, 1, @types.Scalar::Int(2L)))

  // Nested columns fall back to the recursive scalar key comparison.
  let lists = list_keys()
  let list_cell = @column.storage_get_total(lists.storage(), 0)
  assert_true(column_cell_equals_scalar(lists, 0, list_cell))
  assert_true(column_cell_equals_scalar(lists, 3, list_cell))
  assert_false(column_cell_equals_scalar(lists, 2, list_cell))
  assert_true(column_cell_equals_scalar(lists, 1, @types.Scalar::Null))
  let structs = struct_keys()
  let struct_cell = @column.storage_get_total(structs.storage(), 0)
  assert_true(column_cell_equals_scalar(structs, 3, struct_cell))
  assert_false(column_cell_equals_scalar(structs, 2, struct_cell))
  // Nested data has no flat cell comparator; callers route it through the
  // scalar fallback above, while the helper's own nested arm asserts false.
  assert_false(data_cell_equals_scalar(lists.storage().data(), 0, list_cell))
  assert_false(
    data_cell_equals_scalar(structs.storage().data(), 0, struct_cell),
  )

  // Dictionary-backed keys compare the entry at the row's code.
  let dict = rowdict_series(
    "dict",
    @types.DataType::String,
    [@types.Scalar::String("alpha"), @types.Scalar::String("beta")],
    [(0, true), (1, true), (0, false)],
  )
  assert_true(
    column_cell_equals_scalar(dict, 0, @types.Scalar::String("alpha")),
  )
  assert_false(
    column_cell_equals_scalar(dict, 1, @types.Scalar::String("alpha")),
  )
  assert_true(column_cell_equals_scalar(dict, 2, @types.Scalar::Null))

  // Constant-backed keys read the materialised buffer.
  let const_series = @series.Series::from_constant(
    "c",
    @types.DataType::Int,
    @types.Scalar::Int(5L),
    3,
  ).unwrap()
  assert_true(
    column_cell_equals_scalar(const_series, 1, @types.Scalar::Int(5L)),
  )
  assert_false(
    column_cell_equals_scalar(const_series, 1, @types.Scalar::Int(6L)),
  )
}

///|
test "stream_row_equals_cells checks every key column in order" {
  let a = @series.Series::from_int_options("a", [Some(1L), Some(1L), None])
  let b = @series.Series::from_string_options("b", [
    Some("x"),
    Some("y"),
    Some("x"),
  ])
  let cells : Array[@types.Scalar] = [
    @types.Scalar::Int(1L),
    @types.Scalar::String("x"),
  ]
  assert_true(stream_row_equals_cells([a, b], 0, cells))
  assert_false(stream_row_equals_cells([a, b], 1, cells))
  let null_cells : Array[@types.Scalar] = [
    @types.Scalar::Null,
    @types.Scalar::String("x"),
  ]
  assert_true(stream_row_equals_cells([a, b], 2, null_cells))
  assert_false(stream_row_equals_cells([a, b], 0, null_cells))
}

///|
test "StreamGroups groups dictionary keys across batches with typed compare" {
  let dict = rowdict_series(
    "d",
    @types.DataType::String,
    [@types.Scalar::String("alpha"), @types.Scalar::String("beta")],
    [
      (0, true),
      (1, true),
      (0, true),
      (0, false),
      (1, true),
      (0, true),
      (1, false),
    ],
  )
  let groups = StreamGroups::new(1)
  let g0 = groups.insert_batch([dict.slice_series(0, 3)], 3)
  assert_eq(g0, [0, 1, 0])
  let g1 = groups.insert_batch([dict.slice_series(3, 4)], 4)
  assert_eq(g1, [2, 1, 0, 2])
  assert_eq(groups.ngroups(), 3)
  let rep = groups.representative_cells(0)
  assert_true(
    cells_exact(rep, [
      @types.Scalar::String("alpha"),
      @types.Scalar::String("beta"),
      @types.Scalar::Null,
    ]),
  )
}

///|
/// The eager per-group oracle for the reductions `stream_aggregate` declines:
/// resolve `value.reducer_for(op)` and fold each group's rows in ascending
/// row order through the reducer — the same call the eager group-by path
/// makes.
fn reducer_cells(
  value : @series.Series,
  table : RowTable,
  op : @series.ReduceOp,
) -> Array[@types.Scalar] raise {
  let ng = table.ngroups()
  let group_of = table.group_of_rows()
  let members : Array[Array[Int32]] = []
  for _ in 0..<ng {
    members.push([])
  }
  for r in 0..<group_of.length() {
    members[group_of[r]].push(r)
  }
  let (reducer, _) = value.reducer_for(op)
  let cells : Array[@types.Scalar] = []
  for g in 0..<ng {
    let rows = members[g]
    cells.push(reducer(rows.length(), k => rows[k]))
  }
  cells
}

///|
fn check_stream_agg_reducer(
  keys : @series.Series,
  value : @series.Series,
  op : @series.ReduceOp,
) -> Unit raise {
  let n = value.len()
  let table = RowTable::build([keys], n)
  let oracle = reducer_cells(value, table, op)
  let groups = StreamGroups::new(1)
  let acc = match StreamAgg::create(value, op) {
    Some(acc) => acc
    None => fail("stream state unexpectedly declined")
  }
  let cuts : Array[Int32] = [0, 2, 3, 6, 9, n]
  for c in 0..<(cuts.length() - 1) {
    let start = cuts[c]
    if start >= n {
      continue
    }
    let end = if cuts[c + 1] < n { cuts[c + 1] } else { n }
    let len = end - start
    let chunk_keys = keys.slice_series(start, len)
    let chunk_value = value.slice_series(start, len)
    let gids = groups.insert_batch([chunk_keys], len)
    acc.push(chunk_value, gids, groups.ngroups())
  }
  assert_eq(groups.ngroups(), table.ngroups())
  assert_true(cells_exact(acc.finish(groups.ngroups()), oracle))
}

///|
test "StreamAgg distinct, arg, and mode reductions match the eager reducers" {
  let keys = @series.Series::from_ints("k", [1L, 1L, 1L, 2L, 2L, 2L, 3L, 3L, 4L])
  let ints = @series.Series::from_int_options("v", [
    Some(4L),
    None,
    Some(-2L),
    Some(7L),
    Some(5L),
    Some(1L),
    None,
    None,
    Some(0L),
  ])
  let floats = @series.Series::from_float_options("v", [
    Some(1.5),
    None,
    Some(2.5),
    Some(0.0),
    Some(-0.0),
    Some(nan()),
    None,
    None,
    Some(-3.25),
  ])
  let decs = @series.Series::from_decimals("v", [
    Some(dec_of("1.5")),
    None,
    Some(dec_of("2.25")),
    Some(@types.Dec128::nan()),
    Some(dec_of("0.5")),
    Some(dec_of("1.5")),
    None,
    None,
    Some(dec_of("-1")),
  ])
  let bools = @series.Series::from_bool_options("v", [
    Some(true),
    None,
    Some(false),
    Some(true),
    Some(true),
    Some(false),
    None,
    None,
    Some(true),
  ])
  let strings = @series.Series::from_string_options("v", [
    Some("b"),
    None,
    Some("a"),
    Some("c"),
    Some("a"),
    Some("d"),
    None,
    None,
    Some("a"),
  ])
  let dates = @series.Series::from_date_options("v", [
    Some(10L),
    None,
    Some(3L),
    Some(5L),
    Some(5L),
    Some(7L),
    None,
    None,
    Some(1L),
  ])
  let all_ops : Array[@series.ReduceOp] = [
    @series.ReduceOp::NUnique,
    @series.ReduceOp::ArgMin,
    @series.ReduceOp::ArgMax,
    @series.ReduceOp::Mode,
  ]
  for op in all_ops {
    check_stream_agg_reducer(keys, ints, op)
    check_stream_agg_reducer(keys, floats, op)
    check_stream_agg_reducer(keys, decs, op)
    check_stream_agg_reducer(keys, bools, op)
    check_stream_agg_reducer(keys, strings, op)
    check_stream_agg_reducer(keys, dates, op)
  }
}

///|
test "StreamAgg mode tie handling and NaN/signed-zero spelling" {
  let one_group = @series.Series::from_ints("k", [1L, 1L, 1L, 1L])
  let ab = @series.Series::from_strings("v", ["A", "B", "B", "A"])
  for
    op in [
      @series.ReduceOp::NUnique,
      @series.ReduceOp::ArgMin,
      @series.ReduceOp::ArgMax,
      @series.ReduceOp::Mode,
    ] {
    check_stream_agg_reducer(one_group, ab, op)
  }
  // The tie at count 2 goes to the earlier first occurrence (A at k=0),
  // reached by the equal-count earlier-position leg.
  let keys = @series.Series::from_ints("k", [1L, 1L, 1L, 1L])
  let groups = StreamGroups::new(1)
  let gids = groups.insert_batch([keys], 4)
  let acc = match StreamAgg::create(ab, @series.ReduceOp::Mode) {
    Some(acc) => acc
    None => fail("mode state expected")
  }
  acc.push(ab, gids, groups.ngroups())
  let cells = acc.finish(groups.ngroups())
  assert_true(cells[0] is @types.Scalar::String("A"))
  // Folded float spellings: the first-appearing spelling wins the tie and
  // the output keeps it (-0.0 stays -0.0), while n_unique counts 0 and NaN
  // as one bucket each.
  let pos = @series.Series::from_floats("v", [0.0, -0.0, nan(), nan()])
  let neg = @series.Series::from_floats("v", [-0.0, 0.0, nan(), nan()])
  let k2 = @series.Series::from_ints("k", [1L, 1L, 1L, 1L])
  for value in [pos, neg] {
    for op in [@series.ReduceOp::NUnique, @series.ReduceOp::Mode] {
      check_stream_agg_reducer(k2, value, op)
    }
  }
  let neg_acc = match StreamAgg::create(neg, @series.ReduceOp::Mode) {
    Some(acc) => acc
    None => fail("mode state expected")
  }
  let g2 = StreamGroups::new(1)
  let gids2 = g2.insert_batch([k2], 4)
  neg_acc.push(neg, gids2, g2.ngroups())
  let neg_cells = neg_acc.finish(g2.ngroups())
  assert_true(
    neg_cells[0] is @types.Scalar::Float(v) &&
    v.reinterpret_as_uint64() == (-0.0).reinterpret_as_uint64(),
  )
  // arg_min / arg_max count every group row in their position `k` (nulls
  // included) and keep the earliest of equal extrema.
  let with_nulls = @series.Series::from_int_options("v", [
    None,
    Some(5L),
    Some(3L),
    Some(3L),
    None,
  ])
  let k5 = @series.Series::from_ints("k", [1L, 1L, 1L, 1L, 1L])
  for op in [@series.ReduceOp::ArgMin, @series.ReduceOp::ArgMax] {
    check_stream_agg_reducer(k5, with_nulls, op)
  }
  let arg_acc = match StreamAgg::create(with_nulls, @series.ReduceOp::ArgMin) {
    Some(acc) => acc
    None => fail("arg state expected")
  }
  let g5 = StreamGroups::new(1)
  let gids5 = g5.insert_batch([k5], 5)
  arg_acc.push(with_nulls, gids5, g5.ngroups())
  let arg_cells = arg_acc.finish(g5.ngroups())
  assert_true(arg_cells[0] is @types.Scalar::Int(2L))
  // An all-null group yields null for arg / mode and one distinct value for
  // n_unique.
  let all_null = @series.Series::from_int_options("v", [None, None, None])
  let k3 = @series.Series::from_ints("k", [1L, 1L, 1L])
  for
    op in [
      @series.ReduceOp::NUnique,
      @series.ReduceOp::ArgMin,
      @series.ReduceOp::ArgMax,
      @series.ReduceOp::Mode,
    ] {
    check_stream_agg_reducer(k3, all_null, op)
  }
}

///|
test "StreamAgg distinct and mode keys nested cells canonically" {
  let keys = @series.Series::from_ints("k", [1L, 1L, 1L, 1L, 2L, 2L])
  let lists = @series.Series::from_scalars(
    "v",
    [
      lv([@types.Scalar::Int(1)]),
      lv([@types.Scalar::Int(1)]),
      lv([@types.Scalar::Int(2)]),
      @types.Scalar::Null,
      lv([@types.Scalar::Int(1)]),
      lv([@types.Scalar::Int(1)]),
    ],
    dtype=list_dtype(),
  )
  for
    op in [
      @series.ReduceOp::NUnique,
      @series.ReduceOp::ArgMin,
      @series.ReduceOp::ArgMax,
      @series.ReduceOp::Mode,
    ] {
    check_stream_agg_reducer(keys, lists, op)
  }
}

///|
test "DistinctKey hash_combine keeps canonical keys together" {
  let a = DistinctKey::{ gid: 2, cell: @types.Scalar::Float(0.0), }
  let b = DistinctKey::{ gid: 2, cell: @types.Scalar::Float(-0.0), }
  let c = DistinctKey::{ gid: 3, cell: @types.Scalar::Float(0.0), }
  let h1 = Hasher(seed=0)
  h1.combine(a)
  let h2 = Hasher(seed=0)
  h2.combine(b)
  assert_eq(h1.finalize(), h2.finalize())
  let h3 = Hasher(seed=0)
  h3.combine(c)
  assert_true(h1.finalize() != h3.finalize())
  assert_eq(Hash::hash(a), Hash::hash(b))
}

///|
test "StreamAgg median and quantile match the eager reducers" {
  let keys = @series.Series::from_ints("k", [1L, 1L, 1L, 2L, 2L, 2L, 3L, 3L, 4L])
  let ints = @series.Series::from_int_options("v", [
    Some(4L),
    None,
    Some(-2L),
    Some(7L),
    Some(5L),
    Some(1L),
    None,
    None,
    Some(0L),
  ])
  let floats = @series.Series::from_float_options("v", [
    Some(1.5),
    None,
    Some(2.5),
    Some(0.0),
    Some(-0.0),
    Some(nan()),
    None,
    None,
    Some(-3.25),
  ])
  let no_nan = @series.Series::from_float_options("v", [
    Some(3.0),
    Some(1.0),
    Some(2.0),
    Some(10.0),
    Some(20.0),
    None,
    Some(7.5),
    Some(-1.5),
    Some(4.0),
  ])
  let ops : Array[@series.ReduceOp] = [
    @series.ReduceOp::Median,
    @series.ReduceOp::Quantile(0.0, @series.QuantileInterpolation::Nearest),
    @series.ReduceOp::Quantile(0.25, @series.QuantileInterpolation::Nearest),
    @series.ReduceOp::Quantile(0.25, @series.QuantileInterpolation::Linear),
    @series.ReduceOp::Quantile(0.75, @series.QuantileInterpolation::Lower),
    @series.ReduceOp::Quantile(0.75, @series.QuantileInterpolation::Higher),
    @series.ReduceOp::Quantile(0.5, @series.QuantileInterpolation::Midpoint),
    @series.ReduceOp::Quantile(1.0, @series.QuantileInterpolation::Linear),
  ]
  for op in ops {
    check_stream_agg_reducer(keys, ints, op)
    check_stream_agg_reducer(keys, floats, op)
    check_stream_agg_reducer(keys, no_nan, op)
  }
}
