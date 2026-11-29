// The test support, for the blackbox tests: a fixture read from under
// `.github/fixtures/delta/`, JSON values read by their kind, a refusal rendered the way
// the library renders it for a reader, a plan compared with what its
// sidecar spells for it, and the bytes a hex text spells. the generator beside them
// wrote every sidecar; nothing here derives an expectation from the codec.
// Every helper fails the test it belongs to when a fixture is missing or
// of another shape than spelled.

///|
/// A fixture file, which must be there: a missing fixture fails the test
/// it belongs to rather than skipping it.
fn fixture(path : String) -> Bytes raise {
  @fs.read_file_to_bytes(path) catch {
    _ => fail("cannot read the fixture \{path}")
  }
}

///|
/// A fixture file parsed as JSON.
fn fixture_json(path : String) -> Json raise {
  let text = @fs.read_file_to_string(path) catch {
    _ => fail("cannot read the fixture \{path} as text")
  }
  @json.parse(text) catch {
    _ => fail("the fixture \{path} is not JSON")
  }
}

///|
/// Whether a JSON object carries a member.
fn has_member(value : Json, name : String) -> Bool {
  if value is Object(members) {
    members.contains(name)
  } else {
    false
  }
}

///|
/// A JSON object's member, which must be there.
fn field(value : Json, name : String) -> Json raise {
  if value is Object(members) {
    match members.get(name) {
      Some(found) => found
      None => fail("the JSON carries no member \"\{name}\"")
    }
  } else {
    fail("the JSON value is not an object")
  }
}

///|
/// A JSON value that must be an array.
fn jarray(value : Json) -> Array[Json] raise {
  if value is Array(items) {
    items
  } else {
    fail("the JSON value is not an array")
  }
}

///|
/// A JSON value that must be a string.
fn jstring(value : Json) -> String raise {
  if value is String(text) {
    text
  } else {
    fail("the JSON value is not a string")
  }
}

///|
/// A JSON value that must be a whole number that fits a 64-bit integer.
fn jint(value : Json) -> Int64 raise {
  if value is Number(number, ..) {
    if number == number.trunc() &&
      number >= -9223372036854775808.0 &&
      number < 9223372036854775808.0 {
      number.to_int64()
    } else {
      fail("the JSON number is not a whole number")
    }
  } else {
    fail("the JSON value is not a number")
  }
}

///|
/// A JSON value that must be a boolean.
fn jbool(value : Json) -> Bool raise {
  if value is True {
    true
  } else if value is False {
    false
  } else {
    fail("the JSON value is not a boolean")
  }
}

///|
/// The names in a JSON array of strings.
fn jstrings(value : Json) -> Array[String] raise {
  let names : Array[String] = []
  for item in jarray(value) {
    names.push(jstring(item))
  }
  names
}

// ── refusals ─────────────────────────────────────────────────────────────

///|
/// The variant an error carries, by name.
fn variant(error : @types.DataError) -> String {
  match error {
    ColumnNotFound(_) => "ColumnNotFound"
    DuplicateColumn(_) => "DuplicateColumn"
    TypeMismatch(_) => "TypeMismatch"
    LengthMismatch(_, _) => "LengthMismatch"
    IndexOutOfBounds(_) => "IndexOutOfBounds"
    ParseError(_) => "ParseError"
    InvalidOperation(_) => "InvalidOperation"
    IoError(_) => "IoError"
    Unsupported(_) => "Unsupported"
    NullInNonNullable(_) => "NullInNonNullable"
  }
}

///|
/// The text the library renders for a reader when the codec refuses with
/// `variant` and `message`: the variant's name, a colon, and the codec's
/// words.
fn rendered(variant : String, message : String) -> String {
  match variant {
    "ParseError" => "Parse error: \{message}"
    "Unsupported" => "Unsupported: \{message}"
    other => "a variant no sidecar names: \{other}"
  }
}

