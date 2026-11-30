// The replay of the log: the commits in ascending version order, each line
// an action, applied to a state that ends as the plan. The actions within a
// commit do not apply in order, so a commit's file actions are read whole
// first and applied after — its removes before its adds — while the protocol
// and the metadata of the latest commit that names them win.

///|
/// The table's state while the log replays.
priv struct Replay {
  mut protocol : Protocol?
  mut meta : Meta?
  /// The files of the table, each where the log placed it and — when added
  /// again while present — with its latest information; `None` where a
  /// remove took one.
  files : Array[DeltaFile?]
  /// Where each present file sits in `files`, by its path.
  places : Map[String, Int32]
}

///|
/// Which of a commit's once-only actions it has named.
priv struct Seen {
  mut meta : Bool
  mut protocol : Bool
}

///|
/// A commit's file actions, read whole before any is applied: the files
/// that leave the table and the files that join it.
priv struct FileActions {
  removed : Array[String]
  added : Array[DeltaFile]
}

///|
/// The commits spell one log: the first is version 0 and each follows the
/// one before. A log that starts later had its earlier commits cleaned up
/// behind a checkpoint, and is refused by name — this reader reads no
/// checkpoint; a version out of turn is a commit missing from the log.
fn check_versions(commits : Array[DeltaCommit]) -> Unit raise @types.DataError {
  let count = commits.length()
  if count == 0 {
    raise cannot_carry(
      "the log holds no commit: this reader reads a log from version 0 and reads no checkpoint",
    )
  }
  let first = commits[0].version
  if first != 0 {
    raise cannot_carry(
      "the log starts at version \{first}: this reader reads a log from version 0 and reads no checkpoint",
    )
  }
  for i in 1..<count {
    let before = commits[i - 1].version
    let version = commits[i].version
    if version != before + 1 {
      raise malformed(
        "commit \{i} is version \{version} where \{before + 1} follows \{before}: a log's versions run one after the other",
      )
    }
  }
}

///|
/// The commit's text. The bytes must be well-formed UTF-8; a byte that is
/// not refuses the commit, naming the byte and the line it lies on.
fn decode_commit(
  version : Int64,
  bytes : Bytes,
) -> String raise @types.DataError {
  @utf8.decode(bytes) catch {
    @utf8.Malformed(rest) => {
      let at = bytes.length() - rest.length()
      let mut line = 1
      for i in 0..<at {
        if bytes[i] == b'\n' {
          line = line + 1
        }
      }
      let place = Where::{ version, line, }
      raise place.bad("the text is not well-formed UTF-8 at byte \{at}")
    }
  }
}

///|
/// One line of a commit as JSON. The depth bound is checked before the
/// parser is called, so its own refusal of a nesting it cannot read is
/// never met; a number keeps the text it was written with.
#warnings("-deprecated")
fn parse_line(place : Where, line : StringView) -> Json raise @types.DataError {
  let text = line.to_owned()
  if nesting_past(text, JSON_MAX_DEPTH) {
    raise place.bad("the line nests deeper than \{JSON_MAX_DEPTH} brackets")
  }
  @json.parse(line, max_nesting_depth=JSON_MAX_DEPTH, preserve_number_repr=true) catch {
    err => raise place.bad("the line is not JSON: \{json_fault(err)}")
  }
}

///|
/// Apply one line's action. The file actions of the commit are collected,
/// the rest is applied as it is read.
fn apply_action(
  state : Replay,
  files : FileActions,
  seen : Seen,
  place : Where,
  action : Map[String, Json],
) -> Unit raise @types.DataError {
  let count = action.length()
  if count != 1 {
    raise place.bad(
      "the line names \{count} actions, where each line of a commit names one",
    )
  }
  for name, value in action {
    if name == UNBACKFILLED_ADDS {
      raise cannot_carry(
        "\{place.at()}the addFiles action stands for files no commit added, and this reader does not replay it",
      )
    }
    if !shaped(name) {
      continue
    }
    match value {
      Object(inner) =>
        if name == "add" {
          files.added.push(read_add(place, inner))
        } else if name == "remove" {
          files.removed.push(read_remove(place, inner))
        } else if name == "metaData" {
          if seen.meta {
            raise place.bad("the commit names a second metaData action")
          }
          seen.meta = true
          state.meta = Some(read_meta(place, inner))
        } else if name == "protocol" {
          if seen.protocol {
            raise place.bad("the commit names a second protocol action")
          }
          seen.protocol = true
          let protocol = read_protocol(place, inner)
          check_protocol(place, protocol)
          state.protocol = Some(protocol)
        } else {
          read_past(place, name, inner)
        }
      other =>
        raise place.bad("the \{name} action is \{shape(other)}, not an object")
    }
  }
}

