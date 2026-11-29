// Malformed input: two valid files — one small and contiguous, one chunked
// and filtered — cut at every length, with single bytes replaced, and
// random bytes; every call raises a `DataError` or answers, and nothing
// aborts: an abort would end the test before its summary line.

///|
/// A splitmix64 generator: the same arithmetic on every target, so a seed
/// names the same bytes everywhere.
struct SplitMix {
  mut state : UInt64
}

///|
/// The generator at its seed.
fn SplitMix::new(seed : UInt64) -> SplitMix {
  { state: seed, }
}

///|
/// The next 64 random bits.
fn SplitMix::next(self : SplitMix) -> UInt64 {
  self.state = self.state + 0x9E37_79B9_7F4A_7C15UL
  let mut z = self.state
  z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9UL
  z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EBUL
  z ^ (z >> 31)
}

///|
/// The next random count below `bound`, which must be positive.
fn SplitMix::below(self : SplitMix, bound : Int32) -> Int32 {
  (self.next() % bound.to_uint64()).to_int()
}

///|
/// The first `count` bytes of `whole`, as bytes of their own.
fn cut_to(whole : Bytes, count : Int32) -> Bytes {
  Bytes::makei(count, i => whole[i])
}

///|
/// `whole` with its byte at `at` replaced by `value`.
fn replaced(whole : Bytes, at : Int32, value : Byte) -> Bytes {
  Bytes::makei(whole.length(), i => if i == at { value } else { whole[i] })
}

///|
/// `count` random bytes.
fn random_bytes(random : SplitMix, count : Int32) -> Bytes {
  Bytes::makei(count, _ => random.next().to_byte())
}

///|
/// Both entries run over `bytes`: each either answers or raises a
/// `DataError`, counted as answered or refused. Any other outcome — an
/// abort, a panic — ends the test. Answers (answered, refused).
fn survives(bytes : Bytes) -> (Int32, Int32) {
  let keys : Result[Array[String], @types.DataError] = Ok(hdf_keys(bytes)) catch {
    e => Err(e)
  }
  let frame : Result[(Array[(String, @series.Series)], Int32), @types.DataError] = Ok(
    hdf_read_frame(bytes),
  ) catch {
    e => Err(e)
  }
  let keys_answered = match keys {
    Ok(_) => 1
    Err(_) => 0
  }
  let frame_answered = match frame {
    Ok(_) => 1
    Err(_) => 0
  }
  let got = keys_answered + frame_answered
  (got, 2 - got)
}

///|
/// The two files the sweeps run over, and the seed of every random choice:
/// named here, so a run can be repeated.
let sweep_files : Array[String] = ["h5_contig.h5", "py_zlib.h5"]

///|
let sweep_seed : UInt64 = 0x6864_6635_7365_6564UL

///|
/// The summary line of one sweep, for the log.
fn summary(
  sweep : String,
  file : String,
  runs : Int32,
  answered : Int32,
  refused : Int32,
) -> Unit {
  println(
    "MALFORMED \{sweep} \{file}: \{runs} inputs, \{answered} answered, \{refused} refused, 0 aborted",
  )
}

///|
test "every truncation of two valid files raises DataError or answers, never aborts" {
  let mut runs = 0
  for name in sweep_files {
    let whole = fixture(".github/fixtures/hdf5/reference/\{name}")
    let total = whole.length()
    let mut cut = 0
    let mut answered = 0
    let mut refused = 0
    while cut <= total {
      let (a, r) = survives(cut_to(whole, cut))
      answered = answered + a
      refused = refused + r
      runs = runs + 1
      cut = cut + 1
    }
    summary("truncation", name, total + 1, answered, refused)
  }
  assert_true(runs > 0)
}

///|
test "two hundred single-byte replacements in each valid file, at a named seed, raise DataError or answer, never abort" {
  for name in sweep_files {
    let whole = fixture(".github/fixtures/hdf5/reference/\{name}")
    let random = SplitMix::new(sweep_seed)
    let mut answered = 0
    let mut refused = 0
    for _ in 0..<200 {
      let at = random.below(whole.length())
      let value = random.next().to_byte()
      let (a, r) = survives(replaced(whole, at, value))
      answered = answered + a
      refused = refused + r
    }
    summary("byte replacement", name, 200, answered, refused)
  }
}

///|
test "two hundred random strings at a named seed raise DataError or answer, never abort" {
  let random = SplitMix::new(sweep_seed + 1UL)
  let mut answered = 0
  let mut refused = 0
  for _ in 0..<200 {
    let (a, r) = survives(random_bytes(random, random.below(300)))
    answered = answered + a
    refused = refused + r
  }
  summary("random bytes", "random strings", 200, answered, refused)
  assert_eq(answered + refused, 400)
}
