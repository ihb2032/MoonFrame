// Blackbox tests over the reference tables. Every table directory under
// `.github/fixtures/delta/reference/` was written by the reference writer
// or derived from one it wrote by a commit the generator appended
// or patched — deletion vectors among them, since that writer produces
// none. The JSON beside each table holds what the reference reader itself
// answered for it, and, for a table the codec refuses, the exact variant
// and text of the refusal; the generator beside them wrote both.

///|
test "every reference table reads as its sidecar spells it, or is refused as its sidecar says" {
  // The index lists what the generator wrote. It is read rather than a
  // count, so the test passes on any corpus the generator writes.
  let index = jarray(
    fixture_json(".github/fixtures/delta/reference/index.json"),
  )
  let listed : Array[String] = index.map(entry => jstring(field(entry, "table")))
  // Every sidecar in the directory belongs to a listed table: a file the
  // generator did not write cannot go unchecked.
  let present = @fs.read_dir(".github/fixtures/delta/reference") catch {
    _ => fail("cannot list the corpus")
  }
  for name in present {
    if name.has_suffix(".json") && name != "index.json" {
      let table = name[:name.length() - 5].to_owned()
      if !listed.contains(table) {
        fail(
          ".github/fixtures/delta/reference/\{name} is not in the index the generator wrote",
        )
      }
    }
  }
  let mut tables = 0
  let mut read = 0
  let mut refused = 0
  let mut compared = 0
  let mut files = 0
  let mut vectors = 0
  let mut vector_positions = 0
  let mut mapped = 0
  // Every difference, all of them: the test fails with the list, so one
  // run tells everything that differs.
  let differences : Array[String] = []
  for entry in index {
    let table = jstring(field(entry, "table"))
    let sidecar = fixture_json(".github/fixtures/delta/reference/\{table}.json")
    let spelled = jarray(field(sidecar, "commits"))
    let commit_files : Array[String] = spelled.map(commit => {
      jstring(field(commit, "file"))
    })
    let in_log = @fs.read_dir(
      ".github/fixtures/delta/reference/\{table}/_delta_log",
    ) catch {
      _ => fail("\{table}: cannot list its log")
    }
    for name in in_log {
      if name.has_suffix(".json") && !commit_files.contains(name) {
        differences.push(
          "\{table}: \{name} is a commit file its sidecar does not list",
        )
      }
    }
    let commits : Array[DeltaCommit] = []
    for commit in spelled {
      commits.push(
        DeltaCommit::DeltaCommit(
          jint(field(commit, "version")),
          fixture(
            ".github/fixtures/delta/reference/\{table}/_delta_log/\{jstring(field(commit, "file"))}",
          ),
        ),
      )
    }
    tables += 1
    match jstring(field(sidecar, "codec")) {
      "refuses" => {
        let wanted = field(sidecar, "refusal")
        differences.push(
          refusal_differences(
            table,
            commits,
            jstring(field(wanted, "variant")),
            jstring(field(wanted, "message")),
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
            let last = spelled[spelled.length() - 1]
            if plan.version() != jint(field(last, "version")) {
              differences.push(
                "\{table}: the plan is version \{plan.version()} where the log ends at \{jint(field(last, "version"))}",
              )
            }
            compared += check_plan(table, plan, sidecar)
            files += plan.files().length()
            if !jarray(field(sidecar, "physical_names")).is_empty() {
              mapped += 1
            }
            let decoded = check_deleted(table, plan, sidecar)
            vectors += decoded.0
            vector_positions += decoded.1
            // the reference reader opened the table too
            if !jbool(field(field(sidecar, "reference"), "opens")) {
              differences.push("\{table}: the reference reader did not open it")
            }
          }
          Err(error) =>
            differences.push(
              "\{table}: the codec refuses a table its sidecar says it reads: \{error.message()}",
            )
        }
      }
      other => fail("\{table}: its sidecar says the codec \"\{other}\"")
    }
  }
  // A run over an empty or gutted directory cannot pass for the corpus
  // the generator wrote: 48 tables, 29 read and 19 refused.
  if tables < 40 || read < 25 || refused < 15 {
    fail(
      "only \{tables} tables were checked, \{read} read and \{refused} refused",
    )
  }
  if files < 45 || compared < 400 || vectors < 8 || mapped < 1 {
    fail(
      "only \{compared} facts over \{files} files and \{vectors} vectors were compared, \{mapped} of them mapped",
    )
  }
  if !differences.is_empty() {
    let kept : Array[String] = differences.filter(text => !text.is_empty())
    if !kept.is_empty() {
      fail(
        "\{kept.length()} tables differ from their sidecars:\n\{kept.join("\n")}",
      )
    }
  }
  println(
    "reference tables: \{tables}; read: \{read}; refused by name as their sidecars say: \{refused}; facts compared: \{compared} over \{files} files (\{mapped} tables under the name mapping); deletion vectors decoded against their predicates: \{vectors}, \{vector_positions} positions",
  )
}

///|
/// Decode every deletion vector the sidecar says a predicate built, from
/// the file the plan names or from the inline data, and compare the
/// positions with the predicate's; answers how many vectors and how many
/// positions were compared.
fn check_deleted(
  table : String,
  plan : DeltaPlan,
  sidecar : Json,
) -> (Int32, Int32) raise {
  let files = plan.files()
  let mut vectors = 0
  let mut compared = 0
  for marked in jarray(field(sidecar, "deleted")) {
    let path = jstring(field(marked, "path"))
    let wanted = listed_positions(field(marked, "positions"))
    let mut found = false
    for file in files {
      if file.path() == path {
        found = true
        match file.deletion_vector() {
          None =>
            fail(
              "\{table}: \{path}: the predicate marked rows but the plan carries no vector",
            )
          Some(vector) => {
            let bytes = if vector.storage_type() == "i" {
              vector.inline_data()
            } else {
              fixture(
                ".github/fixtures/delta/reference/\{table}/\{vector.path()}",
              )
            }
            let decoded : Array[Int32] = decode_deletion_vector(
              bytes,
              vector.offset(),
              vector.size_in_bytes(),
            ) catch {
              e =>
                fail(
                  "\{table}: \{path}: the vector does not decode: \{e.message()}",
                )
            }
            assert_eq(
              decoded,
              wanted,
              msg="\{table}: \{path}: the vector's positions",
            )
            assert_eq(
              vector.cardinality(),
              wanted.length().to_int64(),
              msg="\{table}: \{path}: the vector's cardinality",
            )
            vectors += 1
            compared += decoded.length()
          }
        }
      }
    }
    if !found {
      fail("\{table}: \{path} is marked, and is not a file of the plan")
    }
  }
  (vectors, compared)
}
