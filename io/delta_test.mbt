// Blackbox tests of the Delta entry against the codec's corpus: every table
// read through `read_delta`, its rows compared with the rows the reference
// answered, and every refusal by variant and by text; then the entry's own
// steps — the commits it reads, the partition value it types, the data
// file it checks against the log, the deletion vector it applies.

///|
/// Where the codec's corpus lives, from the project root.
const DELTA_FIXTURES : String = ".github/fixtures/delta/reference"

///|
/// A directory and everything under it, when it is there.
fn delta_remove(path : String) -> Unit raise {
  if !@fs.path_exists(path) {
    return
  }
  for name in @fs.read_dir(path) {
    let child = "\{path}/\{name}"
    if @fs.is_dir(child) {
      delta_remove(child)
    } else {
      @fs.remove_file(child)
    }
  }
  @fs.remove_dir(path)
}

///|
/// A table's directory copied under another, file by file — into a
/// directory that starts empty, whatever an earlier run left there.
fn delta_copy(from : String, to : String) -> Unit raise {
  delta_remove(to)
  @fs.create_dir(to)
  for name in @fs.read_dir(from) {
    let source = "\{from}/\{name}"
    let target = "\{to}/\{name}"
    if @fs.is_dir(source) {
      delta_copy(source, target)
    } else {
      @fs.write_bytes_to_file(target, @fs.read_file_to_bytes(source))
    }
  }
}

///|
fn delta_problem(what : String) -> @types.DataError {
  @types.DataError::InvalidOperation("test: \{what}")
}

///|
fn delta_json(path : String) -> Json raise @types.DataError {
  let text = @fs.read_file_to_string(path) catch {
    _ => raise delta_problem("cannot read \{path}")
  }
  @json.parse(text) catch {
    _ => raise delta_problem("\{path} is not JSON")
  }
}

///|
fn delta_field(value : Json, name : String) -> Json raise @types.DataError {
  if value is Object(fields) {
    match fields.get(name) {
      Some(found) => found
      None => raise delta_problem("the JSON carries no field \"\{name}\"")
    }
  } else {
    raise delta_problem("the JSON value is not an object")
  }
}

///|
fn delta_array(value : Json) -> Array[Json] raise @types.DataError {
  if value is Array(items) {
    items
  } else {
    raise delta_problem("the JSON value is not an array")
  }
}

///|
fn delta_string(value : Json) -> String raise @types.DataError {
  if value is String(text) {
    text
  } else {
    raise delta_problem("the JSON value is not a string")
  }
}

///|
/// The error a sidecar spells: its variant and its text.
fn delta_error(want : Json) -> @types.DataError raise @types.DataError {
  let text = delta_string(delta_field(want, "message"))
  match delta_string(delta_field(want, "variant")) {
    "Unsupported" => @types.DataError::Unsupported(text)
    "ParseError" =>
      @types.DataError::ParseError(@types.ParseErrorDetail::Message(text))
    "InvalidOperation" => @types.DataError::InvalidOperation(text)
    variant =>
      raise delta_problem("a variant the test does not know: \{variant}")
  }
}

///|
/// An error's variant, as the sidecars spell it.
fn delta_variant(error : @types.DataError) -> String {
  match error {
    @types.DataError::Unsupported(_) => "Unsupported"
    @types.DataError::ParseError(_) => "ParseError"
    @types.DataError::InvalidOperation(_) => "InvalidOperation"
    @types.DataError::IoError(_) => "IoError"
    _ => "other"
  }
}

///|
/// The error a read of the table at `path` raised; one that answers fails
/// the test.
fn delta_raised(
  path : String,
  version~ : Int64 = -1L,
) -> @types.DataError raise {
  let outcome : Result[Unit, @types.DataError] = Ok(
    ignore(@io.read_delta(path, version~)),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("the read of \{path} was expected to refuse")
    Err(e) => e
  }
}

