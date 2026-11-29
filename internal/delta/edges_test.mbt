// Blackbox tests of the edges of the public surface: what a caller keeps
// and what the codec keeps. Every array the plan answers is the plan's own —
// a caller cannot change a plan through one — and a plan does not hold the
// caller's commits, so a caller cannot change a plan through those either.
// The rest spells the surface's answers where a caller can step off it: no
// commit, a log starting anywhere but at version 0, a column the table does
// not hold, and a vector's range asked for outside its bytes.

///|
/// The commits of a table of the corpus, as a caller builds them: one
/// `DeltaCommit` a commit file, in the order the log spells them.
fn table_commits(table : String) -> Array[DeltaCommit] raise {
  let sidecar = fixture_json(".github/fixtures/delta/reference/\{table}.json")
  let commits : Array[DeltaCommit] = []
  for commit in jarray(field(sidecar, "commits")) {
    commits.push(
      DeltaCommit::DeltaCommit(
        jint(field(commit, "version")),
        fixture(
          ".github/fixtures/delta/reference/\{table}/_delta_log/\{jstring(field(commit, "file"))}",
        ),
      ),
    )
  }
  commits
}

///|
/// A table's plan; a refusal fails the test with the codec's words, since
/// every table these tests name is one its sidecar says the codec reads.
fn table_plan(table : String) -> DeltaPlan raise {
  let commits = table_commits(table)
  read_delta_log(commits) catch {
    e =>
      fail(
        "\{table}: the codec refuses a table its sidecar says it reads: \{e.message()}",
      )
  }
}

///|
/// A plan spelled out whole — its version, its columns with their dtypes
/// and nullable flags, its partition columns, its files with their sizes,
/// times, partition values and deletion vectors — so two readings can be
/// told apart, or told not to be.
fn spelled_plan(plan : DeltaPlan) -> String {
  let out = StringBuilder()
  out.write_string("version \{plan.version()}; columns")
  for column in plan.fields() {
    out.write_string(
      " \{column.name()}:\{column.dtype().to_string()}:\{column.nullable()}",
    )
  }
  out.write_string("; partition columns")
  for column in plan.partition_columns() {
    out.write_string(" \{column}")
  }
  out.write_string("; files")
  for file in plan.files() {
    out.write_string(
      " \{file.path()}|\{file.size_bytes()}|\{file.modification_time_ms()}",
    )
    for pair in file.partition_values() {
      out.write_string("(\{pair.0}=\{pair.1})")
    }
    match file.deletion_vector() {
      None => out.write_string("|no vector")
      Some(vector) =>
        out.write_string(
          "|\{vector.storage_type()}|\{vector.path()}|\{vector.offset()}|\{vector.size_in_bytes()}|\{vector.cardinality()}|\{hex_text(vector.inline_data())}",
        )
    }
  }
  out.to_string()
}

///|
/// The tables the ownership tests read: one plain, one partitioned, one
/// under the name mapping, one with a deletion vector — so every array an
/// accessor answers has something in it somewhere.
fn owned() -> Array[String] {
  ["several_appends", "partitioned_string", "mapping_name", "dv_file"]
}

///|
test "every array a plan answers is the plan's own: emptying it changes nothing the plan answers" {
  let tables = owned()
  let mut checked = 0
  for table in tables {
    let plan = table_plan(table)
    let before = spelled_plan(plan)
    let files = plan.files()
    let fields = plan.fields()
    let columns = plan.partition_columns()
    let values = files[0].partition_values()
    assert_true(files.length() > 0, msg="\{table}: files to answer")
    assert_true(fields.length() > 0, msg="\{table}: fields to answer")
    if table == "partitioned_string" {
      assert_true(
        columns.length() > 0,
        msg="\{table}: partition columns to answer",
      )
      assert_true(
        values.length() > 0,
        msg="\{table}: partition values to answer",
      )
    }
    files.clear()
    fields.clear()
    columns.clear()
    values.clear()
    if plan.files().length() == 0 {
      fail("\{table}: the plan answers the very array it answered before")
    }
    assert_eq(
      spelled_plan(plan),
      before,
      msg="\{table}: the plan after its arrays were emptied",
    )
    checked += 1
  }
  if checked < 4 {
    fail("only \{checked} tables were read")
  }
  println(
    "edges: the arrays \{checked} plans answer are their own: emptying one changes nothing",
  )
}

