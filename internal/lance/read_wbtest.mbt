// Whitebox tests over the snapshot read: the frame's cell budget, a
// fragment of no rows, a column the files do not carry, and the rows a
// deletion file marks.

///|
/// One int32 field, top-level.
fn int_field() -> Array[FieldDef] {
  [{ id: 1, parent: -1, name: "a", logical: "int32", }]
}

///|
/// A fragment of `rows` rows over `files`.
fn fragment_of(rows : Int64, files : Array[DataFileDef]) -> FragmentDef {
  { id: 1, rows, files, deletion: None, }
}

///|
/// An empty directory.
fn empty_dir() -> DirFiles {
  { paths: [], contents: [], }
}

///|
/// The text a snapshot read refuses with.
fn snapshot_text(snapshot : Snapshot, projection : Array[String]?) -> String {
  let outcome : Result[
    (Array[(String, @series.Series)], Int32),
    @types.DataError,
  ] = Ok(read_snapshot(snapshot, projection)) catch { e => Err(e) }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a dataset of more cells than the frame budget is refused" {
  let snapshot = Snapshot::{
    manifest: {
      version: 1UL,
      fields: int_field(),
      fragments: [fragment_of(5000000L, [])],
    },
    dir: empty_dir(),
  }
  @test.assert_eq(
    snapshot_text(snapshot, None),
    "Parse error: lance: the dataset: 5000000 cells over 1 columns, past the reader's budget of 4194304",
  )
}

///|
test "a dataset of no column reads its fragments' rows and no cells" {
  let snapshot = Snapshot::{
    manifest: { version: 1UL, fields: [], fragments: [fragment_of(3L, [])], },
    dir: empty_dir(),
  }
  let (columns, rows) = read_snapshot(snapshot, None)
  @test.assert_eq(rows, 3)
  @test.assert_eq(columns.length(), 0)
}

///|
test "a dataset of more rows than a column's length holds is refused" {
  let snapshot = Snapshot::{
    manifest: {
      version: 1UL,
      fields: [],
      fragments: [fragment_of(3000000000L, [])],
    },
    dir: empty_dir(),
  }
  @test.assert_eq(
    snapshot_text(snapshot, None),
    "Parse error: lance: a dataset of 3000000000 rows",
  )
}

///|
test "a fragment of no rows appends no cell" {
  let snapshot = Snapshot::{
    manifest: {
      version: 1UL,
      fields: int_field(),
      fragments: [fragment_of(0L, [])],
    },
    dir: empty_dir(),
  }
  let (columns, rows) = read_snapshot(snapshot, None)
  @test.assert_eq(rows, 0)
  @test.assert_eq(columns.length(), 1)
  @test.assert_eq(columns[0].1.to_scalars().length(), 0)
}

///|
/// The leaf chain of the one int32 field.
fn one_leaf() -> Array[LeafChain] raise @types.DataError {
  let roots = field_tree(int_field())
  let leaves : Array[LeafChain] = []
  leaf_chains(roots[0], [], "", leaves)
  leaves
}

///|
test "a field whose entry names no column is refused" {
  let fragment = fragment_of(0L, [
    {
      path: "x",
      field_ids: [1],
      columns: [-1],
      major: 2,
      minor: 2,
      base_id: None,
    },
  ])
  let files : Array[DataFile?] = [None]
  let bounds : Array[Int64] = [0L, 0L]
  let outcome : Result[LeafColumn?, @types.DataError] = Ok(
    column_of(one_leaf()[0], fragment, files, empty_dir(), bounds, int_field()),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a field naming no column answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the data file \"data/x\": the field \"a\" names no column",
      )
  }
}

///|
test "a file that hangs under another base path is refused" {
  let fragment = fragment_of(0L, [
    {
      path: "x",
      field_ids: [1],
      columns: [0],
      major: 2,
      minor: 2,
      base_id: Some(0),
    },
  ])
  let files : Array[DataFile?] = [None]
  let bounds : Array[Int64] = [0L, 0L]
  let outcome : Result[LeafColumn?, @types.DataError] = Ok(
    column_of(one_leaf()[0], fragment, files, empty_dir(), bounds, int_field()),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a file under another base path answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Unsupported: lance: the data file \"data/x\": it hangs under another base path, which the dataset's directory does not hold",
      )
  }
}

///|
test "a page that holds no requested row is refused" {
  let outcome : Result[PageDef, @types.DataError] = Ok(
    page_covering([], 0L, 1L, "d", 1L),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("no page answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the data file \"d\": no page holds rows 0 to 1",
      )
  }
}

///|
test "a deletion file under another base path is refused" {
  let fragment = FragmentDef::{
    id: 1,
    rows: 2L,
    files: [],
    deletion: Some({
      bitmap: true,
      read_version: 0UL,
      id: 7UL,
      base_id: Some(0),
    }),
  }
  let outcome : Result[Array[Bool], @types.DataError] = Ok(
    deleted_rows(empty_dir(), fragment),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a deletion file under another base path answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Unsupported: lance: the deletion file of fragment 1: it hangs under another base path, which the dataset's directory does not hold",
      )
  }
}

///|
test "a deletion file that marks a row past its fragment is refused" {
  let bytes = no_runs([(0, 1, [5])])
  let dir = dir_files([("_deletions/1-0-7.bin", bytes)])
  let fragment = FragmentDef::{
    id: 1,
    rows: 2L,
    files: [],
    deletion: Some({ bitmap: true, read_version: 0UL, id: 7UL, base_id: None, }),
  }
  let outcome : Result[Array[Bool], @types.DataError] = Ok(
    deleted_rows(dir, fragment),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a deletion past its fragment answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the deletion file \"_deletions/1-0-7.bin\": row 5 of a fragment of 2 rows",
      )
  }
}