///|
/// A cell as the sidecar spells it, as a scalar of its column's dtype. A
/// date, a timestamp and a decimal come spelled under their own marker; the
/// rest are JSON's own.
fn delta_cell(
  cell : Json,
  dtype : @types.DataType,
) -> @types.Scalar raise @types.DataError {
  if cell is Object(members) {
    let marked = members.get("$date")
    if marked is Some(spelled) {
      return match @types.parse_date_days_opt(delta_string(spelled)) {
        Some(days) => @types.Scalar::Date(days)
        None => raise delta_problem("a date the test cannot read")
      }
    }
    if members.get("$timestamp") is Some(spelled) {
      // The reference spells a timestamp in UTC with its offset; the
      // library's parser reads the instant without it.
      let text = delta_string(spelled)
      let bare = if text.has_suffix("+00:00") {
        text[0:text.length() - 6].to_owned()
      } else {
        text
      }
      return match @types.parse_timestamp_micros_opt(bare) {
        Some(micros) => @types.Scalar::Timestamp(micros)
        None => raise delta_problem("a timestamp the test cannot read: \{text}")
      }
    }
    if members.get("$decimal") is Some(spelled) {
      return match @types.Dec128::parse_opt(delta_string(spelled)) {
        Some(number) => @types.Scalar::Decimal(number)
        None => raise delta_problem("a decimal the test cannot read")
      }
    }
    raise delta_problem("an object cell the test does not spell")
  }
  match (cell, dtype) {
    (Null, _) => @types.Scalar::Null
    (True, Bool) => @types.Scalar::Bool(true)
    (False, Bool) => @types.Scalar::Bool(false)
    (String(text), String) => @types.Scalar::String(text)
    (Number(number, ..), Int) => @types.Scalar::Int(number.to_int64())
    (Number(number, ..), Float) => @types.Scalar::Float(number)
    _ => raise delta_problem("a cell the test does not spell as a \{dtype}")
  }
}

///|
/// One row spelled alike from either side: its cells in the schema's
/// order, each by its `Debug` spelling, joined.
fn delta_row(cells : Array[@types.Scalar]) -> String {
  cells.map(cell => cell.to_string()).join("|")
}

///|
test "every table of the corpus reads as the reference answered it, or refuses" {
  let index = delta_json("\{DELTA_FIXTURES}/index.json")
  let mut compared = 0
  let mut refused = 0
  for entry in delta_array(index) {
    let name = delta_string(delta_field(entry, "table"))
    let sidecar = delta_json("\{DELTA_FIXTURES}/\{name}.json")
    let outcome : Result[@frame.DataFrame, @types.DataError] = Ok(
      @io.read_delta("\{DELTA_FIXTURES}/\{name}"),
    ) catch {
      e => Err(e)
    }
    if delta_string(delta_field(sidecar, "codec")) == "refuses" {
      // The codec's own refusal, raised through the entry unchanged.
      assert_eq(outcome, Err(delta_error(delta_field(sidecar, "refusal"))))
      refused += 1
      continue
    }
    let rows = delta_field(sidecar, "rows")
    if rows is Null {
      continue
    }
    // What the entry refuses itself, beyond what the codec refuses: the
    // data files are Parquet, and the Parquet reader carries neither a
    // column annotated as a narrower integer nor a nested column.
    let own : Array[(String, String)] = match name {
      "types" => [("Unsupported", "carries a dtype MoonFrame cannot map")]
      "nested" => [("ParseError", "the schema carries the nested group")]
      _ => []
    }
    if !own.is_empty() {
      let error = delta_raised("\{DELTA_FIXTURES}/\{name}")
      let variant = delta_variant(error)
      assert_true(
        own.any(wanted => {
          let (wanted_variant, fragment) = wanted
          variant == wanted_variant && error.message().contains(fragment)
        }),
      )
      refused += 1
      continue
    }
    let frame = match outcome {
      Ok(frame) => frame
      Err(error) => fail("\{name}: the entry refused: \{error}")
    }
    // The columns in the schema's order; the rows the reference answered,
    // as a multiset — the order of a table's files is no contract.
    let fields = delta_array(delta_field(sidecar, "fields"))
    let names = fields.map(field => delta_string(delta_field(field, "name")))
    assert_eq(frame.columns(), names)
    let wanted = delta_array(rows)
    assert_eq(frame.nrows(), wanted.length())
    let columns = names.map(name => frame.get_column(name).to_scalars())
    let mine : Array[String] = []
    for row in 0..<frame.nrows() {
      mine.push(delta_row(columns.map(column => column[row])))
    }
    let theirs : Array[String] = []
    for row in wanted {
      // A row comes as a text holding a JSON object; its cells are taken
      // in the schema's order and typed by its dtypes.
      let parsed = @json.parse(delta_string(row)) catch {
        _ => raise delta_problem("a row of \{name} is not JSON")
      }
      let cells : Array[@types.Scalar] = []
      for field in fields {
        let dtype = match delta_string(delta_field(field, "dtype")) {
          "Int" => @types.DataType::Int
          "String" => @types.DataType::String
          "Float" => @types.DataType::Float
          "Date" => @types.DataType::Date
          "Timestamp" => @types.DataType::Timestamp
          "Bool" => @types.DataType::Bool
          other =>
            raise delta_problem("a dtype the test does not spell: \{other}")
        }
        cells.push(
          delta_cell(
            delta_field(parsed, delta_string(delta_field(field, "name"))),
            dtype,
          ),
        )
      }
      theirs.push(delta_row(cells))
    }
    mine.sort()
    theirs.sort()
    assert_eq(mine, theirs)
    compared += 1
  }
  assert_eq(compared, 27)
  assert_eq(refused, 21)
}

