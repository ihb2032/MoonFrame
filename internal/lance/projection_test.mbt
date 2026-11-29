// Blackbox tests over the projection: the top-level fields a read keeps, in
// the manifest's order, whatever order the projection names them in.

///|
/// The sidecar's spec of the column `name`.
fn column_spec(sidecar : Json, name : String) -> Json raise @types.DataError {
  for spec in jarray(field(sidecar, "columns")) {
    if jstring(field(spec, "name")) == name {
      return spec
    }
  }
  raise problem("the sidecar names no column \"\{name}\"")
}

///|
/// One projected read compared with the sidecar's specs: the names in the
/// order the read answers them, and every cell.
fn check_projection(
  name : String,
  projection : Array[String],
  wanted : Array[String],
) -> Int32 raise @types.DataError {
  let sidecar = fixture_json(".github/fixtures/lance/reference/\{name}.json")
  let files = dataset_files(".github/fixtures/lance/reference/\{name}")
  let (columns, rows) = @lance.lance_read_frame(files, projection~)
  let names = columns.map(pair => pair.0)
  if names != wanted {
    raise problem(
      "\{name}: projecting \{projection.join(", ")} answers \{names.join(", ")}, not \{wanted.join(", ")}",
    )
  }
  if rows != jint(field(sidecar, "rows")) {
    raise problem("\{name}: the projected read answers \{rows} rows")
  }
  let mut compared = 0
  for (column_name, series) in columns {
    let spec = column_spec(sidecar, column_name)
    if series.dtype() != dtype_of(jstring(field(spec, "dtype"))) {
      raise problem(
        "\{name}, column \"\{column_name}\": the codec reads \{series.dtype()}",
      )
    }
    compared += compare_cells(
      name,
      column_name,
      series.to_scalars(),
      jarray(field(spec, "cells")),
    )
  }
  compared
}

///|
test "a projection keeps the fields it names, in the manifest's order" {
  // `types` carries every top-level field; the answer's order is the
  // manifest's, not the projection's.
  let compared = check_projection("types", ["i8", "bool"], ["bool", "i8"])
  println("projection two fields: \{compared} cells compared")
  let compared = check_projection("types", ["str"], ["str"])
  println("projection one field: \{compared} cells compared")
  let compared = check_projection("nested3", ["struct_nonnull", "list_i32"], [
    "list_i32", "struct_nonnull",
  ])
  println("projection nested: \{compared} cells compared")
}

///|
test "a projection that repeats a name keeps the field once" {
  let compared = check_projection("one", ["count", "count", "name"], [
    "name", "count",
  ])
  println("projection repeated name: \{compared} cells compared")
}

///|
test "a projection naming a field the manifest does not carry keeps the fields it does" {
  let compared = check_projection("one", ["nope", "count"], ["count"])
  println("projection with one unknown name: \{compared} cells compared")
}

///|
/// The refusal of a projection, by variant and text.
fn refusal_of_projection(
  name : String,
  projection : Array[String],
) -> String raise {
  let files = dataset_files(".github/fixtures/lance/reference/\{name}")
  let outcome : Result[
    (Array[(String, @series.Series)], Int32),
    @types.DataError,
  ] = Ok(@lance.lance_read_frame(files, projection~)) catch { e => Err(e) }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a projection naming no field of the manifest is refused by name" {
  let expected = "Invalid operation: lance: the projection names no column of the dataset"
  if refusal_of_projection("one", ["nope"]) != expected {
    fail(
      "a projection of one unknown name: \{refusal_of_projection("one", ["nope"])}",
    )
  }
  if refusal_of_projection("one", []) != expected {
    fail("an empty projection: \{refusal_of_projection("one", [])}")
  }
  println("projection refusals: 2, both as expected")
}
