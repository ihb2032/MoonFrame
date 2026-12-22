// Whitebox tests over the manifest: version discovery, the fields and
// fragments it spells, the feature flags it refuses, and the paths a
// dataset's file list may and may not hold.

///|
/// The protobuf varint of `value`.
fn varint_units(value : UInt64) -> Array[Int32] {
  let out : Array[Int32] = []
  let mut left = value
  let mut more = true
  while more {
    let byte = (left & 0x7FUL).to_int()
    left = left >> 7
    if left == 0UL {
      out.push(byte)
      more = false
    } else {
      out.push(byte | 0x80)
    }
  }
  out
}

///|
/// A protobuf message from `(number, wire, payload)` fields: a varint's
/// payload is its value, a byte field's its bytes.
fn pb_message(
  fields : Array[(Int32, Int32, UInt64, Bytes)],
) -> PbMsg raise @types.DataError {
  let out : Array[Int32] = []
  for (num, wire, value, payload) in fields {
    let tag = if wire == 0 { num << 3 } else { (num << 3) | 2 }
    for unit in varint_units(tag.to_uint64()) {
      out.push(unit)
    }
    if wire == 0 {
      for unit in varint_units(value) {
        out.push(unit)
      }
    } else {
      out.push(payload.length())
      for i = 0; i < payload.length(); i = i + 1 {
        out.push(payload[i].to_int())
      }
    }
  }
  PbMsg::parse(bytes_of(out), 0)
}

///|
/// The text `fn` refuses `manifest` with.
fn manifest_text(manifest : PbMsg) -> String {
  let outcome : Result[Manifest, @types.DataError] = Ok(read_manifest(manifest)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a manifest that names no version is refused" {
  let empty = pb_message([])
  @test.assert_eq(
    manifest_text(empty),
    "Parse error: lance: a manifest that names no version",
  )
}

///|
test "a detached transaction's manifest is refused" {
  let detached = pb_message([(3, 0, DETACHED_BIT, Bytes::make(0, b'\x00'))])
  @test.assert_eq(
    manifest_text(detached),
    "Parse error: lance: a manifest of a detached transaction, which is never a current version",
  )
}

///|
test "a fragment tree, an overlay, an unknown flag and the refused flags are refused by name" {
  let tree = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (22, 2, 0UL, Bytes::make(0, b'\x00')),
  ])
  @test.assert_eq(
    manifest_text(tree),
    "Unsupported: lance: a dataset whose fragments live in a fragment tree",
  )
  let overlay_fragment = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (2, 2, 0UL, bytes_of([0x5A, 0x00])),
  ])
  @test.assert_eq(
    manifest_text(overlay_fragment),
    "Unsupported: lance: a fragment with a data overlay file",
  )
  let unknown_flag = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (9, 0, 1UL << 20, Bytes::make(0, b'\x00')),
  ])
  @test.assert_eq(
    manifest_text(unknown_flag),
    "Unsupported: lance: a dataset requiring the reader feature flag 2^20",
  )
  let overlay_flag = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (9, 0, 0x40UL, Bytes::make(0, b'\x00')),
  ])
  @test.assert_eq(
    manifest_text(overlay_flag),
    "Unsupported: lance: a dataset with data overlay files",
  )
  let tree_flag = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (9, 0, 0x1000UL, Bytes::make(0, b'\x00')),
  ])
  @test.assert_eq(
    manifest_text(tree_flag),
    "Unsupported: lance: a dataset whose fragments live in a fragment tree",
  )
  let blob_flag = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (9, 0, 0x4000UL, Bytes::make(0, b'\x00')),
  ])
  @test.assert_eq(
    manifest_text(blob_flag),
    "Unsupported: lance: a dataset with managed blobs",
  )
}

///|
test "the refused flags are the ones with a branch, and the read-past ones another" {
  @test.assert_eq(FLAGS_REFUSED, 0x5040UL)
  // The two sets must not overlap: a flag in both would be refused by its
  // number and silently read by every branch.
  @test.assert_eq(FLAGS_REFUSED & FLAGS_READ_PAST, 0UL)
  @test.assert_eq(FLAG_BASE_PATHS & (FLAGS_REFUSED | FLAGS_READ_PAST), 0UL)
}