///|
/// A table's copied directory with one commit file's text patched: every
/// `from` in it becomes `to`.
fn delta_patched(
  source : String,
  target : String,
  commit : String,
  from : String,
  to : String,
) -> Unit raise {
  delta_copy(source, target)
  let path = "\{target}/_delta_log/\{commit}"
  let text = @fs.read_file_to_string(path)
  assert_true(text.contains(from))
  @fs.write_string_to_file(path, delta_replace_all(text, from, to))
}

///|
/// A text with every `from` in it become `to`.
fn delta_replace_all(text : String, from : String, to : String) -> String {
  // `to` never contains `from`: every caller spells it so.
  let mut out = text
  while out.contains(from) {
    out = out.replace(old=from, new=to)
  }
  out
}

///|
test "the snapshot a version names is the commits up to it, and no later one" {
  let table = "\{DELTA_FIXTURES}/several_appends"
  assert_eq(@io.read_delta(table, version=0L).shape(), (3, 2))
  assert_eq(@io.read_delta(table, version=1L).shape(), (4, 2))
  assert_eq(@io.read_delta(table, version=2L).shape(), (6, 2))
  assert_eq(@io.read_delta(table, version=2L), @io.read_delta(table))
  // A version past the last commit is not the table's.
  assert_eq(
    delta_raised(table, version=7L),
    @types.DataError::InvalidOperation(
      "delta: the table's log holds no commit 7: its commits end at 2",
    ),
  )
}

///|
test "a table that is no table refuses: no log, an empty log, a log of other files" {
  assert_true(
    delta_raised("_build/delta_absent") is @types.DataError::IoError(_),
  )
  let bare = "_build/delta_bare"
  delta_remove(bare)
  @fs.create_dir(bare)
  @fs.create_dir("\{bare}/_delta_log")
  assert_eq(
    delta_raised(bare),
    @types.DataError::ParseError(
      @types.ParseErrorDetail::Message(
        "delta: the table's _delta_log names no commit file",
      ),
    ),
  )
  assert_eq(
    delta_raised(bare, version=3L),
    @types.DataError::InvalidOperation(
      "delta: the table's log holds no commit 3",
    ),
  )
  // A file of the log's directory that is no commit is passed over.
  @fs.write_string_to_file("\{bare}/_delta_log/_last_checkpoint", "1\n")
  assert_true(delta_raised(bare) is @types.DataError::ParseError(_))
  // A trailing separator on the path names the same table.
  assert_true(delta_raised("\{bare}/") is @types.DataError::ParseError(_))
}

