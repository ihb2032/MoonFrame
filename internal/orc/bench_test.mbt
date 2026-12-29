// Micro-benchmark for the ORC reader: decoding one reference file from the
// committed corpus. Run with `moon bench`; under `moon test` the block
// executes once, so the bench stays compiled and cannot bit-rot.

///|
test "orc read reference fixture" (b : @bench.T) {
  let bytes = fixture(".github/fixtures/orc/reference/pyorc_encodings_long.orc")
  let empty : Array[(String, @series.Series)] = []
  b.bench(name="orc/read/pyorc-encodings-long", () => {
    b.keep(read_orc_frame(bytes) catch { _ => (empty, 0) })
  })
}
