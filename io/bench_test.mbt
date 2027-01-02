// Micro-benchmarks for the in-memory string parsers and serialisers —
// `parse_csv_str` / `parse_ndjson_str` / `parse_json_str` and
// `format_csv` / `format_json` / `format_ndjson`. Run them with
// `moon bench`; under `moon test` every block executes once, so the benches
// stay compiled and cannot bit-rot.

///|
/// A CSV document: an `id,key,value,label` header followed by `n` data rows.
fn csv_doc(n : Int32) -> String {
  let sb = StringBuilder()
  sb.write_string("id,key,value,label\n")
  for i in 0..<n {
    sb.write_string("\{i},\{i % 1000},\{(i * 7 + 3) % 100000},row\{i}\n")
  }
  sb.to_string()
}

///|
/// An NDJSON document of the same shape — one JSON object per line.
fn ndjson_doc(n : Int32) -> String {
  let sb = StringBuilder()
  for i in 0..<n {
    sb.write_string(
      "{\"id\":\{i},\"key\":\{i % 1000},\"value\":\{(i * 7 + 3) % 100000},\"label\":\"row\{i}\"}\n",
    )
  }
  sb.to_string()
}

///|
/// A JSON document of the same shape — a top-level array of records.
fn json_doc(n : Int32) -> String {
  let sb = StringBuilder()
  sb.write_string("[")
  for i in 0..<n {
    if i > 0 {
      sb.write_string(",")
    }
    sb.write_string(
      "{\"id\":\{i},\"key\":\{i % 1000},\"value\":\{(i * 7 + 3) % 100000},\"label\":\"row\{i}\"}",
    )
  }
  sb.write_string("]")
  sb.to_string()
}

///|
/// The frame the serialiser benchmarks emit: the four columns the documents
/// above carry, built once outside the timed closure.
fn json_frame(n : Int32) -> @frame.DataFrame raise @types.DataError {
  @frame.DataFrame::DataFrame([
    @series.Series::from_ints("id", Array::makei(n, i => i.to_int64())),
    @series.Series::from_ints(
      "key",
      Array::makei(n, i => (i % 1000).to_int64()),
    ),
    @series.Series::from_ints(
      "value",
      Array::makei(n, i => ((i * 7 + 3) % 100000).to_int64()),
    ),
    @series.Series::from_strings("label", Array::makei(n, i => "row\{i}")),
  ])
}

///|
test "parse_csv_str scaling" (b : @bench.T) {
  let fallback = parse_csv_str("id\n0\n")
  for n in [1000, 10000, 100000] {
    let doc = csv_doc(n)
    b.bench(name="parse_csv_str/\{n}", () => {
      b.keep(parse_csv_str(doc) catch { _ => fallback })
    })
  }
}

///|
test "parse_ndjson_str scaling" (b : @bench.T) {
  let fallback = parse_ndjson_str("{\"id\":0}\n")
  for n in [1000, 10000, 100000] {
    let doc = ndjson_doc(n)
    b.bench(name="parse_ndjson_str/\{n}", () => {
      b.keep(parse_ndjson_str(doc) catch { _ => fallback })
    })
  }
}

///|
test "parse_json_str scaling" (b : @bench.T) {
  let fallback = parse_json_str("[]")
  for n in [1000, 10000, 100000] {
    let doc = json_doc(n)
    b.bench(name="parse_json_str/\{n}", () => {
      b.keep(parse_json_str(doc) catch { _ => fallback })
    })
  }
}

///|
test "format_csv / format_json / format_ndjson @ 100k" (b : @bench.T) {
  let n = 100000
  let df = json_frame(n)
  let fallback = format_csv(df)
  b.bench(name="format_csv/\{n}", () => {
    b.keep(format_csv(df) catch { _ => fallback })
  })
  b.bench(name="format_json/\{n}", () => b.keep(format_json(df)))
  b.bench(name="format_ndjson/\{n}", () => b.keep(format_ndjson(df)))
}

///|
/// A CSV document whose every field is quoted and whose label field carries
/// an embedded comma and escaped quotes — the quoted half of the CSV deep
/// baseline.
fn csv_quoted_doc(n : Int32) -> String {
  let sb = StringBuilder()
  sb.write_string("id,key,value,label\n")
  for i in 0..<n {
    sb.write_string(
      "\"{i}\",\"{i % 1000}\",\"\{(i * 7 + 3) % 100000}\",\"row, \"\"{i}\"\"\"\n",
    )
  }
  sb.to_string()
}