///|
test "a data file answering other bytes than the log recorded refuses, naming both counts" {
  let table = "_build/delta_other_bytes"
  delta_copy("\{DELTA_FIXTURES}/one_append", table)
  let sidecar = delta_json("\{DELTA_FIXTURES}/one_append.json")
  let file = delta_array(delta_field(sidecar, "files"))[0]
  let path = delta_string(delta_field(file, "path"))
  let whole = @fs.read_file_to_bytes("\{table}/\{path}")
  let longer : Array[Byte] = []
  for b in whole {
    longer.push(b)
  }
  longer.push(0)
  @fs.write_bytes_to_file("\{table}/\{path}", Bytes::from_array(longer))
  assert_true(
    delta_raised(table) is @types.DataError::InvalidOperation(m) &&
    m.contains(
      "delta: the file \"\{path}\" holds \{longer.length()} bytes, where the log recorded \{whole.length()} at ",
    ),
  )
  // A file the log names and the table does not hold.
  @fs.remove_file("\{table}/\{path}")
  assert_true(delta_raised(table) is @types.DataError::IoError(_))
}

///|
test "a deletion vector marking other rows than the log says refuses, naming both counts" {
  // The log's count of the vector's rows is patched alone: the bitmap still
  // marks eleven.
  let source = "\{DELTA_FIXTURES}/dv_file"
  let table = "_build/delta_vector_count"
  delta_patched(
    source, table, "00000000000000000001.json", "\"cardinality\":11", "\"cardinality\":12",
  )
  let sidecar = delta_json("\{DELTA_FIXTURES}/dv_file.json")
  let file = delta_array(delta_field(sidecar, "files"))[0]
  let path = delta_string(delta_field(file, "path"))
  assert_eq(
    delta_raised(table),
    @types.DataError::InvalidOperation(
      "delta: the deletion vector of the file \"\{path}\" marks 11 rows, where the log says 12",
    ),
  )
  // The vector's own file, not there.
  let missing = "_build/delta_vector_missing"
  delta_copy(source, missing)
  let vector = delta_field(file, "deletion_vector")
  @fs.remove_file("\{missing}/\{delta_string(delta_field(vector, "path"))}")
  assert_true(delta_raised(missing) is @types.DataError::IoError(_))
}

///|
/// A copy of the date-partitioned table whose partition column is typed
/// `kind`, every partition value spelled `spelled`.
fn delta_partition_typed(
  source : String,
  table : String,
  kind : String,
  spelled : String,
) -> Unit raise {
  delta_copy(source, table)
  let path = "\{table}/_delta_log/00000000000000000000.json"
  let mut typed = @fs.read_file_to_string(path)
  // The table's own type needs no patch, and a patch to itself would
  // never end.
  if kind != "date" {
    typed = delta_replace_all(
      typed,
      "\\\"type\\\":\\\"date\\\"",
      "\\\"type\\\":\\\"\{kind}\\\"",
    )
  }
  for date in ["0001-01-01", "1999-12-31", "2024-01-02", "9999-12-31"] {
    typed = delta_replace_all(
      typed,
      "\"day\":\"\{date}\"",
      "\"day\":\"\{spelled}\"",
    )
  }
  @fs.write_string_to_file(path, typed)
}

