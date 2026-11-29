// The actions a commit names. Four shape the snapshot — `metaData`, the
// protocol, `add` and `remove` — and are kept; four more the snapshot does
// not need — `commitInfo`, `txn`, `cdc` and `domainMetadata` — and are read
// past once their shape is checked; any other name is passed over without
// being looked at, since a reader may assume an action it does not know is
// never needed to read the table. The one exception is `addFiles`, which is
// refused by name: it stands for files no commit has added.

///|
/// The metaData action as read: the table's columns and their field ids,
/// the partition columns and — under the name mapping — each top-level
/// column's physical name, and the way back from a physical name to its
/// column.
priv struct Meta {
  fields : Array[@types.Field]
  field_ids : Array[Int64]
  partition_columns : Array[String]
  physical_names : Map[String, String]
  logical_names : Map[String, String]
  mapped : Bool
}

///|
/// What a null partition value answers as: the name the format gives a null
/// partition's directory. A present value that spells the same text is
/// written with its first `_` as `%5F` by the partitioned sink.
pub const NULL_PARTITION : String = "__HIVE_DEFAULT_PARTITION__"

///|
/// The table property that names the column mapping's mode.
const MAPPING_MODE : String = "delta.columnMapping.mode"

///|
/// The name mapping's modes this reader reads: none at all, or by the
/// physical names the schema declares.
const MAPPING_NONE : String = "none"

///|
const MAPPING_BY_NAME : String = "name"

///|
/// The format the data files are written in, the one this reader's caller
/// reads.
const DATA_PROVIDER : String = "parquet"

///|
/// `true` for an action whose value is an object of a shape this reader
/// checks. Any other name is passed over without being looked at.
fn shaped(name : String) -> Bool {
  match name {
    "metaData"
    | "protocol"
    | "add"
    | "remove"
    | "cdc"
    | "txn"
    | "setTransaction"
    | "domainMetadata"
    | "commitInfo" => true
    _ => false
  }
}

///|
/// The action that stands for files no commit has added.
const UNBACKFILLED_ADDS : String = "addFiles"

///|
/// `true` when a column of `fields` is named `name`.
fn has_field(fields : Array[@types.Field], name : String) -> Bool {
  for field in fields {
    if field.name() == name {
      return true
    }
  }
  false
}

///|
/// Whether the table maps column names to physical ones, read from its
/// configuration's `delta.columnMapping.mode`: absent or `none` maps
/// nothing, `name` maps by the physical names the schema declares. The
/// property is honoured wherever it is set, since a table that sets it
/// wrote its files under the mapping.
///
/// Raises `DataError::Unsupported` for the `id` mode — the data files are
/// then named at random and only field identifiers map them back, which the
/// plan does not carry — and for a mode this reader has never heard of.
fn name_mapping(
  place : Where,
  configuration : Array[(String, String?)],
) -> Bool raise @types.DataError {
  for (key, value) in configuration {
    if key != MAPPING_MODE {
      continue
    }
    match value {
      Some(MAPPING_BY_NAME) => return true
      Some(MAPPING_NONE) => return false
      None => return false
      Some(other) => {
        if other == "id" {
          raise place.refuse(
            "the table maps its columns by id, which this reader does not read",
          )
        }
        raise place.refuse(
          "the table maps its columns in the mode \"\{other}\", which this reader does not read",
        )
      }
    }
  }
  false
}

///|
/// The metaData action: the table's columns, its partition columns and the
/// name mapping, later actions replacing earlier ones.
///
/// Raises `DataError`:
/// - `ParseError` when a member is missing or of the wrong shape, when the
///   schema does not parse, when a partition column is not a column of the
///   schema or is named twice;
/// - `Unsupported` for a table whose data files are not parquet, and for
///   what `name_mapping` and the schema's reading refuse.
fn read_meta(
  place : Where,
  action : Map[String, Json],
) -> Meta raise @types.DataError {
  ignore(want_string(place, action, "id"))
  ignore(opt_string(place, action, "name"))
  ignore(opt_string(place, action, "description"))
  ignore(opt_integer(place, action, "createdTime"))
  let format = want_object(place, action, "format")
  let provider = want_string(place, format, "provider")
  ignore(opt_pairs(place, format, "options"))
  if provider != DATA_PROVIDER {
    raise place.refuse(
      "the table's data files are \{provider}, and this reader reads \{DATA_PROVIDER} tables only",
    )
  }
  let mapped = name_mapping(place, want_pairs(place, action, "configuration"))
  let schema = want_string(place, action, "schemaString")
  let (fields, names, ids) = parse_schema(place, schema, mapped)
  let columns = string_array(
    place,
    want_array(place, action, "partitionColumns"),
    "partitionColumns",
  )
  let named : Array[String] = []
  for column in columns {
    if !has_field(fields, column) {
      raise place.bad(
        "the partition column \"\{column}\" is not a column of the schema",
      )
    }
    if named.contains(column) {
      raise place.bad("the partition column \"\{column}\" is named twice")
    }
    named.push(column)
  }
  // The way back from a physical name to its column, for the keys the log
  // spells a file's partition values under.
  let by_physical : Map[String, String] = Map([])
  for logical, physical in names {
    by_physical[physical] = logical
  }
  {
    fields,
    field_ids: ids,
    partition_columns: columns,
    physical_names: names,
    logical_names: by_physical,
    mapped,
  }
}

