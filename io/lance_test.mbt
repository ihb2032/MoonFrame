// Blackbox tests for the Lance interchange at the io layer — a reference
// dataset's directory through the entry, the version discovery under both
// naming schemes, projection, deletion, and the refusals a caller meets.
// The codec's own tests read the whole corpus in its package.

///|
/// Where the codec's corpus lives, from the project root.
const LANCE_FIXTURES : String = ".github/fixtures/lance/reference"

///|
/// The error a call raises; one that answers fails the test.
fn lance_raised(
  call : () -> Unit raise @types.DataError,
) -> @types.DataError raise {
  let outcome : Result[_, @types.DataError] = Ok(ignore(call())) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("the call answered")
    Err(e) => e
  }
}

///|
test "Lance: a reference dataset's directory reads through the entry" {
  let df = @io.read_lance("\{LANCE_FIXTURES}/one")
  assert_eq(df.shape(), (4, 2))
  assert_eq(df.columns(), ["name", "count"])
  assert_eq(df.get_column("name").dtype(), @types.DataType::String)
  assert_eq(df.get_column("count").dtype(), @types.DataType::Int)
  assert_eq(df.get_column("name").to_scalars(), [
    @types.Scalar::String("alpha"),
    @types.Scalar::Null,
    @types.Scalar::String("北京 Å"),
    @types.Scalar::String(""),
  ])
  assert_eq(df.get_column("count").to_scalars(), [
    @types.Scalar::Int(1),
    @types.Scalar::Null,
    @types.Scalar::Int(-3),
    @types.Scalar::Int(4),
  ])
}

///|
test "Lance: the greatest current version reads, under either naming scheme" {
  // The first naming scheme: `_versions/{version}.manifest`.
  let v1 = @io.read_lance("\{LANCE_FIXTURES}/v1names")
  assert_eq(v1.shape(), (7, 2))
  assert_eq(
    v1.get_column("name").to_scalars()[0],
    @types.Scalar::String("alpha"),
  )
  // An overwrite answers the latest version, not the first.
  let overwritten = @io.read_lance("\{LANCE_FIXTURES}/overwrite")
  assert_eq(overwritten.shape(), (3, 2))
  assert_eq(
    overwritten.get_column("name").to_scalars()[0],
    @types.Scalar::String("n100"),
  )
  // An append answers every fragment.
  let appended = @io.read_lance("\{LANCE_FIXTURES}/append")
  assert_eq(appended.shape(), (10, 2))
}

///|
test "Lance: a deletion file's rows are dropped, by an Arrow file and a bitmap" {
  let arrow_deleted = @io.read_lance("\{LANCE_FIXTURES}/delete")
  assert_eq(arrow_deleted.shape(), (7, 2))
  assert_eq(
    arrow_deleted.get_column("name").to_scalars()[0],
    @types.Scalar::String("n0"),
  )
  let bitmap_deleted = @io.read_lance("\{LANCE_FIXTURES}/delbitmap")
  assert_eq(bitmap_deleted.shape(), (5, 1))
  assert_eq(bitmap_deleted.get_column("count").to_scalars(), [
    @types.Scalar::Int(5000),
    @types.Scalar::Int(5001),
    @types.Scalar::Int(5002),
    @types.Scalar::Int(5003),
    @types.Scalar::Int(5004),
  ])
}

///|
test "Lance: a dataset of no field reads as the N×0 frame" {
  let df = @io.read_lance("\{LANCE_FIXTURES}/no_columns")
  assert_eq(df.shape(), (0, 0))
  assert_eq(df.columns(), [])
}

///|
test "Lance: a projection keeps the manifest's fields in its order" {
  // The answer's order is the manifest's, not the projection's.
  let ordered = @io.read_lance("\{LANCE_FIXTURES}/one", projection=[
    "count", "name",
  ])
  assert_eq(ordered.shape(), (4, 2))
  assert_eq(ordered.columns(), ["name", "count"])
  // A repeated name keeps the field once; an unknown name is dropped.
  let repeated = @io.read_lance("\{LANCE_FIXTURES}/one", projection=[
    "count", "count", "name",
  ])
  assert_eq(repeated.columns(), ["name", "count"])
  let unknown = @io.read_lance("\{LANCE_FIXTURES}/one", projection=[
    "nope", "count",
  ])
  assert_eq(unknown.shape(), (4, 1))
  assert_eq(unknown.columns(), ["count"])
}

///|
test "Lance: a projection naming no field refuses by name" {
  let error = lance_raised(() => {
    ignore(@io.read_lance("\{LANCE_FIXTURES}/one", projection=["nope"]))
  })
  assert_eq(
    error,
    @types.DataError::InvalidOperation(
      "lance: the projection names no column of the dataset",
    ),
  )
}

///|
test "Lance: a format a reader does not carry refuses by name, as the codec spells it" {
  let error = lance_raised(() => {
    ignore(@io.read_lance("\{LANCE_FIXTURES}/ver20"))
  })
  assert_true(error is @types.DataError::Unsupported(_))
  assert_eq(
    error.message(),
    "Unsupported: lance: the data file \"data/8369c86ab2dad3e411ce6aa868860a811e290070.lance\" of 2.0, where this reader reads 2.1 and 2.2",
  )
}

///|
test "Lance: a directory that cannot be listed raises the I/O error" {
  let error = lance_raised(() => {
    ignore(@io.read_lance("_build/lance_no_such_dataset"))
  })
  assert_true(error is @types.DataError::IoError(_))
}
