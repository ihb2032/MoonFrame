// Blackbox tests for the HDF5 interchange at the io layer — the reference
// writer's tables through the entries, the key selection, and the refusals
// a caller meets. The codec's own tests read the whole corpus in its
// package; what these pin is the entry's own steps.

///|
/// Where the codec's corpus lives, from the project root.
const HDF5_FIXTURES : String = ".github/fixtures/hdf5/reference"

///|
/// The error a call raises; one that answers fails the test.
fn hdf5_raised(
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
test "HDF5: the reference writer's table reads through the entry" {
  let df = @io.read_hdf("\{HDF5_FIXTURES}/py_default.h5")
  assert_eq(df.shape(), (3, 6))
  assert_eq(df.columns(), ["i", "s", "b", "d", "t", "f"])
  assert_eq(df.get_column("i").dtype(), @types.DataType::Int)
  assert_eq(df.get_column("s").dtype(), @types.DataType::String)
  assert_eq(df.get_column("b").dtype(), @types.DataType::Bool)
  assert_eq(df.get_column("d").dtype(), @types.DataType::Timestamp)
  assert_eq(df.get_column("t").dtype(), @types.DataType::Duration)
  assert_eq(df.get_column("f").dtype(), @types.DataType::Float)
  assert_eq(df.get_column("i").to_scalars(), [
    @types.Scalar::Int(1),
    @types.Scalar::Int(2),
    @types.Scalar::Int(3),
  ])
  assert_eq(df.get_column("s").to_scalars(), [
    @types.Scalar::String("a"),
    @types.Scalar::String("bc"),
    @types.Scalar::Null,
  ])
  assert_eq(df.get_column("b").to_scalars(), [
    @types.Scalar::Bool(true),
    @types.Scalar::Bool(false),
    @types.Scalar::Bool(true),
  ])
  // The least 64-bit integer spells a missing instant; the nanoseconds the
  // writer stored read as microseconds.
  assert_eq(df.get_column("d").to_scalars(), [
    @types.Scalar::Timestamp(1577882096789000L),
    @types.Scalar::Null,
    @types.Scalar::Timestamp(-1L),
  ])
  assert_eq(df.get_column("t").to_scalars(), [
    @types.Scalar::Duration(1000000L),
    @types.Scalar::Null,
    @types.Scalar::Duration(3000000L),
  ])
  assert_eq(df.get_column("f").to_scalars(), [
    @types.Scalar::Float(1.5),
    @types.Scalar::Null,
    @types.Scalar::Float(2.25),
  ])
}

///|
test "HDF5: the keys list in the walk order and a key selects its table" {
  let path = "\{HDF5_FIXTURES}/py_keys.h5"
  assert_eq(@io.hdf_keys(path), ["/a", "/b", "/g/c"])
  let first = @io.read_hdf(path)
  assert_eq(first.shape(), (2, 1))
  assert_eq(first.columns(), ["x"])
  assert_eq(first.get_column("x").to_scalars(), [
    @types.Scalar::Int(1),
    @types.Scalar::Int(2),
  ])
  // A key reads spelled with its leading slash or without it.
  let second = @io.read_hdf(path, key="b")
  assert_eq(second.columns(), ["y"])
  assert_eq(second.get_column("y").to_scalars(), [
    @types.Scalar::String("p"),
    @types.Scalar::String("q"),
  ])
  let third = @io.read_hdf(path, key="/g/c")
  assert_eq(third.columns(), ["z"])
  assert_eq(third.get_column("z").to_scalars(), [
    @types.Scalar::Float(1.5),
    @types.Scalar::Null,
  ])
}

///|
test "HDF5: a key the file does not hold refuses and names the keys it does" {
  let path = "\{HDF5_FIXTURES}/py_keys.h5"
  let missing = hdf5_raised(() => ignore(@io.read_hdf(path, key="/nope")))
  assert_eq(
    missing,
    @types.DataError::InvalidOperation(
      "hdf: the file holds no table under \"/nope\"; its keys: /a, /b, /g/c",
    ),
  )
  // A key naming a series table is refused by the object it holds.
  let series = hdf5_raised(() => ignore(@io.read_hdf(path, key="/s")))
  assert_eq(
    series,
    @types.DataError::Unsupported(
      "hdf: \"/s\" holds an object of pandas_type \"series_table\", which this reader does not read",
    ),
  )
}

///|
test "HDF5: a path that cannot be read raises the I/O error" {
  let error = hdf5_raised(() => {
    ignore(@io.read_hdf("_build/hdf5_no_such_file.h5"))
  })
  assert_true(error is @types.DataError::IoError(_))
  let keys = hdf5_raised(() => {
    ignore(@io.hdf_keys("_build/hdf5_no_such_file.h5"))
  })
  assert_true(keys is @types.DataError::IoError(_))
}

///|
test "HDF5: bytes that are not a container refuse by the signature" {
  let path = "_build/hdf5_not_a_container.h5"
  @fs.write_bytes_to_file(path, b"not an HDF5 file")
  let error = hdf5_raised(() => ignore(@io.read_hdf(path)))
  assert_eq(
    error,
    @types.DataError::Unsupported(
      "hdf: byte 0: the file signature is not an HDF5 file's",
    ),
  )
}

///|
test "HDF5: a layout and a column kind this reader does not carry refuse by name" {
  let fixed = hdf5_raised(() => {
    ignore(@io.read_hdf("\{HDF5_FIXTURES}/x_fixed.h5"))
  })
  assert_eq(
    fixed,
    @types.DataError::Unsupported(
      "hdf: \"/df\" holds a frame in the fixed format, whose values are pickled Python object arrays this reader does not decode",
    ),
  )
  let categorical = hdf5_raised(() => {
    ignore(@io.read_hdf("\{HDF5_FIXTURES}/x_cat.h5"))
  })
  assert_eq(
    categorical,
    @types.DataError::Unsupported(
      "hdf: column \"c\" is a categorical column, whose codes and categories this reader does not carry",
    ),
  )
}

///|
test "HDF5: a table with two columns of one name refuses as a frame does" {
  let error = hdf5_raised(() => {
    ignore(@io.read_hdf("\{HDF5_FIXTURES}/py_dupcols.h5"))
  })
  assert_eq(error, @types.DataError::DuplicateColumn("a"))
}