///|
test "a partition value is typed by its column's dtype, and a spelling of another kind refuses" {
  let source = "\{DELTA_FIXTURES}/partitioned_date"
  let commit = "00000000000000000000.json"
  // The table of a case sits under a directory of its own, named for the
  // case: a value's spelling is not a file name everywhere.
  for
    (named, kind, spelled, wanted) in [
      ("long", "long", "5", @types.Scalar::Int(5L)),
      ("double", "double", "1.5", @types.Scalar::Float(1.5)),
      ("boolean_true", "boolean", "true", @types.Scalar::Bool(true)),
      ("boolean_false", "boolean", "false", @types.Scalar::Bool(false)),
      (
        "timestamp",
        "timestamp",
        "2024-01-02T03:04:05",
        @types.Scalar::Timestamp(1704164645000000L),
      ),
      (
        "decimal",
        "decimal(10,2)",
        "12.50",
        @types.Scalar::Decimal(@types.Dec128::parse_opt("12.5").unwrap()),
      ),
    ] {
    let table = "_build/delta_partition_\{named}"
    delta_partition_typed(source, table, kind, spelled)
    let day = @io.read_delta(table).get_column("day")
    assert_eq(day.dtype(), wanted.dtype())
    assert_eq(day.to_scalars()[0], wanted)
  }
  // A spelling the dtype takes no reading of, for each dtype left.
  for
    (named, kind, spelled, dtype) in [
      ("float", "double", "one and a half", "Float"),
      ("boolean", "boolean", "yes", "Bool"),
      ("date", "date", "yesterday", "Date"),
      ("timestamp", "timestamp", "noon", "Timestamp"),
      ("decimal", "decimal(10,2)", "twelve", "Decimal"),
    ] {
    let table = "_build/delta_partition_refused_\{named}"
    delta_partition_typed(source, table, kind, spelled)
    assert_eq(
      delta_raised(table),
      @types.DataError::ParseError(
        @types.ParseErrorDetail::Message(
          "delta: the partition value \"\{spelled}\" of the column \"day\" is not a \{dtype}",
        ),
      ),
    )
  }
  // A spelling of another kind.
  let table = "_build/delta_partition_not_a_long"
  delta_patched(
    source, table, commit, "\\\"type\\\":\\\"date\\\"", "\\\"type\\\":\\\"long\\\"",
  )
  assert_eq(
    delta_raised(table),
    @types.DataError::ParseError(
      @types.ParseErrorDetail::Message(
        "delta: the partition value \"0001-01-01\" of the column \"day\" is not a Int",
      ),
    ),
  )
  // A column of a type a partition value is not typed from.
  let nested = "_build/delta_partition_list"
  delta_patched(
    source, nested, commit, "\\\"type\\\":\\\"date\\\"", "\\\"type\\\":{\\\"type\\\":\\\"array\\\",\\\"elementType\\\":\\\"integer\\\"}",
  )
  assert_eq(
    delta_raised(nested),
    @types.DataError::Unsupported(
      "delta: the partition column \"day\" is a List(Int), which a partition value here is not typed from",
    ),
  )
}

///|
test "a column a file spells in another dtype than the table's current schema is cast to it" {
  // The log's schema says a double; the data file still spells a long.
  let table = "_build/delta_cast_column"
  delta_patched(
    "\{DELTA_FIXTURES}/one_append",
    table,
    "00000000000000000000.json",
    "\\\"type\\\":\\\"long\\\"",
    "\\\"type\\\":\\\"double\\\"",
  )
  let id = @io.read_delta(table).get_column("id")
  assert_eq(id.dtype(), @types.DataType::Float)
  let wanted = [
    @types.Scalar::Float(1.0),
    @types.Scalar::Float(2.0),
    @types.Scalar::Float(3.0),
  ]
  for i, cell in wanted {
    assert_eq(id.to_scalars()[i], cell)
  }
}

///|
test "a path of separators only names the table at the filesystem's root, which is no table" {
  assert_true(delta_raised("/") is @types.DataError::IoError(_))
  assert_true(delta_raised("///") is @types.DataError::IoError(_))
}

///|
test "a file of the log that is no commit is passed over, a letter among its digits included" {
  let source = "\{DELTA_FIXTURES}/one_append"
  let table = "_build/delta_log_lettered"
  delta_copy(source, table)
  @fs.write_string_to_file(
    "\{table}/_delta_log/0000000000000000000x.json",
    "not a commit",
  )
  assert_eq(@io.read_delta(table), @io.read_delta(source))
}

///|
test "a deletion vector the log stores under an absolute path refuses, as a file outside the table" {
  let table = "_build/delta_vector_absolute"
  delta_patched(
    "\{DELTA_FIXTURES}/dv_file",
    table,
    "00000000000000000001.json",
    "\"storageType\":\"u\"",
    "\"storageType\":\"p\"",
  )
  let message = match delta_raised(table) {
    @types.DataError::Unsupported(message) => message
    other =>
      fail(
        "the read raised \{delta_variant(other)}, where Unsupported was expected",
      )
  }
  assert_true(
    message.contains("a deletion vector lies under the absolute path"),
  )
  assert_true(message.contains("this reader reads table-relative paths only"))
}