///|
/// Why the codec's refusal of `commits` differs from the variant and the
/// text spelled: the empty string when it does not. A read is a
/// difference: the sidecar says the codec refuses.
fn refusal_differences(
  label : String,
  commits : Array[DeltaCommit],
  want_variant : String,
  want_message : String,
) -> String {
  let read : Result[DeltaPlan, @types.DataError] = Ok(read_delta_log(commits)) catch {
    e => Err(e)
  }
  match read {
    Ok(plan) =>
      " \{label}: the codec reads it (version \{plan.version()}, \{plan.files().length()} files); its sidecar says it refuses with \{rendered(want_variant, want_message)}"
    Err(error) =>
      if variant(error) != want_variant ||
        error.message() != rendered(want_variant, want_message) {
        " \{label}: the codec refuses with \{error.message()}; its sidecar says \{rendered(want_variant, want_message)}"
      } else if !want_message.has_prefix("delta: ") {
        " \{label}: the refusal does not start with \"delta: \": \{want_message}"
      } else {
        ""
      }
  }
}

// ── plans against sidecars ───────────────────────────────────────────────

///|
/// The value of a hexadecimal digit, or `None` for any other code unit.
fn hex_digit(unit : UInt16) -> Int32? {
  let c = unit.to_int()
  if c >= '0'.to_int() && c <= '9'.to_int() {
    Some(c - '0'.to_int())
  } else if c >= 'a'.to_int() && c <= 'f'.to_int() {
    Some(c - 'a'.to_int() + 10)
  } else if c >= 'A'.to_int() && c <= 'F'.to_int() {
    Some(c - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
/// The bytes a hex text spells.
fn hex_bytes(text : String) -> Bytes raise {
  let units = text.code_units()
  if units.length() % 2 != 0 {
    fail("a hex text of odd length")
  }
  let out : Array[Byte] = []
  let mut i = 0
  while i < units.length() {
    match (hex_digit(units[i]), hex_digit(units[i + 1])) {
      (Some(high), Some(low)) => out.push((high * 16 + low).to_byte())
      _ => fail("a hex text with a character that is no digit")
    }
    i = i + 2
  }
  Bytes::from_array(out)
}

///|
/// The text spelling `bytes` in hex, lower-case.
fn hex_text(bytes : Bytes) -> String {
  let out = StringBuilder()
  for i = 0; i < bytes.length(); i = i + 1 {
    out.write_string(bytes[i].to_hex())
  }
  out.to_string()
}

///|
/// Compare the plan with what its sidecar spells for it — the fields, the
/// partition columns, the physical names, the files with their partition
/// values and their deletion vectors — and answer how many facts were
/// compared. The sidecar's `plan` is the shape every sidecar of a table
/// read and every log case read carries.
fn check_plan(label : String, plan : DeltaPlan, expected : Json) -> Int32 raise {
  let mut compared = 0
  let fields = plan.fields()
  let wanted = jarray(field(expected, "fields"))
  assert_eq(fields.length(), wanted.length(), msg="\{label}: fields")
  for i, want in wanted {
    assert_eq(
      fields[i].name(),
      jstring(field(want, "name")),
      msg="\{label}: field \{i} name",
    )
    assert_eq(
      fields[i].dtype().to_string(),
      jstring(field(want, "dtype")),
      msg="\{label}: field \{fields[i].name()} dtype",
    )
    assert_eq(
      fields[i].nullable(),
      jbool(field(want, "nullable")),
      msg="\{label}: field \{fields[i].name()} nullable",
    )
    compared += 3
  }
  let columns = plan.partition_columns()
  let wanted_columns = jstrings(field(expected, "partition_columns"))
  assert_eq(columns, wanted_columns, msg="\{label}: partition columns")
  compared += columns.length()
  let names = jarray(field(expected, "physical_names"))
  let mapped = !names.is_empty()
  for pair in names {
    let logical = jstring(jarray(pair)[0])
    let physical = jstring(jarray(pair)[1])
    assert_eq(
      plan.physical_name(logical),
      physical,
      msg="\{label}: the physical name of \{logical}",
    )
    compared += 1
  }
  for field in fields {
    if mapped {
      // every column is spelled a physical name
      let mut spelled_name = false
      for pair in names {
        if jstring(jarray(pair)[0]) == field.name() {
          spelled_name = true
        }
      }
      if !spelled_name {
        fail("\{label}: no physical name is spelled for \{field.name()}")
      }
    }
    if !mapped {
      assert_eq(
        plan.physical_name(field.name()),
        field.name(),
        msg="\{label}: with no mapping a column is its own physical name",
      )
      compared += 1
    }
  }
  if mapped {
    assert_eq(
      plan.physical_name("a column the table does not hold"),
      "",
      msg="\{label}: an unknown column has no physical name",
    )
    compared += 1
  }
  let files = plan.files()
  let wanted_files = jarray(field(expected, "files"))
  assert_eq(files.length(), wanted_files.length(), msg="\{label}: files")
  for i, want in wanted_files {
    let tag = "\{label}: file \{i}"
    let file = files[i]
    assert_eq(file.path(), jstring(field(want, "path")), msg="\{tag} path")
    assert_eq(file.size_bytes(), jint(field(want, "size")), msg="\{tag} size")
    assert_eq(
      file.modification_time_ms(),
      jint(field(want, "modification_time")),
      msg="\{tag} modification time",
    )
    compared += 3
    let values = file.partition_values()
    let wanted_values = jarray(field(want, "partition_values"))
    assert_eq(
      values.length(),
      wanted_values.length(),
      msg="\{tag} partition values",
    )
    for k, pair in wanted_values {
      let wanted_pair = jarray(pair)
      assert_eq(
        values[k].0,
        jstring(wanted_pair[0]),
        msg="\{tag} partition \{k}",
      )
      assert_eq(
        values[k].1,
        jstring(wanted_pair[1]),
        msg="\{tag} partition \{k}",
      )
      compared += 2
    }
    compared += check_vector(tag, file, want)
  }
  compared
}

///|
/// Compare a file's deletion vector with its sidecar's, and answer how
/// many facts were compared.
fn check_vector(tag : String, file : DeltaFile, want : Json) -> Int32 raise {
  let wanted = field(want, "deletion_vector")
  match (file.deletion_vector(), wanted) {
    (None, Null) => 0
    (Some(_), Null) =>
      fail(
        "\{tag}: the plan gives the file a deletion vector; its sidecar gives it none",
      )
    (None, _) =>
      fail(
        "\{tag}: the sidecar gives the file a deletion vector; the plan gives it none",
      )
    (Some(vector), _) => {
      assert_eq(
        vector.storage_type(),
        jstring(field(wanted, "storage_type")),
        msg="\{tag} vector storage type",
      )
      assert_eq(
        vector.path(),
        jstring(field(wanted, "path")),
        msg="\{tag} vector path",
      )
      assert_eq(
        vector.offset(),
        jint(field(wanted, "offset")),
        msg="\{tag} vector offset",
      )
      assert_eq(
        vector.size_in_bytes(),
        jint(field(wanted, "size_in_bytes")),
        msg="\{tag} vector size",
      )
      assert_eq(
        vector.cardinality(),
        jint(field(wanted, "cardinality")),
        msg="\{tag} vector cardinality",
      )
      if has_member(wanted, "inline_hex") {
        assert_eq(
          hex_text(vector.inline_data()),
          jstring(field(wanted, "inline_hex")),
          msg="\{tag} vector inline data",
        )
        7
      } else {
        6
      }
    }
  }
}

///|
/// The positions a sidecar spells as inclusive `[first, last]` ranges.
fn ranges(value : Json) -> Array[Int32] raise {
  let out : Array[Int32] = []
  for pair in jarray(value) {
    let bounds = jarray(pair)
    let first = jint(bounds[0]).to_int()
    let last = jint(bounds[1]).to_int()
    // It stops on the last position rather than counting past it: the
    // last position a vector marks is the largest a 32-bit integer holds.
    let mut position = first
    let mut running = first <= last
    while running {
      out.push(position)
      if position == last {
        running = false
      } else {
        position = position + 1
      }
    }
  }
  out
}

///|
/// The positions a sidecar spells as a list.
fn listed_positions(value : Json) -> Array[Int32] raise {
  let out : Array[Int32] = []
  for item in jarray(value) {
    out.push(jint(item).to_int())
  }
  out
}

///|
/// Whether `positions` ascends strictly — what any bitmap's positions do.
fn ascending(positions : Array[Int32]) -> Bool {
  let mut previous = -2147483648
  for position in positions {
    if position <= previous {
      return false
    }
    previous = position
  }
  true
}
