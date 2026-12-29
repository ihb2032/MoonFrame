// Micro-benchmark for the SPSS reader: decoding one reference file from the
// committed corpus. Run with `moon bench`; under `moon test` the block
// executes once, so the bench stays compiled and cannot bit-rot.

///|
test "spss read reference fixture" (b : @bench.T) {
  let bytes = fixture(".github/fixtures/spss/reference/pyrs_rows.sav")
  let empty : Array[(String, @series.Series)] = []
  b.bench(name="spss/read/pyrs-rows", () => {
    b.keep(read_spss_frame(bytes) catch { _ => (empty, 0) })
  })
}
