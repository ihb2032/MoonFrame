// Blackbox tests of malformed input: every truncation of every commit file
// of one small table, single-byte replacements and random byte strings —
// over the commits, and the same over one deletion-vector bitmap. Nothing
// is expected to answer anything in particular beyond three things: a call
// raises `DataError` — and nothing else — or answers; the codec's answer is
// the reference's wherever the reference answered the same bytes (the
// reference reader for the commits, the second reference for the bitmap:
// the generator beside them wrote what each answered into `.github/fixtures/delta/sweep.json`);
// and the codec's answer to every case, spelled out, is what it was when
// the sweep was pinned — a digest over them all. The mutated bytes are
// drawn here again, from the same seeds and by the same rules the generator
// drew them, so the corpus holds no byte of them; a fold of every number
// each stream drew proves both sides drew the same ones.

///|
const FNV_OFFSET : UInt64 = 0xCBF29CE484222325UL

///|
const FNV_PRIME : UInt64 = 0x100000001B3UL

///|
/// How many single-byte replacements, and how many random strings, each
/// sweep draws.
const REPLACEMENTS : Int32 = 200

///|
const RANDOM : Int32 = 200

///|
/// The characters a random string is built from when its first draw says
/// so: those JSON is written with, and its six structural signs alone.
const TEXT : String = "{}[]\":,\\0123456789abcdefijnorstuw.+- \n"

///|
const SIGNS : String = "{}\":,\n"

///|
/// SplitMix64: the stream of numbers both sides draw from. `mixed` folds
/// every number drawn so far, which is what a seed alone cannot prove.
struct SplitMix {
  mut state : UInt64
  mut mixed : UInt64
}

///|
fn SplitMix::new(seed : UInt64) -> SplitMix {
  { state: seed, mixed: 0UL, }
}

///|
/// The next number of the stream.
fn SplitMix::next(self : SplitMix) -> UInt64 {
  self.state = self.state + 0x9E3779B97F4A7C15UL
  let mut z = self.state
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL
  z = z ^ (z >> 31)
  self.mixed = self.mixed ^ z
  z
}

///|
/// A number as a decimal text spells it.
fn decimal(text : String) -> UInt64 {
  let mut value = 0UL
  for c in text.iter() {
    value = value * 10UL + (c.to_int() - '0'.to_int()).to_uint64()
  }
  value
}

///|
/// A digest in the making: FNV-1a over what is folded into it.
struct Digest {
  mut value : UInt64
}

///|
fn Digest::byte(self : Digest, byte : Byte) -> Unit {
  self.value = (self.value ^ byte.to_uint64()) * FNV_PRIME
}

///|
fn Digest::text(self : Digest, text : String) -> Unit {
  let bytes = @utf8.encode(text)
  for i in 0..<bytes.length() {
    self.byte(bytes[i])
  }
}

///|
/// The positions as little-endian numbers of `width` bits.
fn Digest::positions(
  self : Digest,
  positions : Array[Int32],
  width : Int64,
) -> Unit {
  for position in positions {
    let value = position.to_int64().reinterpret_as_uint64()
    let shifts = if width == 64L {
      [0, 8, 16, 24, 32, 40, 48, 56]
    } else {
      [0, 8, 16, 24]
    }
    for shift in shifts {
      self.byte(((value >> shift) & 0xFFUL).to_byte())
    }
  }
}

///|
/// `length` bytes of the stream. The first draw picks where they come from:
/// every byte equally, when it ends in 0 or 1; the characters JSON is
/// written with, when it ends in 2; its six structural signs, when it ends
/// in 3.
fn random_bytes(rng : SplitMix, length : Int32) -> Bytes {
  let mode = (rng.next() & 3UL).to_int()
  let alphabet = if mode == 2 {
    Some(@utf8.encode(TEXT))
  } else if mode == 3 {
    Some(@utf8.encode(SIGNS))
  } else {
    None
  }
  let out : Array[Byte] = []
  for _ in 0..<length {
    let draw = (rng.next() & 0xFFUL).to_int()
    out.push(
      match alphabet {
        Some(characters) => characters[draw % characters.length()]
        None => draw.to_byte()
      },
    )
  }
  Bytes::from_array(out)
}

