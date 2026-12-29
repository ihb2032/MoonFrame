// Micro-benchmarks for the Arrow IPC codec: writing and reading a small
// four-column table through the stream format. Run with `moon bench`;
// under `moon test` every block executes once, so the benches stay compiled
// and cannot bit-rot.

///|
test "ipc round-trip @ 10k" (b : @bench.T) {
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
  let bytes = @ipc.write_ipc_bytes(columns, None, file=false)
  let empty : Array[(String, @series.Series)] = []
  b.bench(name="ipc/write/\{n}", () => {
    b.keep(@ipc.write_ipc_bytes(columns, None, file=false) catch { _ => bytes })
  })
  b.bench(name="ipc/read/\{n}", () => {
    b.keep(@ipc.read_ipc_frame(bytes, None) catch { _ => (empty, 0L) })
  })
}
