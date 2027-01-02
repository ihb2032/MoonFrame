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

///|
test "StreamAgg extrema @ 100k" (b : @bench.T) {
  let n = 100000
  let values = @series.Series::from_ints(
    "v",
    Array::makei(n, i => (i.to_int64() * 2654435761L + 1013904223L) % 100000L),
  )
  let floats = @series.Series::from_floats(
    "f",
    Array::makei(n, i => (i * 37 % 100000).to_double() * 0.5),
  )
  let step = n / 4
  let int_chunks : Array[@series.Series] = []
  let float_chunks : Array[@series.Series] = []
  for c in 0..<4 {
    int_chunks.push(values.slice_series(c * step, step))
    float_chunks.push(floats.slice_series(c * step, step))
  }
  let gids = Array::makei(step, i => i % 1000)
  let ng = 1000
  let run = (
    column : @series.Series,
    chunks : Array[@series.Series],
    op : @series.ReduceOp,
  ) => {
    let acc = match StreamAgg::create(column, op) {
      Some(a) => a
      None => fail("stream state expected")
    }
    for chunk in chunks {
      acc.push(chunk, gids, ng)
    }
    acc.finish(ng)
  }
  b.bench(name="rowhash/StreamAgg/min-int/\{n}", () => {
    b.keep(run(values, int_chunks, @series.ReduceOp::Min) catch { _ => [] })
  })
  b.bench(name="rowhash/StreamAgg/arg-max-int/\{n}", () => {
    b.keep(run(values, int_chunks, @series.ReduceOp::ArgMax) catch { _ => [] })
  })
  b.bench(name="rowhash/StreamAgg/max-float/\{n}", () => {
    b.keep(run(floats, float_chunks, @series.ReduceOp::Max) catch { _ => [] })
  })
  b.bench(name="rowhash/StreamAgg/arg-min-float/\{n}", () => {
    b.keep(
      run(floats, float_chunks, @series.ReduceOp::ArgMin) catch {
        _ => []
      },
    )
  })
}