///|
/// `data` with its byte at `at` replaced by `value`.
fn with_byte(data : Bytes, at : Int32, value : Byte) -> Bytes {
  let out = data.to_array()
  out[at] = value
  Bytes::from_array(out)
}

///|
/// The commit files with file `which` replaced by `data`.
fn with_file(files : Array[Bytes], which : Int32, data : Bytes) -> Array[Bytes] {
  let out = files.copy()
  out[which] = data
  out
}

///|
/// The first `length` bytes of `data`, as bytes of their own.
fn cut(data : Bytes, length : Int32) -> Bytes {
  Bytes::from_array(data[:length].to_array())
}

///|
/// What one family of the sweep came to.
struct Tally {
  mut cases : Int32
  mut refused : Int32
  mut answered : Int32
  /// The reference refused and the codec refused.
  mut both_refused : Int32
  /// Both answered, and alike.
  mut alike : Int32
  /// Both answered, and differently: never.
  mut differ : Int32
  /// The reference answered and the codec refused.
  mut stricter : Int32
  /// The reference refused and the codec answered.
  mut looser : Int32
  /// The reference died on it and the codec refused.
  mut crash_refused : Int32
  /// The first of each kind of difference, for the summary.
  stricter_examples : Array[String]
  looser_examples : Array[String]
}

///|
fn Tally::new() -> Tally {
  {
    cases: 0,
    refused: 0,
    answered: 0,
    both_refused: 0,
    alike: 0,
    differ: 0,
    stricter: 0,
    looser: 0,
    crash_refused: 0,
    stricter_examples: [],
    looser_examples: [],
  }
}

///|
/// A family's examples for a summary line: the first twenty, then how many
/// more there are.
fn examples(shown : Array[String]) -> String {
  let mut out = ""
  for i, example in shown {
    if i == 20 {
      return out + "; … \{shown.length() - 20} more"
    }
    if i > 0 {
      out += "; "
    }
    out += example
  }
  out
}

// ── the commits ──────────────────────────────────────────────────────────

///|
/// A plan as the sweep spells it: the version, then every file's path, size
/// and modification time, by path.
fn plan_text(plan : DeltaPlan) -> String {
  let spelled : Array[(String, String)] = plan
    .files()
    .map(file => {
      (
        file.path(),
        "\{file.path()};\{file.size_bytes()};\{file.modification_time_ms()}",
      )
    })
  spelled.sort_by(fn(a, b) { compare(a.0, b.0) })
  let out = StringBuilder()
  out.write_string(plan.version().to_string())
  for pair in spelled {
    out.write_char('|')
    out.write_string(pair.1)
  }
  out.to_string()
}

///|
/// A plan of the sweep, as the reference answered it.
fn reference_text(plan : Json) -> String raise {
  let out = StringBuilder()
  out.write_string(jint(jarray(plan)[0]).to_string())
  for file in jarray(jarray(plan)[1]) {
    let cells = jarray(file)
    out.write_char('|')
    out.write_string(jstring(cells[0]))
    out.write_char(';')
    out.write_string(jint(cells[1]).to_string())
    out.write_char(';')
    out.write_string(jint(cells[2]).to_string())
  }
  out.to_string()
}

