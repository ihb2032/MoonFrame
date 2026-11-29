// The dataset — a directory of a versioned manifest, the data files its
// fragments name and the deletion files that mark rows gone — read into
// columns: the directory's current version found among its files, the
// manifest's fields mapped to dtypes by the logical types they spell, and
// every page of every column decoded from its layout and its encodings.

///|
/// Every column of a dataset's current snapshot, with its row count.
/// `files` is the dataset directory's files: a table-relative path with
/// `/` separators, and its bytes.
///
/// The columns come in the manifest's order, named as the manifest names
/// them, and the rows in the fragments' order — a fragment's rows, less
/// the ones its deletion file marks, then the next fragment's. A field no
/// data file of a fragment carries reads as null in that fragment's rows.
/// `projection` keeps only the top-level fields it names, in the
/// manifest's order; a name the manifest does not carry builds no column.
///
/// Raises `ParseError` (`Message`) for a directory that does not hold
/// together: no manifest under `_versions`, two naming schemes in one
/// directory, a manifest file without its magic or with a message shorter
/// than its length prefix, a data file without its footer, a page whose
/// buffers end before its encodings need, a stream that does not decode,
/// a level or an offset outside its range, a file the manifest names and
/// the directory lacks, a deletion file that is not one. Raises
/// `Unsupported` for what the format allows and this reader does not
/// carry: a data file of format 2.0 or 2.3, a reader feature flag past
/// those this reader knows, a fragment tree, an overlay, a logical type
/// this reader does not carry, a page encoding it does not decode, a cell
/// past what its dtype holds. Raises `InvalidOperation` when `projection`
/// names no field of the manifest.
pub fn lance_read_frame(
  files : Array[(String, Bytes)],
  projection? : Array[String],
) -> (Array[(String, @series.Series)], Int32) raise @types.DataError {
  let snapshot = snapshot_of(files.copy())
  read_snapshot(snapshot, projection)
}