///|
/// The add action as a file of the snapshot.
///
/// Raises `DataError`:
/// - `ParseError` when a required member is missing or of the wrong shape —
///   the path, the partition values, the size, the modification time and
///   the data-change flag — when the size is negative, and for what the
///   path's decoding and the deletion vector's reading refuse;
/// - `Unsupported` for a path outside the table.
fn read_add(
  place : Where,
  action : Map[String, Json],
) -> DeltaFile raise @types.DataError {
  let path = decode_path(place, want_string(place, action, "path"))
  let pairs = want_pairs(place, action, "partitionValues")
  let size = want_integer(place, action, "size")
  if size < 0 {
    raise place.bad(
      "the size of the file \"\{path}\" is \{size}, which is negative",
    )
  }
  let modified = want_integer(place, action, "modificationTime")
  ignore(want_bool(place, action, "dataChange"))
  ignore(opt_string(place, action, "stats"))
  ignore(opt_pairs(place, action, "tags"))
  let vector = match opt_object(place, action, "deletionVector") {
    Some(descriptor) => Some(read_deletion_vector(place, descriptor))
    None => None
  }
  let values : Array[(String, String)] = []
  for (key, value) in pairs {
    match value {
      Some(text) => values.push((key, text))
      None => values.push((key, NULL_PARTITION))
    }
  }
  {
    path,
    partition_values: values,
    size_bytes: size,
    modification_time_ms: modified,
    deletion_vector: vector,
  }
}

///|
/// The remove action, checked for its shape; the path it names is what the
/// snapshot needs of it. The file may or may not be in the table: a remove
/// of a file that is not there is not an error.
///
/// Raises `DataError::ParseError` when a required member is missing or of
/// the wrong shape — the path and the data-change flag — when the size is
/// negative, when `extendedFileMetadata` is true and the partition values or
/// the size it promises are absent, and for what the path's decoding
/// refuses; `Unsupported` for a path outside the table.
fn read_remove(
  place : Where,
  action : Map[String, Json],
) -> String raise @types.DataError {
  let path = decode_path(place, want_string(place, action, "path"))
  ignore(want_bool(place, action, "dataChange"))
  ignore(opt_integer(place, action, "deletionTimestamp"))
  let pairs = opt_pairs(place, action, "partitionValues")
  let size = opt_integer(place, action, "size")
  if is_negative(size) {
    raise place.bad("the size of the removed file \"\{path}\" is negative")
  }
  if opt_bool(place, action, "extendedFileMetadata") == Some(true) &&
    (pairs is None || size is None) {
    raise place.bad(
      "the remove of the file \"\{path}\" names extendedFileMetadata without the partition values or the size it promises",
    )
  }
  ignore(opt_pairs(place, action, "tags"))
  ignore(opt_string(place, action, "stats"))
  match opt_object(place, action, "deletionVector") {
    Some(descriptor) => ignore(read_deletion_vector(place, descriptor))
    None => ()
  }
  path
}

///|
/// An action the snapshot does not need, checked for the shape the protocol
/// gives it and then read past. `commitInfo` holds whatever the writer
/// chose to record, so only its being an object is checked. The others name
/// their members.
///
/// Raises `DataError::ParseError` when a required member is missing or of
/// the wrong shape, or when a size is negative.
fn read_past(
  place : Where,
  name : String,
  action : Map[String, Json],
) -> Unit raise @types.DataError {
  if name == "cdc" {
    ignore(want_string(place, action, "path"))
    ignore(opt_pairs(place, action, "partitionValues"))
    let size = want_integer(place, action, "size")
    if size < 0 {
      raise place.bad(
        "the size of the change data file is \{size}, which is negative",
      )
    }
    ignore(want_bool(place, action, "dataChange"))
    ignore(opt_pairs(place, action, "tags"))
  } else if name == "txn" || name == "setTransaction" {
    ignore(want_string(place, action, "appId"))
    ignore(want_integer(place, action, "version"))
    ignore(opt_integer(place, action, "lastUpdated"))
  } else if name == "domainMetadata" {
    ignore(want_string(place, action, "domain"))
    ignore(want_string(place, action, "configuration"))
    ignore(want_bool(place, action, "removed"))
  }
}

///|
/// The file's partition values as the plan spells them. Under the name
/// mapping the log keys a partition value by its column's physical name:
/// the key is answered as the column's name, the way the plan spells every
/// column; a key that names no column stays as written. The pairs come in
/// the table's partition-column order, and then any key the partition
/// columns do not name, in the log's order.
fn ordered_values(file : DeltaFile, meta : Meta) -> Array[(String, String)] {
  let as_read : Array[(String, String)] = file.partition_values.map(pair => {
    let key = if meta.mapped {
      match meta.logical_names.get(pair.0) {
        Some(logical) => logical
        None => pair.0
      }
    } else {
      pair.0
    }
    (key, pair.1)
  })
  if meta.partition_columns.is_empty() {
    return as_read
  }
  let ordered : Array[(String, String)] = []
  let placed : Array[Int32] = []
  for column in meta.partition_columns {
    for i, pair in as_read {
      if pair.0 == column {
        ordered.push(pair)
        placed.push(i)
      }
    }
  }
  for i, pair in as_read {
    if !placed.contains(i) {
      ordered.push(pair)
    }
  }
  ordered
}