///|
/// Hand the codec one mutated log and hold its answer against the
/// reference's. `boundary` says whether a truncation leaves whole lines.
fn check_log(
  tally : Tally,
  digest : Digest,
  kind : String,
  label : String,
  files : Array[Bytes],
  boundary : Bool,
  want : Json,
  plans : Array[Json],
) -> Unit raise {
  let commits : Array[DeltaCommit] = []
  for i, bytes in files {
    commits.push(DeltaCommit::DeltaCommit(i.to_int64(), bytes))
  }
  let got : Result[DeltaPlan, @types.DataError] = Ok(read_delta_log(commits)) catch {
    e => Err(e)
  }
  tally.cases += 1
  match got {
    Ok(plan) => {
      tally.answered += 1
      match want {
        String("r") => {
          tally.looser += 1
          tally.looser_examples.push(
            "\{label}: the codec reads it (version \{plan.version()}, \{plan.files().length()} files) where the reference refuses",
          )
        }
        Number(number, ..) => {
          let plan_index = number.to_int()
          if plan_index < 0 || plan_index >= plans.length() {
            fail("\{label}: a plan number past the sweep's plans")
          }
          if plan_text(plan) == reference_text(plans[plan_index]) {
            tally.alike += 1
          } else {
            tally.differ += 1
          }
        }
        other => fail("\{label}: the sweep's answer is \{other.stringify()}")
      }
      if kind == "truncation" && !boundary {
        tally.differ += 1
      }
      digest.text("p \{plan_text(plan)}\n")
    }
    Err(error) => {
      let message = error.message()
      assert_true(
        message.has_prefix("Parse error: delta: ") ||
        message.has_prefix("Unsupported: delta: "),
        msg="\{label}: \{message}",
      )
      tally.refused += 1
      digest.text("r \{message}\n")
      match want {
        String("r") => tally.both_refused += 1
        Number(_) => {
          tally.stricter += 1
          tally.stricter_examples.push("\{label}: \{message}")
        }
        other => fail("\{label}: the sweep's answer is \{other.stringify()}")
      }
    }
  }
}

