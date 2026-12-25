// Micro-benchmarks for the `Series` layer — the `Numeric` fast path against
// the general `Builtin` backend, plus construction and windowing. Run them
// with `moon bench`; under `moon test` every block executes once, so the
// benches stay compiled and cannot bit-rot.

///|
/// Deterministic scrambled `Int64` data of length `n`. A cheap wrap-on-
/// overflow hash stands in for an RNG (unavailable in this toolchain), so keys
/// are unsorted and spread across ~100k distinct values.
fn scrambled_ints(n : Int32) -> Array[Int64] {
  Array::makei(n, i => {
    let x = i.to_int64()
    (x * 2654435761L + 1013904223L) % 100000L
  })
}

///|
/// Deterministic `Double` data of length `n`.
fn scrambled_floats(n : Int32) -> Array[Double] {
  Array::makei(n, i => (i % 100000).to_double() * 1.5)
}

///|
test "series construction: Numeric vs Builtin vs Float" (b : @bench.T) {
  for n in [1000, 100000, 1000000] {
    let ints = scrambled_ints(n)
    let floats = scrambled_floats(n)
    b.bench(name="construct/from_ints(numeric)/\{n}", () => {
      b.keep(Series::from_ints("x", ints))
    })
    b.bench(name="construct/from_int_options(builtin)/\{n}", () => {
      b.keep(Series::from_int_options("x", ints.map(v => Some(v))))
    })
    b.bench(name="construct/from_floats/\{n}", () => {
      b.keep(Series::from_floats("x", floats))
    })
  }
}

///|
test "series reductions: Numeric fast path vs Builtin" (b : @bench.T) {
  for n in [1000, 100000, 1000000] {
    let ints = scrambled_ints(n)
    let numeric = Series::from_ints("x", ints)
    let builtin = Series::from_int_options("x", ints.map(v => Some(v)))
    b.bench(name="sum/numeric/\{n}", () => {
      b.keep(numeric.sum() catch { _ => @types.Scalar::Null })
    })
    b.bench(name="sum/builtin/\{n}", () => {
      b.keep(builtin.sum() catch { _ => @types.Scalar::Null })
    })
    b.bench(name="mean/numeric/\{n}", () => {
      b.keep(numeric.mean() catch { _ => 0.0 })
    })
    b.bench(name="mean/builtin/\{n}", () => {
      b.keep(builtin.mean() catch { _ => 0.0 })
    })
    b.bench(name="min/numeric/\{n}", () => b.keep(numeric.min()))
    b.bench(name="min/builtin/\{n}", () => b.keep(builtin.min()))
    b.bench(name="max/numeric/\{n}", () => b.keep(numeric.max()))
    b.bench(name="max/builtin/\{n}", () => b.keep(builtin.max()))
    b.bench(name="count/numeric/\{n}", () => b.keep(numeric.count()))
    b.bench(name="count/builtin/\{n}", () => b.keep(builtin.count()))
  }
}

///|
test "series windowing: gather / slice" (b : @bench.T) {
  let n = 100000
  let s = Series::from_ints("x", scrambled_ints(n))
  let reverse = Array::makei(n, i => n - 1 - i)
  // The gather's raise is the string payload bound; this `Int` column can
  // never take it, so the `catch` fallback is dead — the same concession
  // the raising stats benches above make to core's total bench callback.
  b.bench(name="gather/reverse/\{n}", () => {
    b.keep(s.gather_series(reverse) catch { _ => s })
  })
  b.bench(name="slice/first-half/\{n}", () => b.keep(s.slice_series(0, n / 2)))
  // A nullable `Builtin` column slid off byte alignment: its validity is a
  // zero-copy view whose `offset` is not a multiple of 8, which is the input the
  // byte-at-a-time `null_count` path has to handle without falling back to a
  // bit-per-row scan. `slice/first-half` above cannot reach it — a `Numeric`
  // column has no bitmap, and offset 0 is aligned by construction.
  let nullable = Series::from_int_options(
    "x",
    Array::makei(n, i => if i % 7 == 0 { None } else { Some(i.to_int64()) }),
  )
  b.bench(name="slice/unaligned-offset/\{n}", () => {
    b.keep(nullable.slice_series(3, n))
  })
  let unaligned = nullable.slice_series(3, n)
  b.bench(name="count/builtin-unaligned/\{n}", () => b.keep(unaligned.count()))
}

///|
/// Short strings (<= 12 bytes, 64 distinct codes) for the string-buffer deep
/// baseline: the shape an inline StringView keeps entirely in its slot.
fn short_strings(n : Int32) -> Array[String] {
  Array::makei(n, i => "c" + (i % 64).to_string())
}

///|
/// Long strings (64 distinct values sharing a common prefix, past the inline
/// bound) — the shape a StringView filters by prefix before touching bytes.
fn long_strings(n : Int32) -> Array[String] {
  Array::makei(n, i => {
    "region-name-" +
    (i % 64).to_string() +
    "-with-a-long-padding-suffix-0123456789"
  })
}

///|
test "series strings: short vs long distribution @ 100k" (b : @bench.T) {
  let n = 100000
  let short = short_strings(n)
  let long = long_strings(n)
  let short_s = Series::from_strings("s", short)
  let long_s = Series::from_strings("s", long)
  b.bench(name="construct/from_strings/short/\{n}", () => {
    b.keep(Series::from_strings("s", short) catch { _ => short_s })
  })
  b.bench(name="construct/from_strings/long/\{n}", () => {
    b.keep(Series::from_strings("s", long) catch { _ => long_s })
  })
  let reverse = Array::makei(n, i => n - 1 - i)
  b.bench(name="gather/reverse-strings/short/\{n}", () => {
    b.keep(short_s.gather_series(reverse) catch { _ => short_s })
  })
  b.bench(name="gather/reverse-strings/long/\{n}", () => {
    b.keep(long_s.gather_series(reverse) catch { _ => long_s })
  })
}
