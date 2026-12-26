// Whitebox pins for the quote-free CSV fast path: field geometry, direct
// typed builds (numeric / bool / string / rider pins, ragged and null
// cells), pruned reads, literal parse errors and the fallback boundaries
// where NyaCSV keeps the full quoting semantics.

///|
fn qf_cell_error(
  result : Result[@frame.DataFrame, @types.DataError],
  name : String,
  row : Int32,
  dtype : @types.DataType,
  text : String,
) -> Bool {
  match result {
    Err(
      @types.DataError::ParseError(
        @types.ParseErrorDetail::Cell(
          @types.CellParseLocation::Row,
          col,
          got_row,
          got_dtype,
          got_text,
        ),
      ),
    ) => col == name && got_row == row && got_dtype == dtype && got_text == text
    _ => false
  }
}

///|
test "quote-free fast path declines quotes, CR, non-ASCII and blank blocks" {
  assert_true(parse_quotefree_fields("\"a\",b\n", ',') is None)
  assert_true(parse_quotefree_fields("a,b\r\n", ',') is None)
  assert_true(parse_quotefree_fields("s\né\n", ',') is None)
  assert_true(parse_quotefree_fields("a；b\n", '；') is None)
  assert_true(parse_quotefree_fields("\n\n", ',') is None)
  // Every declined shape still reads through the NyaCSV fallback.
  let quoted = parse_csv_str("\"a\",b\n1,\"x,y\"\n")
  assert_eq(quoted.get_column("a").to_scalars(), [@types.Scalar::Int(1)])
  assert_eq(quoted.get_column("b").to_scalars(), [@types.Scalar::String("x,y")])
  let crlf = parse_csv_str("a,b\r\n1,2\r\n")
  assert_eq(crlf.nrows(), 1)
  assert_eq(crlf.get_column("a").to_scalars(), [@types.Scalar::Int(1)])
  let non_ascii = parse_csv_str("s\né\n")
  assert_eq(non_ascii.get_column("s").to_scalars(), [
    @types.Scalar::String("é"),
  ])
  let wide_delim = parse_csv_str(
    "a；b\n1；2\n",
    options=CsvReadOptions::CsvReadOptions(delimiter='；'),
  )
  assert_eq(wide_delim.get_column("a").to_scalars(), [@types.Scalar::Int(1)])
  assert_eq(wide_delim.get_column("b").to_scalars(), [@types.Scalar::Int(2)])
}

///|
test "quote-free fast path builds inferred columns over ragged rows" {
  // Row 2 holds only its first cell (missing cells for the rest); row 3
  // carries an extra trailing cell that a lenient read drops.
  let content =
    #|s,i,b,f,t
    #|x,10,true,1.5,hi
    #|y
    #|z,20,false,2.5,yo,extra
  let df = parse_csv_str(content)
  assert_eq(df.nrows(), 3)
  assert_eq(df.columns(), ["s", "i", "b", "f", "t"])
  assert_eq(df.get_column("s").dtype(), @types.DataType::String)
  assert_eq(df.get_column("i").dtype(), @types.DataType::Int)
  assert_eq(df.get_column("b").dtype(), @types.DataType::Bool)
  assert_eq(df.get_column("f").dtype(), @types.DataType::Float)
  assert_eq(df.get_column("t").dtype(), @types.DataType::String)
  assert_eq(df.get_column("s").to_scalars(), [
    @types.Scalar::String("x"),
    @types.Scalar::String("y"),
    @types.Scalar::String("z"),
  ])
  assert_eq(df.get_column("i").to_scalars(), [
    @types.Scalar::Int(10),
    @types.Scalar::Null,
    @types.Scalar::Int(20),
  ])
  assert_eq(df.get_column("b").to_scalars(), [
    @types.Scalar::Bool(true),
    @types.Scalar::Null,
    @types.Scalar::Bool(false),
  ])
  assert_eq(df.get_column("f").to_scalars(), [
    @types.Scalar::Float(1.5),
    @types.Scalar::Null,
    @types.Scalar::Float(2.5),
  ])
  assert_eq(df.get_column("t").to_scalars(), [
    @types.Scalar::String("hi"),
    @types.Scalar::Null,
    @types.Scalar::String("yo"),
  ])
}