///|
test "malformed commit bytes: every truncation, single-byte replacement and random string raises DataError or answers, never aborts, and answers as the reference does" {
  let sweep = fixture_json(".github/fixtures/delta/sweep.json")
  let table = jstring(field(sweep, "table"))
  let spelled = jarray(field(sweep, "commits"))
  let originals : Array[Bytes] = spelled.map(commit => {
    fixture(
      ".github/fixtures/delta/reference/\{table}/_delta_log/\{jstring(field(commit, "file"))}",
    )
  })
  let count = originals.length()
  for i, commit in spelled {
    assert_eq(
      originals[i].length().to_int64(),
      jint(field(commit, "length")),
      msg="\{table}: commit \{i}: its length",
    )
  }
  let part = field(sweep, "log")
  let answers = jarray(field(part, "answers"))
  let plans = jarray(field(part, "plans"))
  let names : Array[String] = jarray(field(part, "kinds")).map(kind => {
    jstring(jarray(kind)[0])
  })
  let counts : Array[Int32] = jarray(field(part, "kinds")).map(kind => {
    jint(jarray(kind)[1]).to_int()
  })
  assert_eq(counts.length(), 3, msg="the sweep's families")
  let seeds = jarray(field(sweep, "seeds"))
  let streams = jarray(field(part, "streams"))
  let digest = Digest::{ value: FNV_OFFSET, }
  let tallies : Array[Tally] = counts.map(_ => Tally::new())
  let mut at = 0

  // every truncation of every commit file: a commit reads only when its
  // lines are left whole — cut to nothing, after a newline, or just before one
  println("sweep: commits: truncating every commit file at every length")
  for i in 0..<count {
    let whole = originals[i]
    for length in 0..<=whole.length() {
      let boundary = length == 0 ||
        length == whole.length() ||
        whole[length] == b'\n' ||
        whole[length - 1] == b'\n'
      check_log(
        tallies[0],
        digest,
        "truncation",
        "file \{i} cut to \{length} of \{whole.length()} bytes",
        with_file(originals, i, cut(whole, length)),
        boundary,
        answers[at],
        plans,
      )
      at += 1
    }
  }
  assert_eq(at, counts[0], msg="the truncations")

  // single-byte replacements
  println(
    "sweep: commits: replacing one byte of a commit file, \{REPLACEMENTS} times",
  )
  let replaced = SplitMix::new(decimal(jstring(jarray(seeds[0])[0])))
  for _ in 0..<REPLACEMENTS {
    let which = (replaced.next() % count.to_uint64()).to_int()
    let whole = originals[which]
    let at_byte = (replaced.next() % whole.length().to_uint64()).to_int()
    let mut value = ((replaced.next() >> 8) & 0xFFUL).to_byte()
    if value == whole[at_byte] {
      value = value ^ b'\xFF'
    }
    check_log(
      tallies[1],
      digest,
      "replacement",
      "byte \{at_byte} of file \{which}",
      with_file(originals, which, with_byte(whole, at_byte, value)),
      true,
      answers[at],
      plans,
    )
    at += 1
  }
  assert_eq(at, counts[0] + counts[1], msg="the replacements")
  assert_eq(
    replaced.mixed.to_string(),
    jstring(jarray(streams[0])[0]),
    msg="the numbers the replacement stream drew",
  )

  // random byte strings
  println(
    "sweep: commits: random byte strings in place of a commit file, \{RANDOM} times",
  )
  let random = SplitMix::new(decimal(jstring(jarray(seeds[1])[0])))
  for _ in 0..<RANDOM {
    let which = (random.next() % count.to_uint64()).to_int()
    let length = (1L +
    (random.next() % originals[which].length().to_uint64()).reinterpret_as_int64()).to_int()
    check_log(
      tallies[2],
      digest,
      "random",
      "\{length} bytes in place of file \{which}",
      with_file(originals, which, random_bytes(random, length)),
      true,
      answers[at],
      plans,
    )
    at += 1
  }
  assert_eq(at, answers.length(), msg="every answer of the sweep is used")
  assert_eq(
    random.mixed.to_string(),
    jstring(jarray(streams[1])[0]),
    msg="the numbers the random stream drew",
  )

  let mut cases = 0
  let mut refused = 0
  let mut answered = 0
  for i, tally in tallies {
    let kind = names[i]
    println(
      "sweep: commits: \{kind}: \{tally.cases} cases; raised DataError: \{tally.refused}; answered: \{tally.answered}; with the reference: both refused \{tally.both_refused}, both answered alike \{tally.alike}, answered differently \{tally.differ}, refused where it read \{tally.stricter}, read where it refused \{tally.looser}",
    )
    if tally.stricter > 0 {
      println(
        "sweep: commits: \{kind}: refused where the reference read: \{examples(tally.stricter_examples)}",
      )
    }
    if tally.looser > 0 {
      println(
        "sweep: commits: \{kind}: read where the reference refused: \{examples(tally.looser_examples)}",
      )
    }
    assert_eq(
      tally.differ,
      0,
      msg="\{kind}: the codec and the reference answer differently",
    )
    if kind == "truncation" {
      assert_eq(
        tally.stricter,
        0,
        msg="\{kind}: the codec refuses a truncation the reference reads",
      )
      assert_eq(
        tally.looser,
        0,
        msg="\{kind}: the codec reads a truncation the reference refuses",
      )
    }
    if kind == "random" {
      assert_eq(
        tally.answered,
        0,
        msg="\{kind}: the codec reads \{tally.answered} of the random strings",
      )
    }
    cases += tally.cases
    refused += tally.refused
    answered += tally.answered
  }
  if cases < 3000 ||
    tallies[1].cases != REPLACEMENTS ||
    tallies[2].cases != RANDOM {
    fail("only \{cases} cases were swept")
  }
  println(
    "sweep: commits: \{cases} malformed logs; every call raised DataError or answered; raised: \{refused}; answered: \{answered}; codec digest over every answer: \{digest.value}",
  )
  // the digest is pinned once the codec's answers have been read: from then
  // on a change to any answer is a change to account for
  let pinned = jstring(field(field(sweep, "codec"), "log"))
  if pinned.is_empty() {
    println("sweep: commits: the digest is not pinned in the corpus yet")
  } else {
    assert_eq(
      digest.value.to_string(),
      pinned,
      msg="the codec's answers to the malformed commits changed; its digest is now \{digest.value} — pin it in the generator's sweep module once the change is accounted for",
    )
  }
}

// ── the deletion-vector bitmap ───────────────────────────────────────────

///|
/// What the decoder answers for a vector, spelled: its positions' count and
/// digest, or the refusal's text.
fn decoded_text(bytes : Bytes, size : Int64) -> String {
  let got : Result[Array[Int32], @types.DataError] = Ok(
    decode_deletion_vector(bytes, 0L, size),
  ) catch {
    e => Err(e)
  }
  match got {
    Ok(positions) => {
      let digest = Digest::{ value: FNV_OFFSET, }
      digest.positions(positions, 64L)
      "p \{positions.length()} \{digest.value}"
    }
    Err(error) => "r \{error.message()}"
  }
}

