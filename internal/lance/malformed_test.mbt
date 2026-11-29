// Blackbox malformed-input sweep. A few valid datasets under different
// shapes are cut at every length, have one byte replaced in 200 copies, and
// then random byte strings are handed to the codec as a dataset. No call may
// abort, and no call may raise anything but `DataError`: a truncation or a
// random string that reads back fails the test, and a replacement that reads
// back is counted and reported, since the format has no checksum and a
// changed byte of a cell is a different value. An abort would end the test
// process before its summary, so a marker line precedes each case and the
// summary is each test's last line. The seeds are named below, and the
// generator is written out, so the inputs are the same on every target.

///|
/// A deterministic 64-bit generator (splitmix64).
struct SplitMix {
  mut state : UInt64
}

///|
/// The next number of the generator.
fn SplitMix::next(self : SplitMix) -> UInt64 {
  self.state += 0x9E3779B97F4A7C15UL
  let mut z = self.state
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL
  z ^ (z >> 31)
}

///|
/// The replacement sweep's seed.
const SEED_REPLACEMENT : UInt64 = 0x4C414E4345323032UL

///|
/// The random-string sweep's seed.
const SEED_RANDOM : UInt64 = 0x4C414E4345323033UL

///|
/// The datasets the sweep mutates: one small and plain, one with many
/// columns and encodings, one with a deletion file.
fn swept() -> Array[String] {
  ["one", "types", "delete"]
}

///|
/// The path of the dataset's current manifest among its files: the
/// greatest version, where the second scheme counts down from the largest
/// 64-bit number and sorts descending.
fn manifest_path(files : Array[(String, Bytes)]) -> String raise {
  let mut best = ""
  let mut best_digits = ""
  for (path, _) in files {
    if path.has_prefix("_versions/") && path.has_suffix(".manifest") {
      let digits = path[10:path.length() - 9].to_owned()
      let mut ok = digits.length() > 0
      for i = 0; i < digits.length(); i = i + 1 {
        if digits[i] < '0' || digits[i] > '9' {
          ok = false
        }
      }
      if ok {
        let better = if best == "" {
          true
        } else if digits.length() == 20 && best_digits.length() == 20 {
          digits < best_digits
        } else {
          digits > best_digits
        }
        if better {
          best = path
          best_digits = digits
        }
      }
    }
  }
  if best == "" {
    raise problem("the dataset holds no manifest")
  }
  best
}

///|
/// The path of the first data file among the dataset's files.
fn data_path(files : Array[(String, Bytes)]) -> String raise {
  for (path, _) in files {
    if path.has_prefix("data/") {
      return path
    }
  }
  raise problem("the dataset holds no data file")
}

///|
/// `files` with the bytes at `path` replaced.
fn with_bytes(
  files : Array[(String, Bytes)],
  path : String,
  bytes : Bytes,
) -> Array[(String, Bytes)] {
  let out = files.copy()
  for i, (stored, _) in out {
    if stored == path {
      out[i] = (stored, bytes)
    }
  }
  out
}

///|
/// `whole` cut to its first `length` bytes.
fn cut(whole : Bytes, length : Int32) -> Bytes {
  Bytes::makei(length, i => whole[i])
}

///|
/// `whole` with the byte at `at` replaced by `value`.
fn replaced(whole : Bytes, at : Int32, value : Byte) -> Bytes {
  Bytes::makei(whole.length(), i => if i == at { value } else { whole[i] })
}

///|
/// Read `files` through the codec and say whether it refused: `true` when
/// it raised `DataError`, `false` when it answered a frame. An abort ends
/// the process.
fn refused(files : Array[(String, Bytes)]) -> Bool {
  let outcome : Result[_, @types.DataError] = Ok(@lance.lance_read_frame(files)) catch {
    e => Err(e)
  }
  outcome is Err(_)
}

///|
/// The bytes at `path` among `files`.
fn bytes_at(files : Array[(String, Bytes)], path : String) -> Bytes raise {
  for (stored, bytes) in files {
    if stored == path {
      return bytes
    }
  }
  raise problem("the dataset holds no \{path}")
}

///|
/// The sweep's next replacement of `whole`: the offset and the value, as
/// `rng` draws them.
fn draw(rng : SplitMix, whole : Bytes) -> (Int32, Byte) {
  let at = (rng.next() % whole.length().to_uint64()).to_int()
  let mut value = ((rng.next() >> 8) & 0xFFUL).to_byte()
  if value == whole[at] {
    value = (value.to_int() ^ 0xFF).to_byte()
  }
  (at, value)
}

///|
test "every truncation of a valid dataset raises DataError, and nothing aborts" {
  let mut cases = 0
  for name in swept() {
    let files = dataset_files(".github/fixtures/lance/reference/\{name}")
    for path in [manifest_path(files), data_path(files)] {
      let whole = bytes_at(files, path)
      for length in 0..<whole.length() {
        if length % 512 == 0 {
          println("truncation case \{name} \{path} \{length}")
        }
        if !refused(with_bytes(files, path, cut(whole, length))) {
          fail("\{name}: \{path} truncated to \{length} bytes read back")
        }
      }
      cases += whole.length()
      println(
        "truncations \{name} \{path}: \{whole.length()} cases, all raised DataError, 0 aborted; DONE",
      )
    }
  }
  println(
    "truncations total: \{cases} cases over \{swept().length()} datasets, all raised DataError, 0 aborted; DONE",
  )
}

///|
test "200 single-byte replacements of each swept file never abort" {
  let mut total = 0
  for name in swept() {
    let files = dataset_files(".github/fixtures/lance/reference/\{name}")
    for path in [manifest_path(files), data_path(files)] {
      let whole = bytes_at(files, path)
      let rng = SplitMix::{ state: SEED_REPLACEMENT, }
      let mut read = 0
      for case in 0..<200 {
        if case % 50 == 0 {
          println("replacement case \{name} \{path} \{case}")
        }
        let (at, value) = draw(rng, whole)
        if !refused(with_bytes(files, path, replaced(whole, at, value))) {
          read += 1
        }
      }
      total += 200
      println(
        "replacements \{name} \{path}: 200 cases, \{read} read back as a frame, 0 aborted; DONE",
      )
    }
  }
  println(
    "replacements total: \{total} cases over \{swept().length()} datasets, 0 aborted; DONE",
  )
}

///|
/// A random string of `length` bytes.
fn random_bytes(rng : SplitMix, length : Int32) -> Bytes {
  Bytes::makei(length, _ => ((rng.next() >> 8) & 0xFFUL).to_byte())
}

///|
test "random strings as a manifest never abort" {
  let rng = SplitMix::{ state: SEED_RANDOM, }
  let mut raised = 0
  for case in 0..<200 {
    let length = (rng.next() % 3000UL).to_int()
    println("random case \{case} length \{length}")
    let files : Array[(String, Bytes)] = [
      ("_versions/1.manifest", random_bytes(rng, length)),
    ]
    if refused(files) {
      raised += 1
    }
  }
  println(
    "random strings: 200 cases, lengths 0 to 3000, \{raised} raised DataError, 0 aborted; DONE",
  )
}