///|
/// Replay one commit: every line is read, then its removes are applied
/// before its adds, so a file the commit both removes and adds leaves with
/// its old information and joins with its new.
fn replay_commit(
  state : Replay,
  commit : DeltaCommit,
) -> Unit raise @types.DataError {
  let text = decode_commit(commit.version, commit.bytes)
  let files = FileActions::{ removed: [], added: [], }
  let seen = Seen::{ meta: false, protocol: false, }
  let mut number = 0
  for line in text.split("\n") {
    number = number + 1
    if line.is_blank() {
      continue
    }
    let place = Where::{ version: commit.version, line: number, }
    match parse_line(place, line) {
      Object(action) => apply_action(state, files, seen, place, action)
      other =>
        raise place.bad("the line is \{shape(other)}, not an action object")
    }
  }
  for path in files.removed {
    match state.places.remove_and_get(path) {
      Some(place) => state.files[place] = None
      None => ()
    }
  }
  for file in files.added {
    match state.places.get(file.path) {
      Some(place) => state.files[place] = Some(file)
      None => {
        state.files.push(Some(file))
        state.places[file.path] = state.files.length() - 1
      }
    }
  }
}

///|
/// The plan the replayed log spells: the files compacted, their partition
/// values put in the plan's order, and the table's reader requirements
/// checked against what this reader implements.
fn finish(state : Replay, version : Int64) -> DeltaPlan raise @types.DataError {
  let meta = match state.meta {
    Some(latest) => latest
    None =>
      raise malformed(
        "the log names no metaData action, so the table has no schema",
      )
  }
  let protocol = match state.protocol {
    Some(latest) => latest
    None => raise malformed("the log names no protocol action")
  }
  check_reader_support(protocol)
  let files : Array[DeltaFile] = []
  for slot in state.files {
    match slot {
      Some(file) =>
        files.push({ ..file, partition_values: ordered_values(file, meta), })
      None => ()
    }
  }
  {
    version,
    fields: meta.fields,
    field_ids: meta.field_ids,
    partition_columns: meta.partition_columns,
    physical_names: meta.physical_names,
    mapped: meta.mapped,
    files,
  }
}

///|
/// The snapshot the commits spell, taken in ascending version order. The
/// caller's array is read, not kept.
///
/// Raises `DataError`:
/// - `Unsupported` when the log holds no commit or does not start at
///   version 0 — a log a checkpoint carries, which this reader does not
///   read — for the `addFiles` action, for a path outside the table
///   (absolute, or with a `..` segment), for a table whose data files are
///   not parquet, for a reader version past 3 or a reader feature this
///   reader does not implement, for the column mapping by id, for a column
///   of a type this reader does not carry, and for a deletion vector under
///   an absolute path — each by name;
/// - `ParseError` when the versions do not run one after the other, when a
///   commit's text is not well-formed UTF-8, when a line is not JSON, is
///   not an object naming one action, or names an action whose members are
///   missing or of the wrong shape, when a path's percent escapes are
///   malformed, when the protocol does not hold together, when the log
///   names no protocol or no metaData action, and when a deletion vector's
///   descriptor is malformed.
pub fn read_delta_log(
  commits : Array[DeltaCommit],
) -> DeltaPlan raise @types.DataError {
  check_versions(commits)
  let state = Replay::{
    protocol: None,
    meta: None,
    files: [],
    places: Map([]),
  }
  for commit in commits {
    replay_commit(state, commit)
  }
  finish(state, commits[commits.length() - 1].version)
}
