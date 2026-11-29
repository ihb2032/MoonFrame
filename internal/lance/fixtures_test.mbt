// Blackbox tests over the reference datasets. Each directory under
// `.github/fixtures/lance/reference/` was written by the reference writer,
// derived from one it wrote, or patched to spell a shape no writer spells;
// the JSON beside it holds what the reference reader got from it — the
// columns, their Arrow types and every cell — and, where the codec refuses
// the dataset, the exact variant and text of its refusal; the generator
// beside the corpus wrote both.

///|
test "every reference dataset reads as its sidecar spells it, or is refused as its sidecar says" {
  let index = fixture_json(".github/fixtures/lance/reference/index.json")
  let entries = jarray(field(index, "datasets"))
  let listed : Array[String] = entries.map(entry => {
    jstring(field(entry, "name"))
  })
  let present = @fs.read_dir(".github/fixtures/lance/reference")
  for name in present {
    if name.has_suffix(".json") {
      let stem = name[:name.length() - 5].to_owned()
      if stem != "index" && !listed.contains(stem) {
        fail(
          ".github/fixtures/lance/reference/\{name} is not in the index the generator wrote",
        )
      }
    } else if !listed.contains(name) {
      fail(
        ".github/fixtures/lance/reference/\{name} is not in the index the generator wrote",
      )
    }
  }
  let mut datasets = 0
  let mut read = 0
  let mut refused = 0
  let mut compared = 0
  for name in listed {
    println("dataset \{name}")
    let cells = check_dataset(name)
    let sidecar = fixture_json(".github/fixtures/lance/reference/\{name}.json")
    datasets += 1
    if jstring(field(sidecar, "codec")) == "reads" {
      read += 1
      compared += cells
    } else {
      refused += 1
    }
  }
  println(
    "reference datasets: \{datasets}; read: \{read}; refused as their sidecars say: \{refused}; cells compared: \{compared}",
  )
  if datasets != listed.length() {
    fail("the index spells \{datasets} datasets of \{listed.length()}")
  }
  @test.assert_eq(compared > 0, true)
}

///|
test "every dataset a sidecar says the codec refuses answers exactly one refusal" {
  // The check is `check_dataset`'s; this counts the two kinds apart, so a
  // refusal that turned into a read is reported once, by name.
  let index = fixture_json(".github/fixtures/lance/reference/index.json")
  let entries = jarray(field(index, "datasets"))
  let refused = entries.filter(entry => {
    jstring(
      field(
        fixture_json(
          ".github/fixtures/lance/reference/\{jstring(field(entry, "name"))}.json",
        ),
        "codec",
      ),
    ) ==
    "refuses"
  })
  let mut checked = 0
  for entry in refused {
    let name = jstring(field(entry, "name"))
    let sidecar = fixture_json(".github/fixtures/lance/reference/\{name}.json")
    let files = dataset_files(".github/fixtures/lance/reference/\{name}")
    let outcome : Result[
      (Array[(String, @series.Series)], Int32),
      @types.DataError,
    ] = Ok(@lance.lance_read_frame(files)) catch { e => Err(e) }
    let wanted = jstring(field(sidecar, "variant"))
    let expected = rendered(wanted, jstring(field(sidecar, "message")))
    match outcome {
      Ok(_) => fail("\{name}: read, where its sidecar says it is refused")
      Err(error) =>
        if variant(error) != wanted || error.message() != expected {
          fail(
            "\{name}: \{error.message()}, where its sidecar says \{expected}",
          )
        }
    }
    checked += 1
  }
  println("refusals asserted by variant and text: \{checked}")
}