///|
test "quote-free fast path honours null tokens, pins and no-header input" {
  let opts = CsvReadOptions::CsvReadOptions(
    null_values=["NA", "é"],
    dtypes=Map([
      ("s", @types.DataType::String),
      ("d", @types.DataType::Date),
      ("ts", @types.DataType::Timestamp),
      ("dec", @types.DataType::Decimal),
    ]),
  )
  let content =
    #|s,i,d,ts,dec
    #|NY,1,2024-01-02,1970-01-01T00:00:00Z,1.5
    #|NA,2,2024-01-03,1970-01-01T00:00:01Z,2.5
    #|NA,3
    #|NA,4,NA,NA,NA
  let df = parse_csv_str(content, options=opts)
  // "NY" and "NA" have the same length but differ; only "NA" is null.
  assert_eq(df.get_column("s").to_scalars(), [
    @types.Scalar::String("NY"),
    @types.Scalar::Null,
    @types.Scalar::Null,
    @types.Scalar::Null,
  ])
  assert_eq(df.get_column("d").dtype(), @types.DataType::Date)
  assert_eq(df.get_column("d").to_scalars(), [
    @types.Scalar::Date(19724),
    @types.Scalar::Date(19725),
    @types.Scalar::Null,
    @types.Scalar::Null,
  ])
  assert_eq(df.get_column("ts").dtype(), @types.DataType::Timestamp)
  assert_eq(df.get_column("ts").to_scalars(), [
    @types.Scalar::Timestamp(0),
    @types.Scalar::Timestamp(1_000_000),
    @types.Scalar::Null,
    @types.Scalar::Null,
  ])
  assert_eq(df.get_column("dec").dtype(), @types.DataType::Decimal)
  assert_eq(
    df.item(0, "dec"),
    @types.Scalar::Decimal(@types.Dec128::parse_opt("1.5").unwrap()),
  )
  assert_eq(df.item(2, "dec"), @types.Scalar::Null)
  assert_eq(df.item(3, "dec"), @types.Scalar::Null)
  // A no-header block synthesises column1..N and treats the first line as data.
  let bare = parse_csv_str(
    "1,alpha\n2,beta\n",
    options=CsvReadOptions::CsvReadOptions(has_header=false),
  )
  assert_eq(bare.columns(), ["column1", "column2"])
  assert_eq(bare.get_column("column1").to_scalars(), [
    @types.Scalar::Int(1),
    @types.Scalar::Int(2),
  ])
  assert_eq(bare.get_column("column2").to_scalars(), [
    @types.Scalar::String("alpha"),
    @types.Scalar::String("beta"),
  ])
}