///|
test "a plan does not hold the caller's commits: the caller's array can change under it" {
  let tables = owned()
  for table in tables {
    let commits = table_commits(table)
    let plan = read_delta_log(commits) catch {
      e => fail("\{table}: \{e.message()}")
    }
    let before = spelled_plan(plan)
    // the caller reuses its array for another table
    commits.clear()
    commits.push(DeltaCommit::DeltaCommit(99L, b"{}\n"))
    commits.push(DeltaCommit::DeltaCommit(100L, b""))
    assert_eq(
      spelled_plan(plan),
      before,
      msg="\{table}: the plan under a changed commits array",
    )
    // and the same files read again answer the same plan
    assert_eq(
      spelled_plan(table_plan(table)),
      before,
      msg="\{table}: read again",
    )
  }
  println(
    "edges: \{tables.length()} plans do not change under the caller's commits array",
  )
}

///|
test "a commit holds the bytes it was built from, not the caller's array of them" {
  let sidecar = fixture_json(".github/fixtures/delta/reference/one_append.json")
  let spelled = jarray(field(sidecar, "commits"))[0]
  let whole = fixture(
    ".github/fixtures/delta/reference/one_append/_delta_log/\{jstring(field(spelled, "file"))}",
  )
  let before = spelled_plan(table_plan("one_append"))
  // the caller keeps the array it made the bytes from, and overwrites it
  let kept : Array[Byte] = whole.to_array()
  let commits : Array[DeltaCommit] = [
    DeltaCommit::DeltaCommit(
      jint(field(spelled, "version")),
      Bytes::from_array(kept),
    ),
  ]
  for i in 0..<kept.length() {
    kept[i] = b'x'
  }
  let plan = read_delta_log(commits) catch {
    e => fail("the commit changed under the caller's array: \{e.message()}")
  }
  assert_eq(
    spelled_plan(plan),
    before,
    msg="the plan read from a commit built before the array was overwritten",
  )
  println("edges: a commit of \{whole.length()} bytes keeps its own bytes")
}

///|
test "the surface at its edges: no commit, a log from anywhere but version 0, a column the table does not hold" {
  // no commit at all
  let empty : Result[DeltaPlan, @types.DataError] = Ok(read_delta_log([])) catch {
    e => Err(e)
  }
  match empty {
    Ok(plan) =>
      fail("the codec reads \{plan.files().length()} files from no commit")
    Err(error) => {
      assert_eq(variant(error), "Unsupported", msg="no commit")
      assert_eq(
        error.message(),
        rendered(
          "Unsupported", "delta: the log holds no commit: this reader reads a log from version 0 and reads no checkpoint",
        ),
        msg="no commit",
      )
    }
  }
  // a log starting at the last version a 64-bit count spells
  let last = jarray(
      field(
        fixture_json(".github/fixtures/delta/reference/several_appends.json"),
        "commits",
      ),
    )[0]
  let text = fixture(
    ".github/fixtures/delta/reference/several_appends/_delta_log/\{jstring(field(last, "file"))}",
  )
  let far : Result[DeltaPlan, @types.DataError] = Ok(
    read_delta_log([DeltaCommit::DeltaCommit(9223372036854775807L, text)]),
  ) catch {
    e => Err(e)
  }
  match far {
    Ok(plan) =>
      fail("the codec reads a log starting at version \{plan.version()}")
    Err(error) => {
      assert_eq(
        variant(error),
        "Unsupported",
        msg="a log from the last version",
      )
      assert_eq(
        error.message(),
        rendered(
          "Unsupported", "delta: the log starts at version 9223372036854775807: this reader reads a log from version 0 and reads no checkpoint",
        ),
        msg="a log from the last version",
      )
    }
  }
  // a commit out of turn, at the top of the count
  let sequence : Result[DeltaPlan, @types.DataError] = Ok(
    read_delta_log([
      DeltaCommit::DeltaCommit(0L, text),
      DeltaCommit::DeltaCommit(9223372036854775807L, text),
    ]),
  ) catch {
    e => Err(e)
  }
  match sequence {
    Ok(plan) =>
      fail(
        "the codec reads \{plan.files().length()} files from two versions out of turn",
      )
    Err(error) => {
      assert_eq(variant(error), "ParseError", msg="versions out of turn")
      assert_eq(
        error.message(),
        rendered(
          "ParseError", "delta: commit 1 is version 9223372036854775807 where 1 follows 0: a log's versions run one after the other",
        ),
        msg="versions out of turn",
      )
    }
  }
  // a column the table does not hold: its own name without the mapping, no
  // name under it
  let plain = table_plan("several_appends")
  assert_eq(
    plain.physical_name("a column the table does not hold"),
    "a column the table does not hold",
    msg="no mapping",
  )
  assert_eq(plain.physical_name(""), "", msg="the empty name, with no mapping")
  let mapped = table_plan("mapping_name")
  assert_eq(
    mapped.physical_name("a column the table does not hold"),
    "",
    msg="under the mapping",
  )
  assert_eq(
    mapped.physical_name(""),
    "",
    msg="the empty name, under the mapping",
  )
  for column in mapped.fields() {
    let physical = mapped.physical_name(column.name())
    assert_true(
      physical.has_prefix("col-"),
      msg="\{column.name()}: its physical name \{physical}",
    )
    assert_true(
      physical != column.name(),
      msg="\{column.name()}: mapped to another name",
    )
  }
  println(
    "edges: no commit, a log from version 9223372036854775807, a commit out of turn, and an unknown column answer as spelled",
  )
}