///|
test "the flags without a manifest-wide refusal are read past" {
  // A mixed data file version (8), several base paths (4) and a data
  // file's object metadata (17): each is checked where it matters — the
  // first two per file — and none refuses the manifest itself.
  let read_past = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (9, 0, 0x100UL | 0x10UL | 0x20000UL, Bytes::make(0, b'\x00')),
  ])
  @test.assert_eq(manifest_text(read_past), "read")
}

///|
test "a data format other than lance, or a version not of the second format, is refused" {
  let parquet = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (
      15,
      2,
      0UL,
      bytes_of([0x0A, 0x07, 0x70, 0x61, 0x72, 0x71, 0x75, 0x65, 0x74]),
    ),
  ])
  @test.assert_eq(
    manifest_text(parquet),
    "Unsupported: lance: the data file format \"parquet\"",
  )
  let legacy = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (
      15,
      2,
      0UL,
      bytes_of([
        0x0A, 0x05, 0x6C, 0x61, 0x6E, 0x63, 0x65, 0x12, 0x03, 0x31, 0x2E, 0x30,
      ]),
    ),
  ])
  @test.assert_eq(
    manifest_text(legacy),
    "Unsupported: lance: a dataset of data format 1.0, where this reader reads 2.1 and 2.2",
  )
}

///|
test "a fragment that names no row count holds zero rows" {
  // Version 1, one fragment with an id and no physical_rows.
  let fragment = bytes_of([0x08, 0x07])
  let manifest = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (2, 2, 0UL, fragment),
  ])
  let read = read_manifest(manifest)
  @test.assert_eq(read.fragments.length(), 1)
  @test.assert_eq(read.fragments[0].id, 7L)
  @test.assert_eq(read.fragments[0].rows, 0L)
}

///|
test "a deletion file of a type the format does not define is refused" {
  let deletion = bytes_of([0x08, 0x02])
  let fragment = bytes_of([0x08, 0x01, 0x1A, deletion.length(), 0x08, 0x02])
  let manifest = pb_message([
    (3, 0, 1UL, Bytes::make(0, b'\x00')),
    (2, 2, 0UL, fragment),
  ])
  @test.assert_eq(
    manifest_text(manifest),
    "Unsupported: lance: a deletion file of type 2",
  )
}

///|
test "a base path id past the 32-bit range is refused" {
  let raw = pb_message([(7, 0, 0x100000000UL, Bytes::make(0, b'\x00'))])
  let outcome : Result[Int32?, @types.DataError] = Ok(base_id_of(raw, 7)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a base path id past 32 bits answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a file's base path id of 4294967296, outside the 32-bit range",
      )
  }
  @test.assert_eq(base_id_of(pb_message([]), 7), None)
  @test.assert_eq(
    base_id_of(pb_message([(7, 0, 3UL, Bytes::make(0, b'\x00'))]), 7),
    Some(3),
  )
}

///|
test "a data file's version numbers are 32-bit unsigned" {
  let data_file = bytes_of([0x20, 0x80, 0x80, 0x80, 0x80, 0x10])
  let units : Array[Int32] = [0x12, data_file.length()]
  for i = 0; i < data_file.length(); i = i + 1 {
    units.push(data_file[i].to_int())
  }
  let fragment = bytes_of(units)
  let outcome : Result[Array[DataFileDef], @types.DataError] = Ok(
    fragment_files(PbMsg::parse(fragment, 0)),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a file version past 32 bits answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the data file \"\"'s major version of 4294967296, outside the 32-bit range",
      )
  }
}

///|
test "an unsigned 32-bit field past its range is refused" {
  let outcome : Result[Int32, @types.DataError] = Ok(
    uint32_of(0x100000000UL, "a count"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a count past 32 bits answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a count of 4294967296, outside the 32-bit range",
      )
  }
}

///|
test "a row count past the reader's rows is refused" {
  let outcome : Result[Int64, @types.DataError] = Ok(
    row_count_of(2147483648UL, "a fragment of"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a fragment past the row budget answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a fragment of of 2147483648 rows",
      )
  }
}

///|
test "a manifest name is its version under one of two schemes" {
  @test.assert_eq(version_of_name("4.manifest"), Some(4UL))
  @test.assert_eq(version_of_name("18446744073709551614.manifest"), Some(1UL))
  @test.assert_eq(version_of_name("18446744073709551615.manifest"), Some(0UL))
  @test.assert_eq(version_of_name("d9223372036854775808.manifest"), None)
  @test.assert_eq(version_of_name("4.manifest-abc"), None)
  @test.assert_eq(version_of_name("readme.txt"), None)
  @test.assert_eq(version_of_name("99999999999999999999.manifest"), None)
  @test.assert_eq(version_of_name("123456789012345678901.manifest"), None)
}