///|
/// Hand the decoder one mutated vector and hold its answer against the
/// second reference's.
fn sweep_vector(
  tally : Tally,
  digest : Digest,
  label : String,
  bytes : Bytes,
  size : Int64,
  want : Json,
) -> Unit raise {
  let got : Result[Array[Int32], @types.DataError] = Ok(
    decode_deletion_vector(bytes, 0L, size),
  ) catch {
    e => Err(e)
  }
  tally.cases += 1
  match got {
    Ok(positions) => {
      tally.answered += 1
      assert_true(ascending(positions), msg="\{label}: the positions")
      digest.text("p \{positions.length()}")
      digest.positions(positions, 64L)
      match want {
        String("x") => tally.differ += 1 // the bytes are no bitmap, as the decoder's own rule says
        String("r") => {
          tally.looser += 1
          tally.looser_examples.push(
            "\{label}: the codec decodes \{positions.length()} positions where the second reference refuses",
          )
        }
        String("c") => {
          tally.looser += 1
          tally.looser_examples.push(
            "\{label}: the codec decodes \{positions.length()} positions where the second reference dies",
          )
        }
        Array(reference) => {
          let width = jint(reference[0])
          let expected = Digest::{ value: FNV_OFFSET, }
          expected.positions(positions, width)
          if positions.length().to_int64() == jint(reference[1]) &&
            expected.value.to_string() == jstring(reference[2]) {
            tally.alike += 1
          } else {
            tally.differ += 1
          }
        }
        other => fail("\{label}: the sweep's answer is \{other.stringify()}")
      }
    }
    Err(error) => {
      let message = error.message()
      assert_true(
        message.has_prefix("Parse error: delta: ") ||
        message.has_prefix("Unsupported: delta: "),
        msg="\{label}: \{message}",
      )
      tally.refused += 1
      digest.text("r \{message}\n")
      match want {
        String("r") | String("x") => tally.both_refused += 1
        String("c") => tally.crash_refused += 1
        Array(_) => {
          tally.stricter += 1
          tally.stricter_examples.push("\{label}: \{message}")
        }
        other => fail("\{label}: the sweep's answer is \{other.stringify()}")
      }
    }
  }
}