///|
test "a deletion vector asked for outside its bytes is refused by name of the byte, and its positions are its own" {
  let sidecar = fixture_json(".github/fixtures/delta/reference/dv_inline.json")
  let mut bytes : Bytes = b""
  let mut size = 0L
  for file in jarray(field(sidecar, "files")) {
    let vector = field(file, "deletion_vector")
    if has_member(vector, "inline_hex") {
      bytes = hex_bytes(jstring(field(vector, "inline_hex")))
      size = jint(field(vector, "size_in_bytes"))
    }
  }
  assert_true(size > 0L, msg="dv_inline carries an inline vector")
  assert_eq(bytes.length().to_int64(), size, msg="the inline vector's length")
  let marked = jarray(field(sidecar, "deleted"))[0]
  let positions = listed_positions(field(marked, "positions"))
  let decoded = decode_deletion_vector(bytes, 0L, size) catch {
    e => fail("the inline vector does not decode: \{e.message()}")
  }
  assert_eq(decoded, positions, msg="the inline vector's positions")
  // the array answered is the caller's own: emptying it leaves the next
  // call's answer whole
  decoded.clear()
  let again = decode_deletion_vector(bytes, 0L, size) catch {
    e => fail("\{e.message()}")
  }
  assert_eq(again, positions, msg="decoded again")
  // the range asked for, outside the bytes
  let outside : Array[(String, Int64, Int64)] = [
    ("delta: a deletion vector's offset -1 is negative", -1L, size),
    ("delta: a deletion vector's size -1 is negative", 0L, -1L),
    (
      "delta: the bytes end at \{size} before a deletion vector at offset \{size + 1L} with size \{size}",
      size + 1L,
      size,
    ),
    (
      "delta: the bytes end at \{size} before a deletion vector at offset 0 with size \{size + 1L}",
      0L,
      size + 1L,
    ),
    ("delta: byte 0: 3 bytes are too few for a deletion vector", 0L, 3L),
    ("delta: byte \{size}: 0 bytes are too few for a deletion vector", size, 0L),
  ]
  for wanted in outside {
    let (message, offset, length) = wanted
    let got : Result[Array[Int32], @types.DataError] = Ok(
      decode_deletion_vector(bytes, offset, length),
    ) catch {
      e => Err(e)
    }
    match got {
      Ok(answer) =>
        fail(
          "offset \{offset}, size \{length}: the codec answers \{answer.length()} positions",
        )
      Err(error) => {
        assert_eq(
          variant(error),
          "ParseError",
          msg="offset \{offset}, size \{length}",
        )
        assert_eq(
          error.message(),
          rendered("ParseError", message),
          msg="offset \{offset}, size \{length}",
        )
      }
    }
  }
  // a vector that marks nothing decodes to no position at all
  let none = vector_named("64_empty")
  let none_bytes = hex_bytes(jstring(field(none, "bytes_hex")))
  let none_offset = jint(field(none, "offset"))
  let none_size = jint(field(none, "size"))
  let nothing = decode_deletion_vector(none_bytes, none_offset, none_size) catch {
    e => fail("the empty vector does not decode: \{e.message()}")
  }
  assert_eq(nothing.length(), 0, msg="the empty vector's positions")
  println(
    "edges: a deletion vector's range outside its bytes is refused in \{outside.length()} spellings; a vector that marks nothing decodes to no position",
  )
}

///|
/// A decode vector of the corpus, by name.
fn vector_named(name : String) -> Json raise {
  for vector in jarray(fixture_json(".github/fixtures/delta/vectors.json")) {
    if jstring(field(vector, "name")) == name {
      return vector
    }
  }
  fail("no vector named \"\{name}\" in the corpus")
}
