///|
/// One field of the manifest's schema: its id, the id of the field that
/// contains it (`-1` for a top-level field), its name and the logical type
/// it spells.
priv struct FieldDef {
  id : Int32
  parent : Int32
  name : String
  logical : String
}

///|
/// A data file a fragment names: its path under `data/`, the ids of the
/// fields its columns hold beside the column index of each (`-1` for a
/// field that is no column), the file format it was written with, and the
/// base path it hangs under, when it is not the dataset's own.
priv struct DataFileDef {
  path : String
  field_ids : Array[Int32]
  columns : Array[Int32]
  major : Int32
  minor : Int32
  base_id : Int32?
}

///|
/// The deletion file of a fragment: its type (an Arrow file or a bitmap),
/// the version it was built from, the id that tells it from its
/// predecessors, and the base path it hangs under, when it is not the
/// dataset's own.
priv struct DeletionDef {
  bitmap : Bool
  read_version : UInt64
  id : UInt64
  base_id : Int32?
}

///|
/// One fragment of the snapshot: its id, how many rows its files hold, the
/// files, and the deletion file when it has one.
priv struct FragmentDef {
  id : Int64
  rows : Int64
  files : Array[DataFileDef]
  deletion : DeletionDef?
}

///|
/// The manifest of the snapshot: its version, its schema, and its fragments
/// (reader feature flags are validated when reading the manifest).
priv struct Manifest {
  version : UInt64
  fields : Array[FieldDef]
  fragments : Array[FragmentDef]
}

///|
/// The top bit of a version: set, it marks a detached transaction, which
/// is never a dataset's current version.
const DETACHED_BIT : UInt64 = 0x8000000000000000UL

///|
/// The largest number 64 bits hold.
const U64_MAX : UInt64 = 0xFFFFFFFFFFFFFFFFUL

///|
/// The reader feature flags this reader reads past, since a scan of the
/// values never touches what they name: the deprecated second-format flag
/// (2), a table config (3), a disabled transaction file (5), indices with
/// carried columns (7), mixed data file versions (8), fragment reuse
/// (9, 10), row lineage held in hidden columns of a data file (11),
/// independent carried columns (13), a writer's field-id high-water mark
/// (15), statistics seeds a data file carries (16) and a data file's
/// object metadata (17) — each number a power of two.
const FLAGS_READ_PAST : UInt64 = 0x3AFACUL

///|
/// The reader feature flags this reader carries by reading what they name:
/// deletion files (0) and stable row ids (1), which sit in the manifest.
const FLAGS_CARRIED : UInt64 = 0x3UL

///|
/// The reader feature flag of several base paths, which this reader
/// accepts only while every file of the snapshot hangs under the
/// dataset's own: each file's base path id is checked as the file is
/// reached, so the flag alone is no refusal — but a file that names
/// another base path is one.
const FLAG_BASE_PATHS : UInt64 = 0x10UL

///|
/// The reader feature flags this reader refuses: data overlay files (6),
/// a fragment tree (12) and managed blobs (14).
const FLAGS_REFUSED : UInt64 = 0x5040UL

///|
/// The version a manifest file's name spells under the first naming
/// scheme, `_versions/{version}.manifest`, and under the second,
/// `_versions/{u64::MAX - version:020}.manifest`; `None` for a name that
/// spells none: a detached transaction's, a temporary file's, a hint's.
fn version_of_name(name : String) -> UInt64? {
  if !name.has_suffix(".manifest") {
    return None
  }
  let digits = name[:name.length() - 9].to_owned()
  if !all_digits(digits) || digits.length() > 20 {
    return None
  }
  let number = match digits_to_uint(digits) {
    Some(number) => number
    None => return None
  }
  if digits.length() == 20 {
    // The second scheme: a twenty-digit number counting down from the
    // largest a 64-bit integer holds.
    Some(U64_MAX - number)
  } else {
    Some(number)
  }
}

///|
/// The number a string of digits spells, `None` when it spells none that
/// fits 64 bits.
fn digits_to_uint(digits : String) -> UInt64? {
  let mut value = 0UL
  for i = 0; i < digits.length(); i = i + 1 {
    let digit = (digits[i].to_int() - 48).to_uint64()
    if value > (U64_MAX - digit) / 10UL {
      return None
    }
    value = value * 10UL + digit
  }
  Some(value)
}

///|
/// The dataset directory's files by path.
priv struct DirFiles {
  paths : Array[String]
  contents : Array[Bytes]
}

///|
/// The bytes of the file at `path`, when the directory holds it.
fn DirFiles::find(self : DirFiles, path : String) -> Bytes? {
  for i, stored in self.paths {
    if stored == path {
      return Some(self.contents[i])
    }
  }
  None
}

