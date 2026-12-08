// The table's schema — the protocol's JSON struct — read into the library's
// fields. A column's name and its dtype are kept; a field's metadata is read
// for what changes the reading: the physical name the name mapping gives a
// column, a record that a column widened its type, and its field id.

///|
/// How deep a schema's types may nest before the column is refused.
const SCHEMA_MAX_DEPTH : Int32 = 64

///|
/// The greatest precision and the greatest scale a decimal of the protocol
/// carries.
const DECIMAL_MAX_PRECISION : Int64 = 38L

///|
/// The greatest precision whose every value the library's decimal holds
/// exactly: a decimal128 carries 34 significant digits.
const DECIMAL_EXACT_PRECISION : Int64 = 34L

///|
/// The name a field's metadata spells its physical name under.
const PHYSICAL_NAME : String = "delta.columnMapping.physicalName"

///|
/// The key a field's metadata carries a record of its type changes under.
const TYPE_CHANGES : String = "delta.typeChanges"

///|
/// The key a field's metadata carries its field id under, under the name
/// mapping: the id the data files name the column by.
const FIELD_ID : String = "delta.columnMapping.id"

///|
/// One struct of the schema: its `fields` in order, — when the name
/// mapping is active — the physical name of each of its top-level fields,
/// and each field's id under the mapping. The struct's own type has been
/// checked by the caller: the schema's top-level type here, an inner
/// struct's by the type that names it. `parent` is the path spelled in
/// messages, empty for the table itself.
fn read_struct(
  place : Where,
  members : Map[String, Json],
  parent : String,
  depth : Int32,
  mapped : Bool,
) -> (Array[@types.Field], Map[String, String], Array[Int64]) raise @types.DataError {
  let items = want_array(place, members, "fields")
  let fields : Array[@types.Field] = []
  let names : Map[String, String] = Map([])
  let ids : Array[Int64] = []
  for item in items {
    match item {
      Object(field) => {
        let name = want_string(place, field, "name")
        let (column, physical, id) = read_field(
          place, field, name, parent, depth, mapped,
        )
        for earlier in fields {
          if earlier.name() == name {
            let wording = if parent.is_empty() {
              "two columns named \"\{name}\""
            } else {
              "two fields named \"\{name}\" in the column \"\{parent}\""
            }
            raise place.bad("the schema has \{wording}")
          }
        }
        match physical {
          Some(spelled) => names[name] = spelled
          None => ()
        }
        fields.push(column)
        ids.push(id)
      }
      other =>
        raise place.bad(
          "the schema holds a field that is \{shape(other)}, not an object",
        )
    }
  }
  (fields, names, ids)
}

///|
/// One field of a struct: the column it declares, its physical name when the
/// name mapping is active (`None` when unmapped; callers discard nested
/// physical names because the plan carries top-level ones only), and its field
/// id under the mapping, `-1` where none is spelled.
fn read_field(
  place : Where,
  field : Map[String, Json],
  name : String,
  parent : String,
  depth : Int32,
  mapped : Bool,
) -> (@types.Field, String?, Int64) raise @types.DataError {
  let path = if parent.is_empty() { name } else { "\{parent}.\{name}" }
  if depth > SCHEMA_MAX_DEPTH {
    raise place.refuse(
      "the column \"\{path}\" nests deeper than \{SCHEMA_MAX_DEPTH} types, which this reader does not carry",
    )
  }
  let metadata = match opt_object(place, field, "metadata") {
    Some(declared) => declared
    None => Map([])
  }
  if metadata.contains(TYPE_CHANGES) {
    raise place.refuse(
      "the column \"\{path}\" widened its type, which this reader does not convert",
    )
  }
  let physical = physical_name(place, metadata, name, path, parent, mapped)
  let nullable = want_bool(place, field, "nullable")
  let dtype = match field.get("type") {
    Some(declared) => read_type(place, declared, path, depth, mapped)
    None => raise place.bad("the column \"\{path}\" names no type")
  }
  let id = match metadata.get(FIELD_ID) {
    Some(Number(number, ..)) => number.to_int64()
    _ => -1L
  }
  (@types.Field::Field(name, dtype, nullable~), physical, id)
}

///|
/// The physical name a field's metadata declares. Under the name mapping
/// every field declares one; a top-level field's is kept for the plan, and
/// a nested field's must be its own name, since the plan carries the
/// physical names of top-level columns only. Without the mapping the
/// metadata is not honoured, and answers `None`.
fn physical_name(
  place : Where,
  metadata : Map[String, Json],
  name : String,
  path : String,
  parent : String,
  mapped : Bool,
) -> String? raise @types.DataError {
  match metadata.get(PHYSICAL_NAME) {
    None =>
      if mapped {
        raise place.bad(
          "the column \"\{path}\" names no physical name under the name mapping",
        )
      } else {
        None
      }
    Some(String(spelled)) =>
      if !mapped {
        None
      } else if spelled.is_empty() {
        raise place.bad("the column \"\{path}\" names an empty physical name")
      } else if !parent.is_empty() && spelled != name {
        raise place.refuse(
          "the column \"\{path}\" has the physical name \"\{spelled}\", and the plan carries the physical names of top-level columns only",
        )
      } else {
        Some(spelled)
      }
    Some(other) =>
      raise place.bad(
        "the metadata of the column \"\{path}\" spells its physical name as \{shape(other)}, not a string",
      )
  }
}