///|
test "csv quoted vs quotefree deep baseline @ 100k" (b : @bench.T) {
  let n = 100000
  let fallback = parse_csv_str("id\n0\n")
  let plain = csv_doc(n)
  let quoted = csv_quoted_doc(n)
  b.bench(name="parse_csv_str/quotefree/\{n}", () => {
    b.keep(parse_csv_str(plain) catch { _ => fallback })
  })
  b.bench(name="parse_csv_str/quoted/\{n}", () => {
    b.keep(parse_csv_str(quoted) catch { _ => fallback })
  })
  let plain_path = "_build/bench_deep_quotefree.csv"
  let quoted_path = "_build/bench_deep_quoted.csv"
  @fs.write_string_to_file(plain_path, plain) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
  @fs.write_string_to_file(quoted_path, quoted) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
  let scan_fallback = json_frame(1)
  b.bench(name="scan_csv/quotefree/\{n}", () => {
    b.keep(@io.scan_csv(plain_path).collect() catch { _ => scan_fallback })
  })
  b.bench(name="scan_csv/quoted/\{n}", () => {
    b.keep(@io.scan_csv(quoted_path).collect() catch { _ => scan_fallback })
  })
}

///|
/// A low-cardinality frame for the Parquet deep baseline: 64 distinct string
/// labels repeated over `n` rows plus an integer value column. The writer
/// currently emits PLAIN pages, so this pins the low-cardinality read path a
/// dictionary-page direct-load encoding has to beat.
fn low_card_parquet_frame(n : Int32) -> @frame.DataFrame raise @types.DataError {
  let labels = Array::makei(n, i => "country-" + (i % 64).to_string())
  let values = Array::makei(n, i => ((i * 7 + 3) % 100000).to_int64())
  @frame.DataFrame::DataFrame([
    @series.Series::from_strings("country", labels),
    @series.Series::from_ints("value", values),
  ])
}

///|
test "low-cardinality parquet read @ 100k" (b : @bench.T) {
  let n = 100000
  let df = low_card_parquet_frame(n)
  let path = "_build/bench_deep_low_card.parquet"
  @io.write_parquet(df, path)
  let bytes = @fs.read_file_to_bytes(path) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
  b.bench(name="parse_parquet/low-card-strings/\{n}", () => {
    b.keep(@io.parse_parquet(bytes) catch { _ => df })
  })
  b.bench(name="read_parquet/low-card-strings/\{n}", () => {
    b.keep(@io.read_parquet(path) catch { _ => df })
  })
}

///|
test "parquet scan predicate row-group pruning @ 100k" (b : @bench.T) {
  let n = 100000
  let df = @frame.DataFrame::DataFrame([
    @series.Series::from_ints("v", Array::makei(n, i => i.to_int64())),
  ])
  let path = "_build/bench_parquet_zonemap.parquet"
  @io.write_parquet(df, path, row_group_rows=5000)
  let pred = @expr.col("v").ge(@expr.lit_int(97500L))
  b.bench(name="scan_parquet/filter-zone-pruned/\{n}", () => {
    b.keep(@io.scan_parquet(path).filter(pred).collect() catch { _ => df })
  })
}

///|
test "parquet write @ 100k" (b : @bench.T) {
  let n = 100000
  let df = low_card_parquet_frame(n)
  let path = "_build/bench_parquet_write.parquet"
  b.bench(name="write_parquet/low-card-strings/\{n}", () => {
    @io.write_parquet(df, path) catch {
      _ => ()
    }
  })
}

///|
test "format_xml @ 100k" (b : @bench.T) {
  let n = 100000
  let df = json_frame(n)
  let fallback = format_xml(df)
  b.bench(name="format_xml/\{n}", () => {
    b.keep(format_xml(df) catch { _ => fallback })
  })
}

///|
test "write_excel @ 10000" (b : @bench.T) {
  let n = 10000
  let df = json_frame(n)
  let path = "_build/bench_write.xlsx"
  b.bench(name="write_excel/\{n}", () => {
    @io.write_excel(df, path) catch {
      _ => ()
    }
  })
}

///|
test "write_sql @ 10000" (b : @bench.T) {
  let n = 10000
  let df = json_frame(n)
  let db = @moondb.MockDriver::new()
  b.bench(name="write_sql/\{n}", () => {
    @io.write_sql(df, db, "bench", if_exists=@io.SqlIfExists::Replace) catch {
      _ => ()
    }
  })
}
