// The Delta Lake table interchange: a table's snapshot read into a frame,
// and nothing written. The JSON commit files under `_delta_log` are
// replayed once into the snapshot's plan by the codec in `internal/delta`;
// every data file is a Parquet file, read by the Parquet codec, a column
// taken by the name the file spells it under and answered under the
// table's current schema; a partition column, which the data files do not
// hold, reads from the file's path record; and a deletion vector's rows
// are dropped.

///|
/// A path's file under the table's directory.
fn delta_joined(root : String, relative : String) -> String {
  "\{root}/\{relative}"
}

///|
/// A file's bytes, an unreadable file being the I/O error it is.
fn delta_bytes(path : String) -> Bytes raise @types.DataError {
  @fs.read_file_to_bytes(path) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
}

///|
/// The table's directory as the caller named it, without a separator at
/// its end.
fn delta_root(path : String) -> String {
  let trimmed = path.trim_end(chars="/\\")
  if trimmed.is_empty() {
    path
  } else {
    trimmed.to_owned()
  }
}

///|
/// Read a Delta Lake table's snapshot into a frame: the latest version's,
/// or the one `version` names — every data file the snapshot holds, in the
/// order the log added them, under the table's current schema. The table
/// is the directory `path` names; its log is the JSON commit files under
/// `_delta_log`, read from version 0 on.
///
/// Each column takes the data files' column of its own name — by the
/// field id a name mapping gives it, where the files name one, and else by
/// the name the files spell it under — cast to the column's dtype where a
/// file spelled it another; a column a file does not hold, one
/// added after the file was written, reads null. A partition column, which
/// the data files do not carry, reads from each file's path record, typed
/// by the column's dtype; the one spelling of a missing partition value,
/// `__HIVE_DEFAULT_PARTITION__`, reads null. A file's deletion vector
/// removes the rows it marks. A snapshot that holds no data file reads as
/// the empty frame of the columns.
///
/// Raises `IoError` for a file that cannot be read; `ParseError` for a
/// malformed commit or deletion vector, raised by the log reading as it
/// reads; `Unsupported` for what the format allows and this reader does
/// not carry — a reader feature, a column type, a log that starts after
/// version 0 (behind a checkpoint, which is not read); `InvalidOperation`
/// for a `version` the log holds no commit of, and for a data file or a
/// deletion vector that answers other than the log recorded for it. The
/// data files are Parquet: what that reader refuses — a nested column, a
/// 4-byte float column — refuses here too.
pub fn read_delta(
  path : String,
  version~ : Int64 = -1L,
) -> @frame.DataFrame raise @types.DataError {
  let root = delta_root(path)
  let plan = @delta.read_delta_log(delta_commits(root, version))
  let asked = version
  if asked >= 0L && plan.version() != asked {
    raise @types.DataError::InvalidOperation(
      "delta: the table's log holds no commit \{asked}: its commits end at \{plan.version()}",
    )
  }
  let fields = plan.fields()
  let schema = @types.Schema::Schema(fields)
  let files = plan.files()
  // A snapshot that holds no data file reads as the empty frame of the
  // columns.
  if files.is_empty() {
    return @frame.DataFrame::empty(schema)
  }
  let frames : Array[@frame.DataFrame] = []
  for file in files {
    frames.push(delta_file_frame(root, file, plan, fields))
  }
  let mut out = frames[0]
  for frame in frames[1:] {
    out = out.vstack(frame)
  }
  out
}

