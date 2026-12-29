// Micro-benchmarks for the Avro codec: writing a small four-column table
// under the uncompressed and deflate block codecs, and reading the
// uncompressed file back. Run with `moon bench`; under `moon test` every
// block executes once, so the benches stay compiled and cannot bit-rot.

///|
test "avro round-trip @ 10k" (b : @bench.T) {
  let n = 10000
  let flags : Array[Bool?] = Array::makei(n, i => {
    if i % 11 == 0 {
      None
    } else {
      Some(i % 2 == 0)
    }
  })
  let ints : Array[Int64?] = Array::makei(n, i => {
    if i % 7 == 0 {
      None
    } else {
      Some(i.to_int64())
    }
  })
  let floats : Array[Double?] = Array::makei(n, i => {
    if i % 13 == 0 {
      None
    } else {
      Some(i.to_double() * 0.5)
    }
  })
  let strings : Array[String?] = Array::makei(n, i => {
    if i % 17 == 0 {
      None
    } else {
      Some("row\{i % 100}")
    }
  })
  let columns = [
    @series.Series::from_bool_options("flag", flags),
    @series.Series::from_int_options("num", ints),
    @series.Series::from_float_options("ratio", floats),
    @series.Series::from_string_options("label", strings),
  ]
  let names = ["flag", "num", "ratio", "label"]
  let bytes = write_avro_bytes(columns, names, Codec::Null)
  let empty : Array[(String, @series.Series)] = []
  b.bench(name="avro/write/null/\{n}", () => {
    b.keep(write_avro_bytes(columns, names, Codec::Null) catch { _ => bytes })
  })
  b.bench(name="avro/write/deflate/\{n}", () => {
    b.keep(
      write_avro_bytes(columns, names, Codec::Deflate) catch {
        _ => bytes
      },
    )
  })
  b.bench(name="avro/read/null/\{n}", () => {
    b.keep(read_avro_frame(bytes, None) catch { _ => (empty, 0) })
  })
}
