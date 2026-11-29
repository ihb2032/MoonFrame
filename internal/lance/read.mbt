///|
/// One top-level field as the read keeps it: its node, its dtype, the
/// leaves under it, and the cells read so far.
priv struct ColumnPlan {
  node : Node
  dtype : @types.DataType
  leaves : Array[LeafChain]
  cells : Array[@types.Scalar]
}

///|
/// Where a leaf's column lies in a fragment: the data file, read, the
/// column's index in it, and the file's path for a refusal.
priv struct LeafColumn {
  file : DataFile
  index : Int32
  path : String
}

///|
/// The snapshot's rows as columns: the top-level fields the projection
/// keeps, in the manifest's order, and the count of rows no deletion file
/// marks. A type a field spells and no column holds is refused before a
/// row is read, so an empty dataset is refused the same as a full one.
fn read_snapshot(
  snapshot : Snapshot,
  projection : Array[String]?,
) -> (Array[(String, @series.Series)], Int32) raise @types.DataError {
  let manifest = snapshot.manifest
  let roots = field_tree(manifest.fields)
  let plans : Array[ColumnPlan] = []
  let mut named = 0
  for root in roots {
    let wanted = match projection {
      None => true
      Some(names) => names.contains(root.name)
    }
    if wanted {
      named = named + 1
      let leaves : Array[LeafChain] = []
      leaf_chains(root, [], "", leaves)
      plans.push({ node: root, dtype: root.dtype(""), leaves, cells: [], })
    }
  }
  if projection is Some(_) && named == 0 {
    raise refused_operation("the projection names no column of the dataset")
  }
  // The cells the snapshot names in its columns, before any is built: a
  // constant page names rows in no bytes at all, so the manifest's counts
  // are the only warning. The cells of nested items are spent as they are
  // built.
  let mut cells = 0L
  for fragment in manifest.fragments {
    cells = cells + fragment.rows * plans.length().to_int64()
  }
  if cells > MAX_CELLS {
    raise malformed(
      "the dataset: \{cells} cells over \{plans.length()} columns, past the reader's budget of \{MAX_CELLS}",
    )
  }
  let budget = Budget::{ left: MAX_CELLS, }
  let mut total = 0L
  for fragment in manifest.fragments {
    total = total + fragment.rows
    if plans.length() == 0 {
      continue
    }
    let deleted = deleted_rows(snapshot.dir, fragment)
    let files : Array[DataFile?] = []
    for _ in fragment.files {
      files.push(None)
    }
    for plan in plans {
      append_fragment(
        plan,
        fragment,
        files,
        snapshot.dir,
        deleted,
        budget,
        manifest.fields,
      )
    }
    let mut gone = 0L
    for row in deleted {
      if row {
        gone = gone + 1L
      }
    }
    total = total - gone
  }
  if total > MAX_ROWS {
    raise malformed("a dataset of \{total} rows")
  }
  let out : Array[(String, @series.Series)] = []
  for plan in plans {
    out.push(
      (
        plan.node.name,
        @series.Series::from_scalars(
          plan.node.name,
          plan.cells,
          dtype=plan.dtype,
        ),
      ),
    )
  }
  (out, total.to_int())
}

///|
/// The rows of one top-level field in one fragment, appended to the
/// plan's cells less the deleted ones: a range at a time, the ranges cut
/// where any page of any of the field's leaves starts or ends, so that in
/// each range every leaf has exactly one page.
fn append_fragment(
  plan : ColumnPlan,
  fragment : FragmentDef,
  files : Array[DataFile?],
  dir : DirFiles,
  deleted : Array[Bool],
  budget : Budget,
  schema : Array[FieldDef],
) -> Unit raise @types.DataError {
  if fragment.rows == 0L {
    return
  }
  let columns : Array[LeafColumn?] = []
  let bounds : Array[Int64] = [0L, fragment.rows]
  for chain in plan.leaves {
    columns.push(column_of(chain, fragment, files, dir, bounds, schema))
  }
  sort_bounds(bounds)
  for i = 0; i + 1 < bounds.length(); i = i + 1 {
    let from = bounds[i]
    let to = bounds[i + 1]
    let states : Array[LeafState] = []
    for k, chain in plan.leaves {
      if columns[k] is Some(column) {
        let pages = column.file.columns[column.index].pages
        let page = page_covering(
          pages,
          from,
          to,
          column.path,
          chain.row_scale(),
        )
        states.push(
          leaf_state(
            chain,
            decode_page(
              page,
              chain.physical(),
              chain.items(),
              chain.key_width(),
            ),
          ),
        )
      }
    }
    let count = (to - from).to_int()
    let cells = take(plan.node, count, 0, states, "", budget)
    let first = from.to_int()
    for row = first; row < to.to_int(); row = row + 1 {
      if deleted.length() == 0 || !deleted[row] {
        plan.cells.push(cells[row - first])
      }
    }
  }
}

///|
/// The bounds in increasing order, each once.
fn sort_bounds(bounds : Array[Int64]) -> Unit {
  for i = 1; i < bounds.length(); i = i + 1 {
    let value = bounds[i]
    let mut j = i - 1
    while j >= 0 && bounds[j] > value {
      bounds[j + 1] = bounds[j]
      j = j - 1
    }
    bounds[j + 1] = value
  }
  let mut kept = 0
  for i = 0; i < bounds.length(); i = i + 1 {
    if kept == 0 || bounds[i] != bounds[kept - 1] {
      bounds[kept] = bounds[i]
      kept = kept + 1
    }
  }
  let mut extra = bounds.length() - kept
  while extra > 0 {
    ignore(bounds.pop())
    extra = extra - 1
  }
}

