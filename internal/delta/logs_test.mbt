// Blackbox tests over the log cases in `.github/fixtures/delta/logs.json`: commit texts
// the generator built from a table the reference writer wrote — a member
// replaced, dropped or given another value, a line made something else, a
// commit added — each with the plan the codec is expected to answer or the
// exact variant and text of its refusal. the generator beside them wrote them
// from the protocol and the task's wording, apart from the codec's sources.

///|
/// The text of a commit a log case names: a number into the pool of commit
/// texts, or one of the pool's commits with lines put at given places —
/// replacing the commit's own or following its last.
fn commit_text(pool : Array[String], spec : Json) -> String raise {
  if spec is Number(number, ..) {
    let at = number.to_int()
    if at < 0 || at >= pool.length() {
      fail("a commit number past the pool")
    }
    return pool[at]
  }
  let base = jint(field(spec, "from")).to_int()
  if base < 0 || base >= pool.length() {
    fail("a base commit past the pool")
  }
  // The pool spells a commit as its actions, one a line, each line
  // ended by a newline.
  let lines : Array[String] = []
  for line in pool[base].split("\n") {
    if !line.is_empty() {
      lines.push(line.to_owned())
    }
  }
  for replacement in jarray(field(spec, "lines")) {
    let pair = jarray(replacement)
    let at = jint(pair[0]).to_int()
    if at < 0 {
      fail("a line's place below the commit's first")
    }
    while lines.length() <= at {
      lines.push("")
    }
    lines[at] = jstring(pair[1])
  }
  let out = StringBuilder()
  for line in lines {
    out.write_string(line)
    out.write_char('\n')
  }
  out.to_string()
}

///|
test "every log case reads as its sidecar spells it, or is refused as its sidecar says" {
  let whole = fixture_json(".github/fixtures/delta/logs.json")
  let pool : Array[String] = jarray(field(whole, "commits")).map(jstring)
  let cases = jarray(field(whole, "cases"))
  let differences : Array[String] = []
  let mut count = 0
  let mut read = 0
  let mut refused = 0
  let mut compared = 0
  let mut decoded = 0
  for case in cases {
    let name = jstring(field(case, "name"))
    let commits : Array[DeltaCommit] = []
    if has_member(case, "text") {
      for i, text in jstrings(field(case, "text")) {
        commits.push(DeltaCommit::DeltaCommit(i.to_int64(), @utf8.encode(text)))
      }
    } else {
      let specs = jarray(field(case, "commits"))
      for i, spec in specs {
        let version = if has_member(case, "versions") {
          jint(jarray(field(case, "versions"))[i])
        } else {
          i.to_int64()
        }
        commits.push(
          DeltaCommit::DeltaCommit(
            version,
            @utf8.encode(commit_text(pool, spec)),
          ),
        )
      }
    }
    count += 1
    match jstring(field(case, "codec")) {
      "refuses" => {
        differences.push(
          refusal_differences(
            name,
            commits,
            jstring(field(case, "variant")),
            jstring(field(case, "message")),
          ),
        )
        refused += 1
      }
      "reads" => {
        let got : Result[DeltaPlan, @types.DataError] = Ok(
          read_delta_log(commits),
        ) catch {
          e => Err(e)
        }
        match got {
          Ok(plan) => {
            read += 1
            let last = if has_member(case, "versions") {
              jint(jarray(field(case, "versions"))[commits.length() - 1])
            } else {
              (commits.length() - 1).to_int64()
            }
            if plan.version() != last {
              differences.push(
                "\{name}: the plan is version \{plan.version()} where the log ends at \{last}",
              )
            }
            compared += check_plan(name, plan, field(case, "plan"))
            decoded += check_inline_vectors(name, plan, case)
          }
          Err(error) =>
            differences.push(
              "\{name}: the codec refuses a log its sidecar says it reads: \{error.message()}",
            )
        }
      }
      other => fail("\{name}: its case says the codec \"\{other}\"")
    }
  }
  // 347 cases: 81 read, 266 refused
  if count < 300 || read < 70 || refused < 240 || compared < 500 {
    fail(
      "only \{count} log cases were checked, \{read} read and \{refused} refused, \{compared} facts compared",
    )
  }
  // The corpus spells positions for one inline vector of the log cases:
  // the protocol's own example.
  if decoded < 1 {
    fail("no inline vector of the log cases was decoded")
  }
  if !differences.is_empty() {
    let kept : Array[String] = differences.filter(text => !text.is_empty())
    if !kept.is_empty() {
      fail(
        "\{kept.length()} log cases differ from their sidecars:\n\{kept.join("\n")}",
      )
    }
  }
  println(
    "log cases: \{count}; read: \{read}; refused by variant and exact text: \{refused}; facts compared: \{compared}; inline vectors decoded: \{decoded}",
  )
}

///|
/// Decode the inline vectors a log case spells positions for, and compare
/// the positions; answers how many were decoded.
fn check_inline_vectors(
  name : String,
  plan : DeltaPlan,
  case : Json,
) -> Int32 raise {
  if !has_member(case, "vectors") {
    return 0
  }
  let marked = match field(case, "vectors") {
    Object(members) => members
    _ => return 0
  }
  let mut decoded = 0
  for path, wanted in marked {
    if wanted is Null {
      continue
    }
    let mut vector : DeltaDeletionVector? = None
    for file in plan.files() {
      if file.path() == path {
        vector = file.deletion_vector()
      }
    }
    match vector {
      Some(found) =>
        if found.storage_type() == "i" {
          let got : Array[Int32] = decode_deletion_vector(
            found.inline_data(),
            found.offset(),
            found.size_in_bytes(),
          ) catch {
            e =>
              fail(
                "\{name}: \{path}: the inline vector does not decode: \{e.message()}",
              )
          }
          assert_eq(
            got,
            listed_positions(wanted),
            msg="\{name}: \{path}: the vector's positions",
          )
          decoded += 1
        }
      None => fail("\{name}: \{path} was to carry a deletion vector")
    }
  }
  decoded
}