///|
/// The directory's files as `files` spells them, every path relative to
/// the dataset and cut by `/`; `files` is the caller's and is copied here.
fn dir_files(files : Array[(String, Bytes)]) -> DirFiles raise @types.DataError {
  let paths : Array[String] = []
  let contents : Array[Bytes] = []
  for entry in files.copy() {
    let (path, bytes) = entry
    let name = if path.has_prefix("./") { path[2:].to_owned() } else { path }
    if name.has_prefix("/") ||
      name.contains("\\") ||
      name.contains("//") ||
      name.has_prefix("../") ||
      name.contains("/../") ||
      name.contains("/./") ||
      name.has_suffix("/.") ||
      name.has_suffix("/..") {
      raise malformed(
        "the file path \"\{path}\", which does not lie inside the dataset",
      )
    }
    paths.push(name)
    contents.push(bytes)
  }
  { paths, contents, }
}

///|
/// The manifest message of a manifest file: a transaction and an index
/// section may precede it, each length-prefixed and both stepped over;
/// the message sits under a four-byte length at the position its footer
/// names, and the footer is sixteen bytes — that position, the format's
/// major and minor numbers and the magic.
fn manifest_message(bytes : Bytes) -> PbMsg raise @types.DataError {
  let size = bytes.length()
  if size < 20 {
    raise malformed("a manifest file of \{size} bytes, shorter than its footer")
  }
  if uint_at(bytes, size - 4, 4) != 0x434E414CUL {
    raise malformed("a manifest file that does not end with the magic")
  }
  let footer = size - 16
  let position = uint_at(bytes, footer, 8)
  if position < 4 || position > (footer - 4).to_uint64() {
    raise malformed("a manifest at byte \{position}, outside its file")
  }
  let at = position.to_int()
  let declared = uint_at(bytes, at, 4)
  if declared != (footer - at - 4).to_uint64() {
    raise malformed(
      "a manifest message of \{declared} bytes in a file that holds \{footer - at - 4}",
    )
  }
  PbMsg::parse(view(bytes, at + 4, footer), 0)
}

///|
/// A 32-bit integer field as it was written: a negative one arrives as a
/// sign-extended varint.
fn int32_of(varint : UInt64, what : String) -> Int32 raise @types.DataError {
  if varint <= 0x7FFFFFFFUL {
    varint.to_int()
  } else if varint >= 0xFFFFFFFF80000000UL {
    varint.reinterpret_as_int64().to_int()
  } else {
    raise malformed("\{what} of \{varint}, outside the 32-bit range")
  }
}

///|
/// An unsigned 32-bit integer field.
fn uint32_of(varint : UInt64, what : String) -> Int32 raise @types.DataError {
  if varint > 0xFFFFFFFFUL {
    raise malformed("\{what} of \{varint}, outside the 32-bit range")
  }
  varint.to_int()
}

///|
/// A count that must fit the rows a fragment holds.
fn row_count_of(varint : UInt64, what : String) -> Int64 raise @types.DataError {
  if varint > MAX_ROWS.reinterpret_as_uint64() {
    raise malformed("\{what} of \{varint} rows")
  }
  varint.reinterpret_as_int64()
}

///|
/// The fields of the manifest's schema, in its order.
fn manifest_fields(msg : PbMsg) -> Array[FieldDef] raise @types.DataError {
  let out : Array[FieldDef] = []
  for raw in msg.subs(1, 1) {
    let id = match raw.varint(3) {
      Some(id) => int32_of(id, "a field id")
      None => 0
    }
    let parent = match raw.varint(4) {
      Some(parent) => int32_of(parent, "a field's parent id")
      None => 0
    }
    out.push({ id, parent, name: raw.text(2), logical: raw.text(5), })
  }
  out
}

///|
/// The base path a file hangs under, `None` for the dataset's own.
fn base_id_of(raw : PbMsg, num : Int32) -> Int32? raise @types.DataError {
  match raw.varint(num) {
    Some(base) => Some(uint32_of(base, "a file's base path id"))
    None => None
  }
}

///|
/// The data files of a fragment, in its order; a file whose field ids and
/// column indices do not run in parallel is refused.
fn fragment_files(msg : PbMsg) -> Array[DataFileDef] raise @types.DataError {
  let out : Array[DataFileDef] = []
  for raw in msg.subs(2, 2) {
    let field_ids : Array[Int32] = []
    for id in raw.varints(2) {
      field_ids.push(int32_of(id, "a data file's field id"))
    }
    let columns : Array[Int32] = []
    for index in raw.varints(3) {
      columns.push(int32_of(index, "a data file's column index"))
    }
    let path = raw.text(1)
    if field_ids.length() != columns.length() {
      raise malformed(
        "the data file \"\{path}\": \{field_ids.length()} field ids beside \{columns.length()} column indices",
      )
    }
    let major = uint32_of(
      raw.varint(4).unwrap_or(0UL),
      "the data file \"\{path}\"'s major version",
    )
    let minor = uint32_of(
      raw.varint(5).unwrap_or(0UL),
      "the data file \"\{path}\"'s minor version",
    )
    out.push({
      path,
      field_ids,
      columns,
      major,
      minor,
      base_id: base_id_of(raw, 7),
    })
  }
  out
}