///|
/// Where a leaf's column lies in a fragment: `None` when no file of the
/// fragment carries the field. The file is read once, on the first leaf
/// that asks for it, and must hold the fragment's rows. The starts and
/// ends of the column's pages are added to `bounds`.
fn column_of(
  chain : LeafChain,
  fragment : FragmentDef,
  files : Array[DataFile?],
  dir : DirFiles,
  bounds : Array[Int64],
  schema : Array[FieldDef],
) -> LeafColumn? raise @types.DataError {
  let id = chain.node.field_id
  for i, def in fragment.files {
    for k, field_id in def.field_ids {
      if field_id == id {
        let path = "data/\{def.path}"
        let index = def.columns[k]
        if index < 0 {
          raise malformed(
            "the data file \"\{path}\": the field \"\{chain.path}\" names no column",
          )
        }
        if def.base_id is Some(_) {
          raise cannot_carry(
            "the data file \"\{path}\": it hangs under another base path, which the dataset's directory does not hold",
          )
        }
        let file = match files[i] {
          Some(file) => file
          None => {
            let bytes = match dir.find(path) {
              Some(bytes) => bytes
              None =>
                raise malformed(
                  "the data file \"\{path}\", which the directory does not hold",
                )
            }
            let file = read_data_file(bytes, path, def, schema)
            if file.rows != fragment.rows {
              raise malformed(
                "the data file \"\{path}\": \{file.rows} rows where its fragment holds \{fragment.rows}",
              )
            }
            files[i] = Some(file)
            file
          }
        }
        for page in file.columns[index].pages {
          let span = page_rows(page, chain.row_scale())
          bounds.push(page.first_row)
          bounds.push(page.first_row + span)
        }
        return Some({ file, index, path, })
      }
    }
  }
  // No file of the fragment carries the leaf, and its cells read as null
  // — unless a file carries one of the fields that hold it: a struct packed
  // into one column, which this reader does not carry.
  for i = 1; i < chain.chain.length(); i = i + 1 {
    let holder = chain.chain[i]
    for def in fragment.files {
      for k, field_id in def.field_ids {
        if field_id == holder.field_id && def.columns[k] >= 0 {
          raise cannot_carry(
            "column \"\{holder.name}\": a struct packed into one column, which this reader does not carry",
          )
        }
      }
    }
  }
  None
}

///|
/// The page of a column that holds every row from `from` up to `to`: a
/// column whose pages are in row order has exactly one such page, or the
/// column does not hold together. The page must start at `from`, since the
/// decoder consumes its slots from the page's first row: a page cut at an
/// earlier row — one column's pages beginning where another's do not — is
/// refused rather than read from the wrong row.
fn page_covering(
  pages : Array[PageDef],
  from : Int64,
  to : Int64,
  path : String,
  scale : Int64,
) -> PageDef raise @types.DataError {
  for page in pages {
    if page.first_row > from {
      break
    }
    let end = page.first_row + page_rows(page, scale)
    if page.first_row == from && end >= to {
      return page
    }
    if end >= to {
      raise cannot_carry(
        "the data file \"\{path}\": a page starting at row \{page.first_row} where row \{from} is due, with page boundaries that do not line up between columns",
      )
    }
  }
  raise malformed(
    "the data file \"\{path}\": no page holds rows \{from} to \{to}",
  )
}

///|
/// Which rows of a fragment its deletion file marks: one boolean per row.
/// The file is looked up by the name the format gives it; a row it marks
/// past the fragment's rows is refused. How many rows the manifest says
/// it marks is read past — the file itself is the count.
fn deleted_rows(
  dir : DirFiles,
  fragment : FragmentDef,
) -> Array[Bool] raise @types.DataError {
  let deletion = match fragment.deletion {
    None => return []
    Some(deletion) => deletion
  }
  if deletion.base_id is Some(_) {
    raise cannot_carry(
      "the deletion file of fragment \{fragment.id}: it hangs under another base path, which the dataset's directory does not hold",
    )
  }
  let extension = if deletion.bitmap { "bin" } else { "arrow" }
  let path = "_deletions/\{fragment.id}-\{deletion.read_version}-\{deletion.id}.\{extension}"
  let bytes = match dir.find(path) {
    Some(bytes) => bytes
    None =>
      raise malformed(
        "the deletion file \"\{path}\", which the directory does not hold",
      )
  }
  let rows = if deletion.bitmap {
    roaring_members(bytes, path, fragment.rows)
  } else {
    arrow_deletion_rows(bytes, path, fragment.rows)
  }
  let deleted : Array[Bool] = []
  for _ in 0..<fragment.rows.to_int() {
    deleted.push(false)
  }
  for row in rows {
    if row < 0L || row >= fragment.rows {
      raise malformed(
        "the deletion file \"\{path}\": row \{row} of a fragment of \{fragment.rows} rows",
      )
    }
    deleted[row.to_int()] = true
  }
  deleted
}