///|
/// The table's commit files, in version order: the files `_delta_log`
/// names with twenty digits and `.json`, each as the number its name
/// spells and its bytes. `version` at or past 0 keeps the commits up to
/// that version and no later one.
fn delta_commits(
  root : String,
  version : Int64,
) -> Array[@delta.DeltaCommit] raise @types.DataError {
  let dir = delta_joined(root, "_delta_log")
  let names = @fs.read_dir(dir) catch {
    @fs.IOError(msg) => raise @types.DataError::IoError(msg)
  }
  let numbered : Array[(Int64, String)] = []
  for name in names {
    let number = delta_commit_number(name)
    if number >= 0L && (version < 0L || number <= version) {
      numbered.push((number, name))
    }
  }
  if numbered.is_empty() {
    if version >= 0L {
      raise @types.DataError::InvalidOperation(
        "delta: the table's log holds no commit \{version}",
      )
    }
    raise @types.DataError::ParseError(
      @types.ParseErrorDetail::Message(
        "delta: the table's _delta_log names no commit file",
      ),
    )
  }
  numbered.sort_by((one, other) => one.0.compare(other.0))
  let commits : Array[@delta.DeltaCommit] = []
  for (number, name) in numbered {
    commits.push(
      @delta.DeltaCommit::DeltaCommit(
        number,
        delta_bytes(delta_joined(dir, name)),
      ),
    )
  }
  commits
}

///|
/// The version a commit file's name spells — twenty digits and `.json`,
/// as `00000000000000000000.json` — or `-1` for a file of another name.
fn delta_commit_number(name : String) -> Int64 {
  if name.length() != 25 || !name.has_suffix(".json") {
    return -1L
  }
  let mut number = 0L
  for i in 0..<20 {
    let code = name[i]
    if !(code >= 48 && code <= 57) {
      return -1L
    }
    number = number * 10L + (code - 48).to_int64()
  }
  number
}

///|
/// One data file as the table's columns, in the schema's order, without
/// the rows its deletion vector marks. A column the file holds — by the
/// field id the name mapping gives it, where the file names one, and else
/// by the name the file spells it, which the mapping changes — is cast to
/// the column's dtype when the file spelled it another; a partition column
/// reads from the file's path record; a column the file does not hold, one
/// added after the file was written, reads null. The file must hold the
/// bytes the log recorded for it.
fn delta_file_frame(
  root : String,
  file : @delta.DeltaFile,
  plan : @delta.DeltaPlan,
  fields : Array[@types.Field],
) -> @frame.DataFrame raise @types.DataError {
  let path = delta_joined(root, file.path())
  let bytes = delta_bytes(path)
  if bytes.length().to_int64() != file.size_bytes() {
    let recorded = @types.Scalar::Timestamp(file.modification_time_ms() * 1000L)
    raise @types.DataError::InvalidOperation(
      "delta: the file \"\{file.path()}\" holds \{bytes.length()} bytes, where the log recorded \{file.size_bytes()} at \{recorded.to_string()}",
    )
  }
  let (columns, rows) = @parquet.read_parquet_frame(bytes, None)
  let read = @frame.DataFrame::from_parts(columns.map(column => column.1), rows)
  let spelled_names = read.schema().field_names()
  let partition = plan.partition_columns()
  let file_ids = @parquet.parquet_field_ids(bytes)
  let ids = plan.field_ids()
  let out : Array[@series.Series] = []
  for i, field in fields {
    let name = field.name()
    let dtype = field.dtype()
    if partition.contains(name) {
      out.push(delta_partition_column(file, field, rows))
      continue
    }
    let physical = plan.physical_name(name)
    let held = match delta_file_column(file_ids, ids[i]) {
      Some(spelled) => Some(spelled)
      None =>
        // A file naming no id for the column spells it by its name.
        if spelled_names.contains(physical) {
          Some(physical)
        } else {
          None
        }
    }
    let series = match held {
      Some(spelled) => read.get_column(spelled)
      None =>
        @series.Series::from_scalars(
          name,
          Array::make(rows, @types.Scalar::Null),
          dtype~,
        )
    }
    out.push(
      (if series.dtype() != dtype { series.cast(dtype) } else { series }).rename(
        name,
      ),
    )
  }
  delta_without_vector(root, @frame.DataFrame::from_parts(out, rows), file)
}

///|
/// The file's column naming the column's field id, where the file names
/// one: under the name mapping the data files name their columns by it,
/// whatever names they carry.
fn delta_file_column(file_ids : Array[(String, Int64)], id : Int64) -> String? {
  if id < 0L {
    return None
  }
  let mut found : String? = None
  for (name, file_id) in file_ids {
    if file_id == id {
      found = Some(name)
    }
  }
  found
}