///|
/// The fragment's deletion file, when it carries one.
fn fragment_deletion(msg : PbMsg) -> DeletionDef? raise @types.DataError {
  let raw = msg.sub(3, 2)
  let raw = match raw {
    Some(raw) => raw
    None => return None
  }
  let type_code = raw.varint(1).unwrap_or(0UL)
  if type_code > 1UL {
    raise cannot_carry("a deletion file of type \{type_code}")
  }
  Some({
    bitmap: type_code == 1UL,
    read_version: raw.varint(2).unwrap_or(0UL),
    id: raw.varint(3).unwrap_or(0UL),
    base_id: base_id_of(raw, 7),
  })
}

///|
/// The manifest message as the snapshot it describes.
fn read_manifest(msg : PbMsg) -> Manifest raise @types.DataError {
  let version = match msg.varint(3) {
    Some(version) => version
    None => raise malformed("a manifest that names no version")
  }
  if (version & DETACHED_BIT) != 0UL {
    raise malformed(
      "a manifest of a detached transaction, which is never a current version",
    )
  }
  if msg.has(22) {
    raise cannot_carry("a dataset whose fragments live in a fragment tree")
  }
  // The format names one file format for data files, and the version every
  // one of them is written in unless a file says otherwise; a manifest of
  // no fragments names none. A version outside the second format's is the
  // legacy layout, which this reader does not carry.
  let format = msg.sub(15, 1)
  if format is Some(named) {
    let file_format = named.text(1)
    if file_format != "lance" && file_format != "" {
      raise cannot_carry("the data file format \"\{file_format}\"")
    }
    let file_version = named.text(2)
    if file_version != "" && !file_version.has_prefix("2.") {
      raise cannot_carry(
        "a dataset of data format \{file_version}, where this reader reads 2.1 and 2.2",
      )
    }
  }
  let fields = manifest_fields(msg)
  let fragments : Array[FragmentDef] = []
  for raw in msg.subs(2, 1) {
    if raw.has(11) {
      raise cannot_carry("a fragment with a data overlay file")
    }
    let files = fragment_files(raw)
    let rows = match raw.varint(4) {
      Some(rows) => row_count_of(rows, "a fragment of")
      None => 0L
    }
    fragments.push({
      id: raw.varint(1).unwrap_or(0UL).reinterpret_as_int64(),
      rows,
      files,
      deletion: fragment_deletion(raw),
    })
  }
  let reader_flags = msg.varint(9).unwrap_or(0UL)
  let refused = reader_flags & FLAGS_REFUSED
  let known = FLAGS_CARRIED | FLAGS_READ_PAST | FLAGS_REFUSED | FLAG_BASE_PATHS
  let unknown = reader_flags & known.lnot()
  if unknown != 0UL {
    let mut bit = 0
    while bit < 64 && ((unknown >> bit) & 1UL) == 0UL {
      bit = bit + 1
    }
    raise cannot_carry("a dataset requiring the reader feature flag 2^\{bit}")
  }
  if (refused & 0x40UL) != 0UL {
    raise cannot_carry("a dataset with data overlay files")
  }
  if (refused & 0x1000UL) != 0UL {
    raise cannot_carry("a dataset whose fragments live in a fragment tree")
  }
  if (refused & 0x4000UL) != 0UL {
    raise cannot_carry("a dataset with managed blobs")
  }
  { version, fields, fragments, }
}

///|
/// The snapshot a directory's files describe: its manifest and the files.
priv struct Snapshot {
  manifest : Manifest
  dir : DirFiles
}

///|
/// The dataset's current snapshot: the greatest version among the manifest
/// files under `_versions` — detached transactions', staged files',
/// temporary files' and the hint's names spell none — under one naming
/// scheme only, read from the manifest file that spells it.
fn snapshot_of(
  files : Array[(String, Bytes)],
) -> Snapshot raise @types.DataError {
  let dir = dir_files(files)
  let mut best = 0UL
  let mut found = false
  let mut second_scheme = false
  let mut mixed = false
  for path in dir.paths {
    if !path.has_prefix("_versions/") || path[10:].to_owned().contains("/") {
      continue
    }
    let version = version_of_name(path[10:].to_owned())
    let version = match version {
      Some(version) => version
      None => continue
    }
    let second = path[10:].to_owned().length() == 29
    if found && second != second_scheme {
      mixed = true
    }
    if !found {
      second_scheme = second
      best = version
      found = true
    } else if version > best {
      best = version
    }
  }
  if mixed {
    raise malformed("_versions holds manifests under two naming schemes")
  }
  if !found {
    raise malformed(
      "no manifest under _versions: the directory is not a Lance dataset",
    )
  }
  let version = best
  let mut found_at = 0
  for i, stored in dir.paths {
    if stored.has_prefix("_versions/") &&
      version_of_name(stored[10:].to_owned()) == Some(version) {
      found_at = i
    }
  }
  // A version was found above, so one path spells it.
  let bytes = dir.contents[found_at]
  let manifest = read_manifest(manifest_message(bytes))
  if manifest.version != version {
    raise malformed(
      "the manifest file spelling version \{version} holds version \{manifest.version}",
    )
  }
  { manifest, dir, }
}
