// Blackbox tests over the reference corpus. Each HDF5 file under
// `.github/fixtures/hdf5/reference/` was written by the reference writer (pandas'
// `to_hdf(format='table')` and its store's `put`), transplanted through the
// second writer h5py into another spelling of the same table, broken in
// one place by the generator's own layout reader, or is a file the codec
// refuses by name. The JSON beside each holds the cells the reference
// reader itself got from it — or, where that reader does not open the
// file, the cells the generator wrote — and, where the codec refuses, the
// variant and the exact text of its refusal; the generator beside them wrote
// both.

///|
test "every reference file answers its keys, its tables cell for cell, or its refusals to the letter, as its sidecar spells" {
  // The index lists what the generator wrote. It is read rather than a
  // count, so the test passes on any corpus the generator writes.
  let index = jarray(fixture_json(".github/fixtures/hdf5/reference/index.json"))
  // And every data file in the directory is one the index lists: a file
  // the generator did not write cannot go unchecked.
  let listed : Array[String] = index.map(entry => jstring(field(entry, "file")))
  let names : Result[ArrayView[String], Unit] = Ok(
    @fs.read_dir(".github/fixtures/hdf5/reference"),
  ) catch {
    _ => Err(())
  }
  let present = match names {
    Ok(found) => found
    Err(_) => fail("cannot list fixtures/reference")
  }
  for name in present {
    if name.has_suffix(".h5") && !listed.contains(name) {
      fail(
        ".github/fixtures/hdf5/reference/\{name} is not in the index the generator wrote",
      )
    }
  }
  let mut files = 0
  let mut compared = 0
  let mut keys_refused = 0
  let mut read_refused = 0
  let mut defaults = 0
  // Every difference, all of them: the test fails with the list, so one
  // run tells everything that differs.
  let differences : Array[String] = []
  for entry in index {
    let file = jstring(field(entry, "file"))
    let sidecar = fixture_json(".github/fixtures/hdf5/reference/\{file}.json")
    let bytes = fixture(".github/fixtures/hdf5/reference/\{file}")
    files += 1
    // The keys: answered as the sidecar lists them, or refused as it says.
    if field(sidecar, "keys") is Null {
      match (refusals_of(sidecar).get(0), keys_refusal(bytes)) {
        (Some(wanted), Some(given)) =>
          if given != rendered(wanted) {
            differences.push(
              "\{file}: the keys refuse with \{given}; the sidecar says \{rendered(wanted)}",
            )
          }
        (Some(_), None) =>
          differences.push(
            "\{file}: the keys answer where its sidecar says they refuse",
          )
        (None, _) =>
          differences.push("\{file}: its sidecar holds no refusal for the keys")
      }
      keys_refused += 1
    } else {
      let wanted = jarray(field(sidecar, "keys")).map(jstring)
      match keys_answer(bytes) {
        Some(answered) =>
          if answered != wanted {
            differences.push(
              "\{file}: the keys are \{answered.join(", ")}; the sidecar \{wanted.join(", ")}",
            )
          }
        None => {
          let text = match keys_refusal(bytes) {
            Some(given) => given
            None => "<no refusal>"
          }
          differences.push(
            "\{file}: the keys refuse with \{text}; the sidecar lists \{wanted.join(", ")}",
          )
        }
      }
    }
    // Every table: its columns and every cell.
    let tables = jarray(field(sidecar, "tables"))
    for spec in tables {
      let key = jstring(field(spec, "key"))
      match refusal(bytes, Some(key)) {
        None => {
          let (columns, rows) = read_frame(bytes, Some(key))
          compared += check_table(file, spec, columns, rows)
        }
        Some(text) =>
          differences.push(
            "\{file} \{key}: the codec refuses with \{text}; its sidecar holds a table",
          )
      }
    }
    // The default read answers the first table — the first key's — when
    // the file holds one.
    if tables.length() > 0 {
      let first = jstring(field(tables[0], "key"))
      match (refusal(bytes, None), refusal(bytes, Some(first))) {
        (None, None) =>
          if same_frame(read_frame(bytes, None), read_frame(bytes, Some(first))) {
            defaults += 1
          } else {
            differences.push(
              "\{file}: the default read differs from the read of \{first}",
            )
          }
        (Some(text), _) =>
          differences.push("\{file}: the default read refuses with \{text}")
        (None, Some(text)) =>
          differences.push("\{file}: the read of \{first} refuses with \{text}")
      }
    }
    // Every refusal: the variant and the text, to the letter — the text
    // the library renders carries the variant's own name.
    for spec in refusals_of(sidecar) {
      if has_field(spec, "call") {
        continue
      }
      let key = match field(spec, "key") {
        Null => None
        named => Some(jstring(named))
      }
      let which = match key {
        None => "the default read"
        Some(k) => "the read of \{k}"
      }
      match refusal(bytes, key) {
        None =>
          differences.push(
            "\{file}: \{which} answered a table where its sidecar says it refuses",
          )
        Some(text) =>
          if text != rendered(spec) {
            differences.push(
              "\{file}: \{which} refuses with \{text}; its sidecar says \{rendered(spec)}",
            )
          }
      }
      read_refused += 1
    }
  }
  // The differences come first, so one run tells everything that differs.
  if !differences.is_empty() {
    fail(
      "\{differences.length()} differences from the sidecars:\n\{differences.join("\n")}",
    )
  }
  // A run over an empty or gutted directory cannot pass for the corpus
  // the generator wrote, which holds 141 files and 3,332 cells.
  if files < 140 {
    fail("only \{files} files were read")
  }
  if compared < 3300 {
    fail("only \{compared} cells were compared")
  }
  if keys_refused < 19 || read_refused < 170 || defaults < 35 {
    fail(
      "only \{keys_refused} files refused their keys, \{read_refused} reads refused, \{defaults} default reads checked",
    )
  }
  println(
    "reference files: \{files}; cells compared: \{compared}; files whose keys refuse: \{keys_refused}; refusals to the letter: \{read_refused}; default reads equal to the first key's: \{defaults}",
  )
}

///|
/// The sidecar's refusals.
fn refusals_of(sidecar : Json) -> Array[Json] raise @types.DataError {
  jarray(field(sidecar, "refusals"))
}

///|
/// How the library renders a refusal for the reader — the variant's
/// name, then what the codec said — for the text a sidecar expects; the
/// codec's text must start with its own prefix.
fn rendered(spec : Json) -> String raise @types.DataError {
  let expected = jstring(field(spec, "message"))
  if !expected.has_prefix("hdf: ") {
    raise problem(
      "a sidecar's refusal does not start with \"hdf: \": \{expected}",
    )
  }
  match jstring(field(spec, "variant")) {
    "Unsupported" => "Unsupported: \{expected}"
    "ParseError" => "Parse error: \{expected}"
    "InvalidOperation" => "Invalid operation: \{expected}"
    other => raise problem("a sidecar names the variant \{other}")
  }
}
