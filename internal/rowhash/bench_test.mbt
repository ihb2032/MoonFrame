// Micro-benchmark for incremental cross-batch grouping: StreamGroups over a
// numeric and a string key with repeated values across several chunks. Run
// it with `moon bench`; under `moon test` the block executes once.

///|
test "StreamGroups keyed grouping @ 100k" (b : @bench.T) {
  let n = 100000
  let int_keys = @series.Series::from_ints(
    "k",
    Array::makei(n, i => (i % 4096).to_int64()),
  )
  let str_keys = @series.Series::from_strings(
    "s",
    Array::makei(n, i => "key-" + (i % 4096).to_string()),
  )
  let step = n / 4
  let int_chunks : Array[@series.Series] = []
  let str_chunks : Array[@series.Series] = []
  for c in 0..<4 {
    int_chunks.push(int_keys.slice_series(c * step, step))
    str_chunks.push(str_keys.slice_series(c * step, step))
  }
  b.bench(name="rowhash/StreamGroups/int-keys/\{n}", () => {
    let groups = StreamGroups::new(1)
    let mut gids : Array[Int32] = []
    for chunk in int_chunks {
      gids = groups.insert_batch([chunk], chunk.len())
    }
    b.keep(gids)
  })
  b.bench(name="rowhash/StreamGroups/string-keys/\{n}", () => {
    let groups = StreamGroups::new(1)
    let mut gids : Array[Int32] = []
    for chunk in str_chunks {
      gids = groups.insert_batch([chunk], chunk.len())
    }
    b.keep(gids)
  })
}
