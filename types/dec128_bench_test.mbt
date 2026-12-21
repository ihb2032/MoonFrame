// Micro-benchmarks for the inline decimal128 engine — construction,
// arithmetic, canonicalisation and parsing over 100k values. Run them with
// `moon bench`; under `moon test` every block executes once, so the benches
// stay compiled and cannot bit-rot.

///|
/// Deterministic input values with a mix of magnitudes and signs.
fn dec_bench_values(n : Int32) -> Array[Dec128] {
  Array::makei(n, i => {
    let x = i.to_int64()
    let scaled = (x * 2654435761L + 1013904223L) % 1_000_000L
    Dec128::of_int64_scale(scaled, scale=i % 7)
  })
}

///|
/// Fold a value through `add`, counting the zero results so the optimizer
/// cannot drop the calls.
fn dec_bench_add_count(values : Array[Dec128], delta : Dec128) -> Int32 {
  let mut zero = 0
  for v in values {
    if v.add(delta).is_zero() {
      zero = zero + 1
    }
  }
  zero
}

///|
/// Fold a value through `mul`, counting the finite results.
fn dec_bench_mul_count(values : Array[Dec128], factor : Dec128) -> Int32 {
  let mut finite = 0
  for v in values {
    if v.mul(factor).is_finite() {
      finite = finite + 1
    }
  }
  finite
}

///|
/// Parse each spelling and count the ones that come back finite.
fn dec_bench_parse_count(inputs : Array[String]) -> Int32 {
  let mut finite = 0
  for s in inputs {
    match Dec128::parse_opt(s) {
      Some(v) => if v.is_finite() { finite = finite + 1 }
      None => ()
    }
  }
  finite
}

///|
test "dec128 inline value benchmarks @ 100k" (b : @bench.T) {
  let n = 100000
  let values = dec_bench_values(n)
  let delta = Dec128::of_int64(123456789L)
  let factor = Dec128::of_int64_scale(987654321L, scale=3)
  let inputs = Array::makei(n, i => "12345.\{i % 100000}")
  b.bench(name="dec128/of_int64_scale/100000", () => b.keep(dec_bench_values(n)))
  b.bench(name="dec128/add/100000", () => {
    b.keep(dec_bench_add_count(values, delta))
  })
  b.bench(name="dec128/mul/100000", () => {
    b.keep(dec_bench_mul_count(values, factor))
  })
  b.bench(name="dec128/canonical/100000", () => {
    let mut count = 0
    for v in values {
      if v.canonical().is_finite() {
        count = count + 1
      }
    }
    b.keep(count)
  })
  b.bench(name="dec128/parse/100000", () => {
    b.keep(dec_bench_parse_count(inputs))
  })
}