///|
test "quote-free fast path applies parse errors and non-finite gating" {
  // Int parse failure raises the located cell error by default.
  let int_err = Ok(
    parse_csv_str(
      "i\n1\nbad\n2\n",
      options=CsvReadOptions::CsvReadOptions(infer_schema_rows=1),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(int_err is Err(_))
  assert_true(qf_cell_error(int_err, "i", 2, @types.DataType::Int, "bad"))
  // The Null policy downgrades it.
  let int_null = parse_csv_str(
    "i\n1\nbad\n2\n",
    options=CsvReadOptions::CsvReadOptions(
      infer_schema_rows=1,
      on_parse_error=Null,
    ),
  )
  assert_eq(int_null.get_column("i").to_scalars(), [
    @types.Scalar::Int(1),
    @types.Scalar::Null,
    @types.Scalar::Int(2),
  ])
  // Float inference over the first row still locks Float; a non-finite token
  // is refused when non-finites are disallowed and nulled by the Null policy.
  let float_null = parse_csv_str(
    "f\n1.5\nnan\n2.5\n",
    options=CsvReadOptions::CsvReadOptions(
      infer_schema_rows=1,
      allow_nonfinite_floats=false,
      on_parse_error=Null,
    ),
  )
  assert_eq(float_null.get_column("f").dtype(), @types.DataType::Float)
  assert_eq(float_null.get_column("f").to_scalars(), [
    @types.Scalar::Float(1.5),
    @types.Scalar::Null,
    @types.Scalar::Float(2.5),
  ])
  let float_err = Ok(
    parse_csv_str(
      "f\n1.5\nnan\n2.5\n",
      options=CsvReadOptions::CsvReadOptions(
        infer_schema_rows=1,
        allow_nonfinite_floats=false,
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(float_err is Err(_))
  assert_true(qf_cell_error(float_err, "f", 2, @types.DataType::Float, "nan"))
  // Bool inference locks on the first row; a later non-bool is nulled.
  let bool_null = parse_csv_str(
    "b\ntrue\nmaybe\nfalse\n",
    options=CsvReadOptions::CsvReadOptions(
      infer_schema_rows=1,
      on_parse_error=Null,
    ),
  )
  assert_eq(bool_null.get_column("b").to_scalars(), [
    @types.Scalar::Bool(true),
    @types.Scalar::Null,
    @types.Scalar::Bool(false),
  ])
  // Rider pins: valid cells parse, invalid entries are nulled.
  let rider_content =
    #|d,ts,dec
    #|2024-01-02,1970-01-01T00:00:00Z,1.5
    #|bad,bad,bad
  let riders = parse_csv_str(
    rider_content,
    options=CsvReadOptions::CsvReadOptions(
      on_parse_error=Null,
      dtypes=Map([
        ("d", @types.DataType::Date),
        ("ts", @types.DataType::Timestamp),
        ("dec", @types.DataType::Decimal),
      ]),
    ),
  )
  assert_eq(riders.get_column("d").to_scalars(), [
    @types.Scalar::Date(19724),
    @types.Scalar::Null,
  ])
  assert_eq(riders.get_column("ts").to_scalars(), [
    @types.Scalar::Timestamp(0),
    @types.Scalar::Null,
  ])
  assert_eq(riders.get_column("dec").to_scalars()[1], @types.Scalar::Null)
  // Decimal pin with the Null policy over a quoted (fallback) block.
  let quoted_dec_null = parse_csv_str(
    "x\n\"not-a-number\"\n",
    options=CsvReadOptions::CsvReadOptions(
      on_parse_error=Null,
      dtypes=Map([("x", @types.DataType::Decimal)]),
    ),
  )
  assert_eq(quoted_dec_null.get_column("x").to_scalars(), [@types.Scalar::Null])
}

///|
test "quote-free fast path serves pruned reads for every column dtype" {
  let content =
    #|i,j,f,b,s,d,ts,dec
    #|1,10,1.5,true,aa,2024-01-02,1970-01-01T00:00:00Z,1.5
    #|2,20,2.5,false,bb,2024-01-03,1970-01-01T00:00:01Z,2.5
    #|3,30,3.5,true,cc,2024-01-04,1970-01-01T00:00:02Z,3.5
  let options = CsvReadOptions::CsvReadOptions(
    dtypes=Map([
      ("d", @types.DataType::Date),
      ("ts", @types.DataType::Timestamp),
      ("dec", @types.DataType::Decimal),
    ]),
  )
  let pruner : RowPruner = (["i"], _df => [1, 2])
  let df = parse_csv_str_projected(content, options, None, Some(pruner))
  assert_eq(df.nrows(), 2)
  assert_eq(df.columns(), ["i", "j", "f", "b", "s", "d", "ts", "dec"])
  assert_eq(df.get_column("i").to_scalars(), [
    @types.Scalar::Int(2),
    @types.Scalar::Int(3),
  ])
  assert_eq(df.get_column("j").to_scalars(), [
    @types.Scalar::Int(20),
    @types.Scalar::Int(30),
  ])
  assert_eq(df.get_column("f").to_scalars(), [
    @types.Scalar::Float(2.5),
    @types.Scalar::Float(3.5),
  ])
  assert_eq(df.get_column("b").to_scalars(), [
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(true),
  ])
  assert_eq(df.get_column("s").to_scalars(), [
    @types.Scalar::String("bb"),
    @types.Scalar::String("cc"),
  ])
  assert_eq(df.get_column("d").to_scalars(), [
    @types.Scalar::Date(19725),
    @types.Scalar::Date(19726),
  ])
  assert_eq(df.get_column("ts").to_scalars(), [
    @types.Scalar::Timestamp(1_000_000),
    @types.Scalar::Timestamp(2_000_000),
  ])
  assert_eq(df.get_column("dec").dtype(), @types.DataType::Decimal)
}

///|
test "quoted CSV fallback keeps the NyaCSV paths and original row numbers" {
  // Quoting declines the fast path; no-header still folds the first record
  // into the data section and synthesises names.
  let no_header = parse_csv_str(
    "\"a\",1\n\"b\",2\n",
    options=CsvReadOptions::CsvReadOptions(has_header=false),
  )
  assert_eq(no_header.columns(), ["column1", "column2"])
  assert_eq(no_header.get_column("column1").to_scalars(), [
    @types.Scalar::String("a"),
    @types.Scalar::String("b"),
  ])
  assert_eq(no_header.get_column("column2").to_scalars(), [
    @types.Scalar::Int(1),
    @types.Scalar::Int(2),
  ])
  // A pinned Date column with a bad cell surfaces the located error.
  let date_err = Ok(
    parse_csv_str(
      "d\n\"2024-01-02\"\n\"bad\"\n",
      options=CsvReadOptions::CsvReadOptions(
        dtypes=Map([("d", @types.DataType::Date)]),
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(qf_cell_error(date_err, "d", 2, @types.DataType::Date, "bad"))
  // A pruned fallback read maps a kept row's parse failure back to its
  // original data row number.
  let pruner : RowPruner = (["k"], _df => [1, 2])
  let pruned_err = Ok(
    parse_csv_str_projected(
      "k,v\n\"1\",\"10\"\n\"2\",\"oops\"\n\"3\",\"30\"\n",
      CsvReadOptions::CsvReadOptions(infer_schema_rows=1),
      None,
      Some(pruner),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(qf_cell_error(pruned_err, "v", 2, @types.DataType::Int, "oops"))
  // A quoted Decimal pin with the default Raise policy reports the cell.
  let dec_err = Ok(
    parse_csv_str(
      "x\n\"not-a-number\"\n",
      options=CsvReadOptions::CsvReadOptions(
        dtypes=Map([("x", @types.DataType::Decimal)]),
      ),
    ),
  ) catch {
    e => Err(e)
  }
  assert_true(
    qf_cell_error(dec_err, "x", 1, @types.DataType::Decimal, "not-a-number"),
  )
}

///|
test "strict quote validation skips long ordinary runs across mask blocks" {
  // A run longer than two mask words exercises the ordinary-gap state
  // transitions in both the mid-block and tail paths.
  let long = String::make(150, 'a')
  let one = parse_csv_str(
    long + "\n" + long,
    options=CsvReadOptions::CsvReadOptions(strict_quotes=true),
  )
  assert_eq(one.shape(), (1, 1))
  let two = parse_csv_str(
    long + ",b\n" + long + ",c",
    options=CsvReadOptions::CsvReadOptions(strict_quotes=true),
  )
  assert_eq(two.shape(), (1, 2))
  assert_eq(two.item(0, "b"), @types.Scalar::String("c"))
}