///|
/// The dtype a field's type declares: a type's name, or a definition — an
/// array's or a struct's.
fn read_type(
  place : Where,
  declared : Json,
  path : String,
  depth : Int32,
  mapped : Bool,
) -> @types.DataType raise @types.DataError {
  match declared {
    String(name) => primitive_type(place, name, path)
    Object(members) => {
      let kind = want_string(place, members, "type")
      if kind == "array" {
        let element = match members.get("elementType") {
          Some(item) =>
            read_type(place, item, "\{path}.element", depth + 1, mapped)
          None =>
            raise place.bad(
              "the array of the column \"\{path}\" names no elementType",
            )
        }
        ignore(opt_bool(place, members, "containsNull"))
        @types.DataType::List(element)
      } else if kind == "struct" {
        let (fields, _, _) = read_struct(
          place,
          members,
          path,
          depth + 1,
          mapped,
        )
        // The fields' names were told apart above, so the schema's own
        // check of them cannot refuse here.
        @types.DataType::Struct(@types.Schema::Schema(fields))
      } else {
        raise place.refuse(
          "the column \"\{path}\" has the type \"\{kind}\", which this reader does not carry",
        )
      }
    }
    other =>
      raise place.bad(
        "the type of the column \"\{path}\" is \{shape(other)}, not a type's name or a type definition",
      )
  }
}

///|
/// The dtype a type's name declares. Whole numbers of every width read as
/// `Int` and floating-point numbers of every width as `Float`; a decimal
/// reads as `Decimal` while its precision fits the library's decimal exactly.
fn primitive_type(
  place : Where,
  name : String,
  path : String,
) -> @types.DataType raise @types.DataError {
  match name {
    "boolean" => @types.DataType::Bool
    "byte" | "short" | "integer" | "long" => @types.DataType::Int
    "float" | "double" => @types.DataType::Float
    "string" => @types.DataType::String
    "date" => @types.DataType::Date
    "timestamp" => @types.DataType::Timestamp
    _ =>
      if name.has_prefix("decimal") {
        decimal_type(place, name, path)
      } else {
        raise place.refuse(
          "the column \"\{path}\" has the type \"\{name}\", which this reader does not carry",
        )
      }
  }
}

///|
/// The dtype a decimal spells — `decimal(p,s)`, blanks around the numbers
/// allowed — with the protocol's limits: a precision from 1 to 38 and a
/// scale from 0 to that precision. A precision past 34 is refused by name:
/// its values can carry more digits than the library's decimal holds exactly.
fn decimal_type(
  place : Where,
  spelled : String,
  path : String,
) -> @types.DataType raise @types.DataError {
  let inner = spelled[7:].to_owned()
  let parts : Array[StringView] = []
  if inner.has_prefix("(") && inner.has_suffix(")") {
    let body = inner[1:inner.length() - 1].to_owned()
    for part in body.split(",") {
      parts.push(part)
    }
  }
  if parts.length() != 2 {
    raise place.bad(
      "the column \"\{path}\" spells its decimal as \"\{spelled}\"",
    )
  }
  let precision = match integer_text(parts[0].trim().to_owned()) {
    Some(digits) => digits
    None =>
      raise place.bad(
        "the column \"\{path}\" spells its decimal as \"\{spelled}\"",
      )
  }
  let scale = match integer_text(parts[1].trim().to_owned()) {
    Some(digits) => digits
    None =>
      raise place.bad(
        "the column \"\{path}\" spells its decimal as \"\{spelled}\"",
      )
  }
  if precision < 1 ||
    precision > DECIMAL_MAX_PRECISION ||
    scale < 0 ||
    scale > precision {
    raise place.bad(
      "the column \"\{path}\" is decimal(\{precision},\{scale}), outside precision 1 to \{DECIMAL_MAX_PRECISION} and scale 0 to its precision",
    )
  }
  if precision > DECIMAL_EXACT_PRECISION {
    raise place.refuse(
      "the column \"\{path}\" is decimal(\{precision},\{scale}), whose \{precision} digits the library's decimal does not hold exactly",
    )
  }
  @types.DataType::Decimal
}

///|
/// The schema as the table's columns, the physical names of its top-level
/// columns under the name mapping, and their field ids under it. The
/// schema's text is parsed with a repeated key refused, as the reference
/// reader refuses one: the columns a schema declares are told apart by
/// name.
#warnings("-deprecated")
fn parse_schema(
  place : Where,
  text : String,
  mapped : Bool,
) -> (Array[@types.Field], Map[String, String], Array[Int64]) raise @types.DataError {
  if nesting_past(text, JSON_MAX_DEPTH) {
    raise place.bad("the schema nests deeper than \{JSON_MAX_DEPTH} brackets")
  }
  let json = @json.parse(
    text,
    max_nesting_depth=JSON_MAX_DEPTH,
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  ) catch {
    err => raise place.bad("schemaString is not JSON: \{json_fault(err)}")
  }
  match json {
    Object(members) => {
      let kind = want_string(place, members, "type")
      if kind != "struct" {
        raise place.bad(
          "the schema spells the type \"\{kind}\" where a struct is asked for",
        )
      }
      read_struct(place, members, "", 1, mapped)
    }
    other => raise place.bad("schemaString is \{shape(other)}, not an object")
  }
}