///|
test "malformed deletion-vector bytes: every truncation, single-byte replacement and random string raises DataError or answers, never aborts, and answers as the second reference does" {
  let sweep = fixture_json(".github/fixtures/delta/sweep.json")
  let part = field(sweep, "bitmap")
  let bitmap = hex_bytes(jstring(field(part, "hex")))
  let length = bitmap.length()
  assert_eq(
    length.to_int64(),
    jint(field(part, "length")),
    msg="the bitmap's length",
  )
  let answers = jarray(field(part, "answers"))
  let names : Array[String] = jarray(field(part, "kinds")).map(kind => {
    jstring(jarray(kind)[0])
  })
  let counts : Array[Int32] = jarray(field(part, "kinds")).map(kind => {
    jint(jarray(kind)[1]).to_int()
  })
  assert_eq(counts.length(), 3, msg="the sweep's families")
  let seeds = jarray(field(sweep, "seeds"))
  let streams = jarray(field(part, "streams"))
  let digest = Digest::{ value: FNV_OFFSET, }
  let tallies : Array[Tally] = counts.map(_ => Tally::new())
  let mut at = 0

  // every truncation, asked for with the size its bytes have: the decoder
  // reads no further than the size it is given, so the whole bitmap behind
  // a shorter size stands for the cut bytes — and at every length that is a
  // multiple of 97 the bytes cut for real are asked too, and answer the same
  println("sweep: vector: truncating the bitmap at every length")
  let mut cut_alike = 0
  for size in 0..<=length {
    sweep_vector(
      tallies[0],
      digest,
      "cut to \{size} of \{length} bytes",
      bitmap,
      size.to_int64(),
      answers[at],
    )
    at += 1
    if size % 97 == 0 || size == length {
      assert_eq(
        decoded_text(cut(bitmap, size), size.to_int64()),
        decoded_text(bitmap, size.to_int64()),
        msg="cut to \{size}: the bytes cut for real and the whole bitmap behind a shorter size",
      )
      cut_alike += 1
    }
  }
  assert_eq(at, counts[0], msg="the truncations")
  println(
    "sweep: vector: at \{cut_alike} lengths the bytes cut for real answer as the whole bitmap behind the shorter size does",
  )

  println("sweep: vector: replacing one byte, \{REPLACEMENTS} times")
  let replaced = SplitMix::new(decimal(jstring(jarray(seeds[0])[0])))
  for _ in 0..<REPLACEMENTS {
    let at_byte = (replaced.next() % length.to_uint64()).to_int()
    let mut value = ((replaced.next() >> 8) & 0xFFUL).to_byte()
    if value == bitmap[at_byte] {
      value = value ^ b'\xFF'
    }
    sweep_vector(
      tallies[1],
      digest,
      "byte \{at_byte}",
      with_byte(bitmap, at_byte, value),
      length.to_int64(),
      answers[at],
    )
    at += 1
  }
  assert_eq(at, counts[0] + counts[1], msg="the replacements")
  assert_eq(
    replaced.mixed.to_string(),
    jstring(jarray(streams[0])[0]),
    msg="the numbers the replacement stream drew",
  )

  println("sweep: vector: random byte strings, \{RANDOM} times")
  let random = SplitMix::new(decimal(jstring(jarray(seeds[1])[0])))
  for _ in 0..<RANDOM {
    let size = (1L + (random.next() % length.to_uint64()).reinterpret_as_int64()).to_int()
    sweep_vector(
      tallies[2],
      digest,
      "\{size} random bytes",
      random_bytes(random, size),
      size.to_int64(),
      answers[at],
    )
    at += 1
  }
  assert_eq(at, answers.length(), msg="every answer of the sweep is used")
  assert_eq(
    random.mixed.to_string(),
    jstring(jarray(streams[1])[0]),
    msg="the numbers the random stream drew",
  )

  let mut cases = 0
  let mut refused = 0
  let mut answered = 0
  for i, tally in tallies {
    let kind = names[i]
    println(
      "sweep: vector: \{kind}: \{tally.cases} cases; raised DataError: \{tally.refused}; answered: \{tally.answered}; with the second reference: both refused \{tally.both_refused}, both answered alike \{tally.alike}, answered differently \{tally.differ}, refused where it decoded \{tally.stricter}, decoded where it refused or died \{tally.looser}, refused where it died \{tally.crash_refused}",
    )
    if tally.stricter > 0 {
      println(
        "sweep: vector: \{kind}: refused where the second reference decoded: \{examples(tally.stricter_examples)}",
      )
    }
    if tally.looser > 0 {
      println(
        "sweep: vector: \{kind}: decoded where the second reference did not: \{examples(tally.looser_examples)}",
      )
    }
    assert_eq(
      tally.differ,
      0,
      msg="\{kind}: the codec and the second reference answer differently",
    )
    assert_eq(
      tally.looser,
      0,
      msg="\{kind}: the codec decodes bytes the second reference refuses",
    )
    if kind == "truncation" {
      assert_eq(
        tally.stricter,
        0,
        msg="\{kind}: the codec refuses a truncation the second reference decodes",
      )
    }
    if kind == "random" {
      assert_eq(
        tally.answered,
        0,
        msg="\{kind}: the codec decodes \{tally.answered} of the random strings",
      )
    }
    cases += tally.cases
    refused += tally.refused
    answered += tally.answered
  }
  if cases < 8000 ||
    tallies[1].cases != REPLACEMENTS ||
    tallies[2].cases != RANDOM {
    fail("only \{cases} vectors were swept")
  }
  println(
    "sweep: vector: \{cases} malformed vectors; every call raised DataError or answered; raised: \{refused}; answered: \{answered}; codec digest over every answer: \{digest.value}",
  )
  let pinned = jstring(field(field(sweep, "codec"), "bitmap"))
  if pinned.is_empty() {
    println("sweep: vector: the digest is not pinned in the corpus yet")
  } else {
    assert_eq(
      digest.value.to_string(),
      pinned,
      msg="the codec's answers to the malformed vectors changed; its digest is now \{digest.value} — pin it in the generator's sweep module once the change is accounted for",
    )
  }
}
