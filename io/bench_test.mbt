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