///|
/// A partition column over a file's rows: the value the file's path
/// record spells under the column's name, typed by the column's dtype.
/// The one spelling of a missing value, `__HIVE_DEFAULT_PARTITION__`,
/// reads null.
fn delta_partition_column(
  file : @delta.DeltaFile,
  field : @types.Field,
  rows : Int32,
) -> @series.Series raise @types.DataError {
  let name = field.name()
  let mut value : @types.Scalar = @types.Scalar::Null
  for (column, spelled) in file.partition_values() {
    if column == name && spelled != "__HIVE_DEFAULT_PARTITION__" {
      value = delta_partition_value(spelled, field)
    }
  }
  @series.Series::from_scalars(
    name,
    Array::make(rows, value),
    dtype=field.dtype(),
  )
}

///|
/// A partition value as the log spells it — a string whatever the
/// column's dtype — typed by that dtype. A spelling the dtype takes no
/// reading of refuses, naming the column and the value.
fn delta_partition_value(
  spelled : String,
  field : @types.Field,
) -> @types.Scalar raise @types.DataError {
  match field.dtype() {
    String => @types.Scalar::String(spelled)
    Int =>
      match @text.parse_decimal_int_opt(spelled) {
        Some(number) => @types.Scalar::Int(number)
        None => delta_partition_refusal(spelled, field)
      }
    Float =>
      match parse_float_opt(spelled, false) {
        Some(number) => @types.Scalar::Float(number)
        None => delta_partition_refusal(spelled, field)
      }
    Bool =>
      match spelled {
        "true" => @types.Scalar::Bool(true)
        "false" => @types.Scalar::Bool(false)
        _ => delta_partition_refusal(spelled, field)
      }
    Date =>
      match @types.parse_date_days_opt(spelled) {
        Some(days) => @types.Scalar::Date(days)
        None => delta_partition_refusal(spelled, field)
      }
    Timestamp =>
      match @types.parse_timestamp_micros_opt(spelled) {
        Some(micros) => @types.Scalar::Timestamp(micros)
        None => delta_partition_refusal(spelled, field)
      }
    Decimal =>
      match @types.Dec128::parse_opt(spelled) {
        Some(number) => @types.Scalar::Decimal(number)
        None => delta_partition_refusal(spelled, field)
      }
    _ =>
      raise @types.DataError::Unsupported(
        "delta: the partition column \"\{field.name()}\" is a \{field.dtype()}, which a partition value here is not typed from",
      )
  }
}

///|
/// The refusal of a partition value the column's dtype takes no reading
/// of, naming the column and the value.
fn delta_partition_refusal(
  spelled : String,
  field : @types.Field,
) -> @types.Scalar raise @types.DataError {
  raise @types.DataError::ParseError(
    @types.ParseErrorDetail::Message(
      "delta: the partition value \"\{spelled}\" of the column \"\{field.name()}\" is not a \{field.dtype()}",
    ),
  )
}

///|
/// The file's rows without the ones its deletion vector marks. The vector
/// lies in a file of the table, or inline in the log, and marks as many
/// rows as the log says it does.
fn delta_without_vector(
  root : String,
  frame : @frame.DataFrame,
  file : @delta.DeltaFile,
) -> @frame.DataFrame raise @types.DataError {
  let vector = match file.deletion_vector() {
    None => return frame
    Some(vector) => vector
  }
  // The log reading answers a vector stored in the table or inline, and
  // refuses every other storage by name.
  let bytes = if vector.storage_type() == "u" {
    delta_bytes(delta_joined(root, vector.path()))
  } else {
    vector.inline_data()
  }
  let marked = @delta.decode_deletion_vector(
    bytes,
    vector.offset(),
    vector.size_in_bytes(),
  )
  if marked.length().to_int64() != vector.cardinality() {
    raise @types.DataError::InvalidOperation(
      "delta: the deletion vector of the file \"\{file.path()}\" marks \{marked.length()} rows, where the log says \{vector.cardinality()}",
    )
  }
  let kept : Array[Int32] = []
  for row in 0..<frame.nrows() {
    if !marked.contains(row) {
      kept.push(row)
    }
  }
  frame.gather(kept)
}
