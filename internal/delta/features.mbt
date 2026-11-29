// The protocol action: the reader and writer versions it needs and the
// table features it names. A reader's duties end at its reader version and
// the reader features the protocol lists; the writer features are the
// writers' own and are read past.

///|
/// The protocol action as the log spells it.
priv struct Protocol {
  min_reader : Int64
  min_writer : Int64
  /// The names in `readerFeatures`, or `None` when the action names none.
  reader_features : Array[String]?
  /// The names in `writerFeatures`, or `None` when the action names none.
  writer_features : Array[String]?
}

///|
/// The newest reader version this reader implements. Version 2 brought
/// column mapping, version 3 the reader features.
const READER_VERSIONS : Int64 = 3L

///|
/// Read the protocol action.
fn read_protocol(
  place : Where,
  action : Map[String, Json],
) -> Protocol raise @types.DataError {
  let readers = match opt_array(place, action, "readerFeatures") {
    Some(items) => Some(string_array(place, items, "readerFeatures"))
    None => None
  }
  let writers = match opt_array(place, action, "writerFeatures") {
    Some(items) => Some(string_array(place, items, "writerFeatures"))
    None => None
  }
  {
    min_reader: want_integer(place, action, "minReaderVersion"),
    min_writer: want_integer(place, action, "minWriterVersion"),
    reader_features: readers,
    writer_features: writers,
  }
}

///|
/// `true` for a feature the protocol lists for readers and writers alike —
/// one a reader must implement when the protocol names it. A name outside
/// this list is a writer's feature, or one this reader has never heard of;
/// either way it is the writers' own.
fn reader_writer_feature(name : String) -> Bool {
  match name {
    "columnMapping"
    | "deletionVectors"
    | "timestampNtz"
    | "timestampWithoutTimezone"
    | "timestampNanos"
    | "typeWidening"
    | "typeWidening-preview"
    | "v2Checkpoint"
    | "vacuumProtocolCheck"
    | "catalogManaged"
    | "catalogOwned-preview"
    | "variantType"
    | "variantType-preview"
    | "variantShredding"
    | "variantShredding-preview"
    | "adaptiveMetadata-preview"
    | "geospatial"
    | "parquetEncryption-dev" => true
    _ => false
  }
}

///|
/// `true` for a reader feature this reader carries: column mapping, by
/// name; deletion vectors, which the plan hands to the caller to decode;
/// and the vacuum protocol check, of which the protocol asks readers only
/// that they know it exists.
fn reader_feature_carried(name : String) -> Bool {
  match name {
    "columnMapping" | "deletionVectors" | "vacuumProtocolCheck" => true
    _ => false
  }
}

///|
/// The protocol holds together: its versions are positive, its feature
/// lists appear exactly where the protocol puts them — reader features with
/// reader version 3, writer features with writer version 7, and only then —
/// reader version 3 comes with writer version 7, and the two lists agree:
/// a reader feature is a writer feature too, and a feature readers must
/// implement is listed for readers wherever it is listed for writers. The
/// one exception is the name mapping listed for writers alone, which earlier
/// writers produced and a reader honours by the table's configuration.
fn check_protocol(
  place : Where,
  protocol : Protocol,
) -> Unit raise @types.DataError {
  if protocol.min_reader < 1 {
    raise place.bad(
      "the protocol names reader version \{protocol.min_reader}, which is below 1",
    )
  }
  if protocol.min_writer < 1 {
    raise place.bad(
      "the protocol names writer version \{protocol.min_writer}, which is below 1",
    )
  }
  let reader_three = protocol.min_reader == 3
  match (reader_three, protocol.reader_features) {
    (true, None) =>
      raise place.bad(
        "the protocol needs reader version 3 and names no readerFeatures",
      )
    (false, Some(_)) =>
      raise place.bad(
        "the protocol names readerFeatures without reader version 3",
      )
    _ => ()
  }
  let writer_seven = protocol.min_writer == 7
  match (writer_seven, protocol.writer_features) {
    (true, None) =>
      raise place.bad(
        "the protocol needs writer version 7 and names no writerFeatures",
      )
    (false, Some(_)) =>
      raise place.bad(
        "the protocol names writerFeatures without writer version 7",
      )
    _ => ()
  }
  match (protocol.reader_features, protocol.writer_features) {
    (Some(_), None) =>
      // Reader version 3 asks for the reader's list, and for writer version 7
      // — which asks for the writer's.
      raise place.bad(
        "the protocol needs reader version 3 with writer version \{protocol.min_writer}, where the protocol asks for 7",
      )
    (Some(readers), Some(writers)) => {
      for name in readers {
        if !writers.contains(name) {
          raise place.bad(
            "the protocol lists \"\{name}\" for readers and not for writers",
          )
        }
      }
      for name in writers {
        let orphan = reader_writer_feature(name) &&
          !readers.contains(name) &&
          name != "columnMapping"
        if orphan {
          raise place.bad(
            "the protocol lists \"\{name}\" for writers and not for readers",
          )
        }
      }
    }
    (None, Some(writers)) =>
      for name in writers {
        // Reader version 2 implies the name mapping; every other feature
        // readers must implement needs the reader's own list.
        if reader_writer_feature(name) &&
          !(protocol.min_reader == 2 && name == "columnMapping") {
          raise place.bad(
            "the protocol lists \"\{name}\" for writers with no readerFeatures to list it for readers",
          )
        }
      }
    (None, None) => ()
  }
}

///|
/// This reader implements the protocol's reader versions 1 to `READER_VERSIONS`
/// and the reader features `reader_feature_carried` names. Anything else
/// the protocol asks of its readers is refused by name.
fn check_reader_support(protocol : Protocol) -> Unit raise @types.DataError {
  if protocol.min_reader > READER_VERSIONS {
    raise cannot_carry(
      "the table needs reader version \{protocol.min_reader}, and this reader implements versions 1 to \{READER_VERSIONS}",
    )
  }
  match protocol.reader_features {
    Some(names) =>
      for name in names {
        if !reader_feature_carried(name) {
          raise cannot_carry(
            "the table needs the reader feature \"\{name}\", which this reader does not implement",
          )
        }
      }
    None => ()
  }
}