///|
test "a string of digits spells a 64-bit number or none" {
  @test.assert_eq(digits_to_uint("18446744073709551615"), Some(U64_MAX))
  @test.assert_eq(digits_to_uint("18446744073709551616"), None)
  @test.assert_eq(digits_to_uint("00"), Some(0UL))
}

///|
test "a file path that does not lie inside the dataset is refused" {
  let paths : Array[String] = [
    "/abs", "a\\b", "a//b", "../up", "a/../b", "a/./b", "a/.", "a/..",
  ]
  for path in paths {
    let files : Array[(String, Bytes)] = [(path, Bytes::make(0, b'\x00'))]
    let outcome : Result[DirFiles, @types.DataError] = Ok(dir_files(files)) catch {
      e => Err(e)
    }
    match outcome {
      Ok(_) => fail("the path \{path} was taken")
      Err(error) =>
        @test.assert_eq(
          error.message(),
          "Parse error: lance: the file path \"\{path}\", which does not lie inside the dataset",
        )
    }
  }
  let files : Array[(String, Bytes)] = [
    ("./a/b.lance", Bytes::make(0, b'\x00')),
  ]
  let dir = dir_files(files)
  @test.assert_eq(dir.paths[0], "a/b.lance")
}

///|
/// A manifest file's bytes around one message body.
fn manifest_file(body : Bytes) -> Bytes {
  let out : Array[Int32] = [
    0,
    0,
    0,
    0,
    body.length() & 0xFF,
    (body.length() >> 8) & 0xFF,
    (body.length() >> 16) & 0xFF,
    (body.length() >> 24) & 0xFF,
  ]
  for i = 0; i < body.length(); i = i + 1 {
    out.push(body[i].to_int())
  }
  // The footer: position 4, major 0, minor 2, "LANC".
  for unit in [4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 76, 65, 78, 67] {
    out.push(unit)
  }
  bytes_of(out)
}

///|
test "a directory holding two naming schemes, or no manifest, is refused" {
  let mixed : Array[(String, Bytes)] = [
    ("_versions/1.manifest", Bytes::make(0, b'\x00')),
    ("_versions/18446744073709551615.manifest", Bytes::make(0, b'\x00')),
  ]
  let outcome : Result[Snapshot, @types.DataError] = Ok(snapshot_of(mixed)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("two naming schemes built a snapshot")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: _versions holds manifests under two naming schemes",
      )
  }
  let none : Array[(String, Bytes)] = []
  let outcome : Result[Snapshot, @types.DataError] = Ok(snapshot_of(none)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("no manifest built a snapshot")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: no manifest under _versions: the directory is not a Lance dataset",
      )
  }
}

///|
test "a manifest file that spells another version than it holds is refused" {
  let body = bytes_of([0x18, 0x02])
  let bytes = manifest_file(body)
  let files : Array[(String, Bytes)] = [("_versions/1.manifest", bytes)]
  let outcome : Result[Snapshot, @types.DataError] = Ok(snapshot_of(files)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a manifest of another version built a snapshot")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the manifest file spelling version 1 holds version 2",
      )
  }
}

///|
test "snapshot_of picks the greatest manifest version under one scheme" {
  let v1 = manifest_file(bytes_of([0x18, 1]))
  let v2 = manifest_file(bytes_of([0x18, 2]))
  let ascending : Array[(String, Bytes)] = [
    ("_versions/1.manifest", v1),
    ("_versions/2.manifest", v2),
  ]
  match (Ok(snapshot_of(ascending)) catch { e => Err(e) }) {
    Ok(snapshot) => @test.assert_eq(snapshot.manifest.version, 2UL)
    Err(_) => fail("a two-manifest dataset built no snapshot")
  }
  let descending : Array[(String, Bytes)] = [
    ("_versions/2.manifest", v2),
    ("_versions/1.manifest", v1),
  ]
  match (Ok(snapshot_of(descending)) catch { e => Err(e) }) {
    Ok(snapshot) => @test.assert_eq(snapshot.manifest.version, 2UL)
    Err(_) => fail("a descending two-manifest dataset built no snapshot")
  }
}
