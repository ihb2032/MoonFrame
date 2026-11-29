///|
/// The sections of one mini-block chunk: how many level entries its header
/// names, its two level buffers and the buffers of its values.
priv struct ChunkParts {
  declared : Int32
  rep : Bytes
  def : Bytes
  buffers : Array[Bytes]
}

///|
/// `at` rounded up to the next multiple of eight, counted from the
/// chunk's `start`.
fn aligned(start : Int32, at : Int32) -> Int32 {
  let offset = at - start
  start + ((offset + 7) & -8)
}

///|
/// A mini-block chunk at `start` of the data buffer, `size` bytes long: a
/// count of level entries — its count of entries in a chunk that has level
/// buffers, zero in one that has none —, the sizes of the two level
/// buffers, the sizes of the value buffers — 16-bit, or 32-bit on a large
/// chunk — every section padded to eight bytes. A chunk whose sections run
/// past it, or leave bytes behind, is refused.
fn parse_chunk(
  data : Bytes,
  start : Int32,
  size : Int32,
  has_rep : Bool,
  has_def : Bool,
  num_buffers : Int32,
  large : Bool,
) -> ChunkParts raise @types.DataError {
  let end = start + size
  let mut at = start
  if end - at < 2 {
    raise malformed(
      "a mini-block chunk of \{size} bytes, shorter than its level count",
    )
  }
  let declared = uint_at(data, at, 2)
  at = at + 2
  if !(has_rep || has_def) && declared != 0UL {
    raise malformed(
      "a mini-block chunk declaring \{declared} levels and holding no level buffer",
    )
  }
  let mut rep_size = 0
  if has_rep {
    if end - at < 2 {
      raise malformed(
        "a mini-block chunk that ends before its repetition buffer's size",
      )
    }
    rep_size = uint_at(data, at, 2).to_int()
    at = at + 2
  }
  let mut def_size = 0
  if has_def {
    if end - at < 2 {
      raise malformed(
        "a mini-block chunk that ends before its definition buffer's size",
      )
    }
    def_size = uint_at(data, at, 2).to_int()
    at = at + 2
  }
  let size_width = if large { 4 } else { 2 }
  let sizes : Array[Int32] = []
  for _ in 0..<num_buffers {
    if end - at < size_width {
      raise malformed("a mini-block chunk that ends before its buffers' sizes")
    }
    sizes.push(uint_at(data, at, size_width).to_int())
    at = at + size_width
  }
  at = aligned(start, at)
  let rep = if has_rep {
    if end - at < rep_size {
      raise malformed("a mini-block chunk whose repetition buffer runs past it")
    }
    let out = view(data, at, at + rep_size)
    at = aligned(start, at + rep_size)
    out
  } else {
    b""
  }
  let def = if has_def {
    if end - at < def_size {
      raise malformed("a mini-block chunk whose definition buffer runs past it")
    }
    let out = view(data, at, at + def_size)
    at = aligned(start, at + def_size)
    out
  } else {
    b""
  }
  let buffers : Array[Bytes] = []
  for size in sizes {
    if end - at < size {
      raise malformed("a mini-block chunk whose value buffer runs past it")
    }
    buffers.push(view(data, at, at + size))
    at = aligned(start, at + size)
  }
  if at != end {
    raise malformed(
      "a mini-block chunk whose sections leave \{end - at} of its \{size} bytes",
    )
  }
  { declared: declared.to_int(), rep, def, buffers, }
}

///|
/// How many level entries a chunk's level buffer holds. None without an
/// encoding. Otherwise the count is the header's own — a 16-bit count —
/// except for the one spelling whose bytes say it outright: levels that
/// are run-length coded in 16-bit values and 8-bit lengths are as many as
/// the lengths add up to, which must agree with the header's count modulo
/// what a 16-bit count holds.
fn chunk_levels(
  parts : ChunkParts,
  enc : Enc?,
  data : Bytes,
  what : String,
) -> Int32 raise @types.DataError {
  let declared = parts.declared
  match enc {
    None => 0
    Some(ERle(EFlat(16, None), EFlat(8, None))) => {
      // The whole-buffer frame: the size of the values, the values, the
      // lengths of the runs.
      if data.length() < 8 {
        raise malformed(
          "\{what}: a run-length buffer of \{data.length()} bytes",
        )
      }
      let values_size = uint_at(data, 0, 8)
      if values_size > (data.length() - 8).to_uint64() {
        raise malformed("\{what}: a run-length buffer whose values run past it")
      }
      let split = 8 + values_size.to_int()
      let lengths = decode_block(
        EFlat(8, None),
        view(data, split, data.length()),
        data.length() - split,
        0,
      )
      let bytes = (lengths : Block).bytes()
      let mut total = 0
      for i = 0; i < bytes.length(); i = i + 1 {
        let length = bytes[i].to_uint()
        if length == 0U {
          raise malformed("\{what}: a run of zero levels")
        }
        total = total + length.reinterpret_as_int()
        if total > MAX_PB_ENTRIES {
          raise malformed(
            "\{what}: more than \{MAX_PB_ENTRIES} levels in a chunk",
          )
        }
      }
      if total % 65536 != declared {
        raise malformed(
          "\{what}: \{total} levels in its runs where the chunk names \{declared}",
        )
      }
      total
    }
    Some(_) => declared
  }
}

///|
/// `count` zero levels.
fn zeros(count : Int32) -> Array[Int32] {
  let out : Array[Int32] = []
  for _ in 0..<count {
    out.push(0)
  }
  out
}

///|
/// The values a buffer holds under a whole-buffer encoding for `count`
/// values of the type `phys` — a dictionary's: a fixed-size list's when
/// the leaf is one, a block's otherwise.
fn decode_values(
  enc : Enc,
  data : Bytes,
  count : Int32,
  phys : LType,
  items : Int32,
) -> Vals raise @types.DataError {
  let width = width_of(phys)
  let bits = match bits_of(phys) {
    Some(bits) => bits
    None => 0
  }
  if items == 0 {
    if width <= 0 {
      return vals_of(decode_block(enc, data, count, width))
    }
    let block = decode_block(enc, data, count, width)
    let bytes = if bits == 1 {
      Bytes::from_array(bool_bytes(block, 0, count, "a dictionary"))
    } else {
      fixed_bytes(block, bits, count, "a dictionary")
    }
    return VFixed(bits, bytes)
  }
  let (list_items, validity, inner) = match enc {
    EFsl(list_items, validity, inner) => (list_items, validity, inner)
    _ => raise cannot_carry("\{enc.name()} where a fixed-size list was due")
  }
  if list_items != items || width <= 0 || count > MAX_PB_ENTRIES / items {
    raise malformed(
      "a fixed-size list buffer of \{list_items} items times \{count} values",
    )
  }
  let bitmap_bytes = if validity { (items * count + 7) / 8 } else { 0 }
  if data.length() < bitmap_bytes {
    raise malformed("a fixed-size list buffer shorter than its validity bitmap")
  }
  let block = decode_block(
    inner,
    view(data, bitmap_bytes, data.length()),
    items * count,
    width,
  )
  let bytes = if bits == 1 {
    Bytes::from_array(bool_bytes(block, 0, items * count, "a dictionary"))
  } else {
    fixed_bytes(block, bits, items * count, "a dictionary")
  }
  let validity_bits : Array[Bool]? = if validity {
    let out : Array[Bool] = []
    for i = 0; i < items * count; i = i + 1 {
      out.push(bit_at(data, i))
    }
    Some(out)
  } else {
    None
  }
  VFsl(items, bits, bytes, validity_bits)
}

///|
/// The widths, in bits, a dictionary's index may be stored in.
fn index_width_ok(bits : Int32) -> Bool {
  bits == 8 || bits == 16 || bits == 32 || bits == 64
}

///|
/// The page's values pushed from a dictionary's entries: one entry per
/// slot of the indices block, each index as wide as the block spells.
fn push_dictionary(
  builder : ValsBuilder,
  dictionary : Vals,
  indices : Block,
  count : Int32,
  dict_count : Int32,
) -> Unit raise @types.DataError {
  let (index_bits, bytes) = match indices {
    BFixed(bits, bytes) => (bits, bytes)
    BVar(_, _) => raise cannot_carry("a dictionary's indices of variable width")
  }
  if !index_width_ok(index_bits) {
    raise cannot_carry("a dictionary's indices of \{index_bits} bits")
  }
  let index_width = index_bits / 8
  if bytes.length() < count * index_width {
    raise malformed("a dictionary's indices block shorter than its values")
  }
  for i = 0; i < count; i = i + 1 {
    let index = uint_at(bytes, i * index_width, index_width)
    if index >= dict_count.to_uint64() {
      raise malformed(
        "a dictionary's index \{index} past its \{dict_count} entries",
      )
    }
    let entry = index.to_int()
    match dictionary {
      VFixed(bits, entries) => {
        if bits != builder.bits {
          raise malformed(
            "a dictionary of \{bits}-bit values where the type spells \{builder.bits}",
          )
        }
        builder.push_fixed(entries, entry * builder.width, 1, builder.width)
      }
      VVar(data, offsets) =>
        if entry + 1 >= offsets.length() {
          raise malformed("a dictionary with fewer values than it names")
        } else {
          builder.push_span(
            data,
            offsets[entry].to_int(),
            offsets[entry + 1].to_int(),
          )
        }
      VFsl(_, _, _, _) => builder.push_fsl(dictionary, entry, 1)
    }
  }
}

///|
/// A chunk's repetition and definition level counts must agree. Walking it
/// takes a 65,537-run level stream, so the guard stands unwalked.
#coverage.skip
fn check_level_pair(
  rep_levels : Int32,
  def_levels : Int32,
) -> Unit raise @types.DataError {
  if rep_levels != def_levels {
    raise malformed(
      "a mini-block chunk with \{rep_levels} repetition levels beside \{def_levels} definition levels",
    )
  }
}

///|
/// A full-zip page of more level entries than a message may hold is
/// refused. A test of the bound would build a million entries, so the guard
/// stands unwalked.
#coverage.skip
fn check_item_budget(count : Int32) -> Unit raise @types.DataError {
  if count > MAX_PB_ENTRIES {
    raise malformed("a full-zip page of more than \{MAX_PB_ENTRIES} items")
  }
}

///|
/// A mini-block page: its chunks described by a table of one 16-bit, or
/// on a large chunk 32-bit, word each, the chunks one after another in
/// the page's data buffer; a dictionary under its indices when the layout
/// names one.
fn decode_miniblock(
  page : PageDef,
  layout : PbMsg,
  phys : LType,
  items : Int32,
  key_width : Int32,
) -> LeafPage raise @types.DataError {
  let layers = layers_of(layout, 6)
  let max_visible = max_visible_of(layers)
  let large = layout.varint(10).unwrap_or(0UL) == 1UL
  let num_items = layout.varint(9).unwrap_or(0UL)
  if num_items > 0x7FFFFFFFUL {
    raise malformed("a mini-block page of \{num_items} items")
  }
  if num_items > MAX_PAGE_ITEMS.reinterpret_as_uint64() {
    raise malformed(
      "a mini-block page of \{num_items} items, past the reader's budget of \{MAX_PAGE_ITEMS}",
    )
  }
  let num_items = num_items.to_int()
  let value_enc = read_enc(layout.sub(3, 3), 3)
  let rep_enc = read_enc_opt(layout.sub(1, 3), 3)
  let def_enc = read_enc_opt(layout.sub(2, 3), 3)
  let has_rep = rep_enc is Some(_)
  let has_def = def_enc is Some(_)
  let num_buffers = uint32_of(
    layout.varint(7).unwrap_or(0UL),
    "a mini-block's buffer count",
  )
  if num_buffers > 64 {
    raise malformed("a mini-block chunk of \{num_buffers} buffers")
  }
  if page.buffers.length() < 2 {
    raise malformed("a mini-block page with \{page.buffers.length()} buffers")
  }
  let mut dictionary : Vals? = None
  let mut dict_count = 0
  if layout.has(4) {
    if page.buffers.length() < 3 {
      raise malformed(
        "a mini-block page naming a dictionary with \{page.buffers.length()} buffers",
      )
    }
    dict_count = uint32_of(
      layout.varint(5).unwrap_or(0UL),
      "a dictionary's item count",
    )
    if dict_count > MAX_PAGE_ITEMS.to_int() {
      raise malformed(
        "a dictionary of \{dict_count} entries, past the reader's budget of \{MAX_PAGE_ITEMS}",
      )
    }
    dictionary = Some(
      decode_values(
        read_enc(layout.sub(4, 3), 3),
        page.buffers[2],
        dict_count,
        phys,
        items,
      ),
    )
  }
  let meta = page.buffers[0]
  let data = page.buffers[1]
  let word = if large { 4 } else { 2 }
  if meta.length() % word != 0 || meta.length() / word > MAX_PB_ENTRIES {
    raise malformed("a mini-block chunk table of \{meta.length()} bytes")
  }
  let chunks = meta.length() / word
  if chunks == 0 && num_items != 0 {
    raise malformed("a mini-block page of \{num_items} items and no chunk")
  }
  let sizes : Array[Int32] = []
  let mut total = 0
  for i = 0; i < chunks; i = i + 1 {
    let described = uint_at(meta, i * word, word)
    let size = ((described >> 4) + 1UL) * 8UL
    if size > (data.length() - total).to_uint64() {
      raise malformed(
        "mini-block chunks past the \{data.length()} bytes of their buffer",
      )
    }
    sizes.push(size.to_int())
    total = total + size.to_int()
  }
  if total != data.length() {
    raise malformed(
      "mini-block chunks of \{total} bytes in a data buffer of \{data.length()}",
    )
  }
  let counts : Array[Int32] = []
  let mut counted = 0
  for i = 0; i + 1 < chunks; i = i + 1 {
    let log = (uint_at(meta, i * word, word) & 0xFUL).to_int()
    if log == 0 {
      raise malformed(
        "a mini-block chunk before the last holding a count of zero",
      )
    }
    counted = counted + (1 << log)
    if counted > num_items {
      raise malformed(
        "mini-block chunks holding \{counted} items where the page names \{num_items}",
      )
    }
    counts.push(1 << log)
  }
  if chunks > 0 {
    let last = num_items - counted
    let last_log = (uint_at(meta, (chunks - 1) * word, word) & 0xFUL).to_int()
    if last < 0 || (last_log != 0 && 1 << last_log != last) {
      raise malformed(
        "a mini-block page whose last chunk holds \{last} items where its word spells \{last_log}",
      )
    }
    counts.push(last)
  }
  let builder = builder_for(phys, items)
  let width = width_of(phys)
  let rep : Array[Int32] = []
  let def : Array[Int32] = []
  let mut start = 0
  let mut slots = 0
  for chunk = 0; chunk < chunks; chunk = chunk + 1 {
    let parts = parse_chunk(
      data,
      start,
      sizes[chunk],
      has_rep,
      has_def,
      num_buffers,
      large,
    )
    let count = counts[chunk]
    // The chunk's level entries: none when it holds no level buffer, when
    // every value is an entry of its own.
    let levels = if has_rep || has_def {
      let rep_levels = chunk_levels(
        parts,
        rep_enc,
        parts.rep,
        "the repetition levels of a mini-block chunk",
      )
      let def_levels = chunk_levels(
        parts,
        def_enc,
        parts.def,
        "the definition levels of a mini-block chunk",
      )
      if has_rep && has_def {
        check_level_pair(rep_levels, def_levels)
      }
      if rep_levels > def_levels {
        rep_levels
      } else {
        def_levels
      }
    } else {
      count
    }
    let chunk_rep = match rep_enc {
      Some(enc) =>
        levels_of_block(
          enc,
          parts.rep,
          levels,
          "the repetition levels of a mini-block chunk",
        )
      None => zeros(levels)
    }
    let chunk_def = match def_enc {
      Some(enc) =>
        levels_of_block(
          enc,
          parts.def,
          levels,
          "the definition levels of a mini-block chunk",
        )
      None => zeros(levels)
    }
    let visible = visible_count(chunk_def, max_visible)
    if visible != count {
      raise malformed(
        "a mini-block chunk of \{count} values where its levels spell \{visible} items",
      )
    }
    for i, level in chunk_def {
      rep.push(chunk_rep[i])
      def.push(level)
    }
    if dictionary is Some(entries) {
      // An index is as wide as the schema spells a dictionary's key, or as
      // the block itself says when the page found its dictionary on its own.
      let indices = decode_chunk(value_enc, parts.buffers, visible, key_width)
      push_dictionary(builder, entries, indices, visible, dict_count)
    } else if items > 0 {
      let lists = decode_fsl(value_enc, parts.buffers, visible, phys)
      builder.push_fsl(lists, 0, visible)
    } else {
      let block = decode_chunk(value_enc, parts.buffers, visible, width)
      builder.push_block(block, 0, visible)
    }
    slots = slots + visible
    start = start + sizes[chunk]
  }
  let vals = builder.finish(slots)
  { layers, rep, def, vals, first_row: page.first_row, }
}

///|
/// The buffers a constant value names: a `u32` count, a `u32` length each,
/// then the bytes.
fn constant_buffers(raw : Bytes) -> Array[Bytes] raise @types.DataError {
  if raw.length() < 4 {
    raise malformed("a constant value buffer of \{raw.length()} bytes")
  }
  let buffers = uint_at(raw, 0, 4)
  if buffers > 4 || raw.length() < 4 + 4 * buffers.to_int() {
    raise malformed("a constant value buffer naming \{buffers} buffers")
  }
  let out : Array[Bytes] = []
  let mut at = 4 + 4 * buffers.to_int()
  for i = 0; i < buffers.to_int(); i = i + 1 {
    let size = uint_at(raw, 4 + 4 * i, 4)
    if size > (raw.length() - at).to_uint64() {
      raise malformed("a constant value buffer whose buffers run past it")
    }
    out.push(view(raw, at, at + size.to_int()))
    at = at + size.to_int()
  }
  if at != raw.length() {
    raise malformed("a constant value buffer with bytes past its last buffer")
  }
  out
}

///|
/// The one value a constant page names: `inline` is its bytes when the
/// message carries them, or the buffers of a one-element array when the
/// first buffer of the page does. A fixed-width value is its bytes; a
/// fixed-size list's are the bytes of its items, under the bitmap of their
/// validity when a second buffer is there; a variable-width value's are its
/// offsets and its bytes. A boolean's bits are one byte each here.
fn constant_value(
  value : Bytes,
  inline : Bool,
  phys : LType,
  items : Int32,
) -> Vals raise @types.DataError {
  let width = width_of(phys)
  let bits = match bits_of(phys) {
    Some(bits) => bits
    None => 0
  }
  if inline {
    if items > 0 {
      if value.length() != items * width {
        raise malformed(
          "an inline constant of \{value.length()} bytes for a list of \{items} values of \{width}",
        )
      }
      let bytes = if bits == 1 {
        Bytes::from_array(
          bool_bytes(BFixed(1, value), 0, items, "a constant list"),
        )
      } else {
        value
      }
      return VFsl(items, bits, bytes, None)
    }
    if bits == 0 || value.length() != width {
      raise malformed(
        "an inline constant of \{value.length()} bytes for a value of \{width}",
      )
    }
    return VFixed(bits, value)
  }
  let buffers = constant_buffers(value)
  if items > 0 {
    if buffers.length() != 1 && buffers.length() != 2 {
      raise malformed("a constant list naming \{buffers.length()} buffers")
    }
    let (valid, values) = if buffers.length() == 2 {
      (Some(buffers[0]), buffers[1])
    } else {
      (None, buffers[0])
    }
    if values.length() < items * width {
      raise malformed("a constant list shorter than its items")
    }
    let validity : Array[Bool]? = match valid {
      None => None
      Some(bitmap) =>
        if bitmap.length() < (items + 7) / 8 {
          raise malformed("a constant list whose validity bitmap ends early")
        } else {
          let out : Array[Bool] = []
          for i = 0; i < items; i = i + 1 {
            out.push(bit_at(bitmap, i))
          }
          Some(out)
        }
    }
    let bytes = if bits == 1 {
      Bytes::from_array(
        bool_bytes(BFixed(1, values), 0, items, "a constant list"),
      )
    } else {
      values
    }
    return VFsl(items, bits, bytes, validity)
  }
  if bits > 0 {
    if buffers.length() == 1 && buffers[0].length() == width {
      return VFixed(bits, buffers[0])
    }
    raise malformed(
      "a constant of \{buffers.length()} buffers for a fixed-width type",
    )
  }
  if buffers.length() != 2 ||
    (buffers[0].length() != 8 && buffers[0].length() != 16) {
    raise malformed(
      "a constant of \{buffers.length()} buffers for a variable-width type",
    )
  }
  let offset_width = buffers[0].length() / 2
  let first = uint_at(buffers[0], 0, offset_width).reinterpret_as_int64()
  let last = uint_at(buffers[0], offset_width, offset_width).reinterpret_as_int64()
  let data = buffers[1]
  if first < 0L || first > last || last > data.length().to_int64() {
    raise malformed("a constant value whose offsets run outside its bytes")
  }
  VVar(data, [first, last])
}

///|
/// The levels of a constant page's level buffer: raw 16-bit ones — as many
/// as the bytes hold, which must be the count the message names when it
/// names one — or `named` of them under the encoding the message names. A
/// buffer of no bytes holds none.
fn constant_levels(
  enc : Enc?,
  data : Bytes,
  named : Int64,
  what : String,
) -> Array[Int32] raise @types.DataError {
  match enc {
    None =>
      if data.length() % 2 != 0 {
        raise malformed(
          "\{what}: \{data.length()} bytes, not a whole number of 16-bit levels",
        )
      } else {
        let count = data.length() / 2
        if named != 0L && named != count.to_int64() {
          raise malformed(
            "\{what}: \{data.length()} bytes where the page names \{named} levels",
          )
        }
        levels_of_block(EFlat(16, None), data, count, what)
      }
    Some(enc) =>
      if named == 0L || data.length() == 0 {
        raise malformed(
          "\{what}: a compressed buffer whose count the page does not name",
        )
      } else {
        levels_of_block(enc, data, named.to_int(), what)
      }
  }
}

///|
/// A constant page: every visible entry whose definition is zero holds the
/// one value the page names, and every other entry is null. The value is
/// inline in the message or in the first buffer of the page; a page that
/// names none is all null. At most a repetition and a definition buffer
/// follow — raw, or compressed with the counts the message names — and a
/// page that is all null needs no buffer at all when its one layer is a
/// nullable item.
fn decode_constant(
  page : PageDef,
  layout : PbMsg,
  phys : LType,
  items : Int32,
) -> LeafPage raise @types.DataError {
  let layers = layers_of(layout, 5)
  let max_visible = max_visible_of(layers)
  let inline = layout.has(6)
  let rep_enc = read_enc_opt(layout.sub(7, 3), 3)
  let def_enc = read_enc_opt(layout.sub(8, 3), 3)
  let count = page.buffers.length()
  let rows = page.rows.to_int()
  // Which buffer is which: the value's, when there is one, then the levels'.
  let (has_value, rest) : (Bool, Int32) = match (inline, count) {
    (true, 0) => (true, 0)
    (true, 2) => (true, 0)
    (false, 1) => (true, 1)
    (false, 3) => (true, 1)
    (false, 0) => (false, 0)
    (false, 2) => (false, 0)
    _ =>
      raise malformed(
        "a constant page naming \{if inline { "an inline" } else { "no" }} value with \{count} buffers",
      )
  }
  let rep_count = match layout.varint(9) {
    Some(rep_count) =>
      level_count_of(rep_count, "a constant page's repetition levels")
    None => 0L
  }
  let def_count = match layout.varint(10) {
    Some(def_count) =>
      level_count_of(def_count, "a constant page's definition levels")
    None => 0L
  }
  let rep_bytes = if rest < count { page.buffers[rest] } else { b"" }
  let def_bytes = if rest + 1 < count { page.buffers[rest + 1] } else { b"" }
  let mut rep = constant_levels(
    rep_enc, rep_bytes, rep_count, "the repetition levels of a constant page",
  )
  let mut def = constant_levels(
    def_enc, def_bytes, def_count, "the definition levels of a constant page",
  )
  if rep.length() != 0 && def.length() != 0 && rep.length() != def.length() {
    raise malformed(
      "a constant page with \{rep.length()} repetition levels beside \{def.length()} definition levels",
    )
  }
  if rep.length() == 0 && def.length() == 0 {
    // No level at all: one entry a row, each the value — or, on a page
    // that is all null, null at its one nullable layer.
    rep = zeros(rows)
    def = zeros(rows)
    if !has_value {
      if layers.length() != 1 || layers[0] != LAYER_NULLABLE_ITEM {
        raise malformed(
          "a constant page with no value and no level for \{layers.length()} layers",
        )
      }
      for i = 0; i < def.length(); i = i + 1 {
        def[i] = 1
      }
    }
  } else if rep.length() == 0 {
    // Without repetition levels every level entry is a row of its own.
    rep = zeros(def.length())
  } else if def.length() == 0 {
    // Without definition levels every entry is a value: a page that is all
    // null cannot spell one.
    if !has_value {
      raise malformed("a constant page with no value and no definition level")
    }
    def = zeros(rep.length())
  }
  let slots = visible_count(def, max_visible)
  let builder = builder_for(phys, items)
  let cell : Vals? = if has_value {
    let named = layout.bytes(6)
    Some(
      constant_value(
        if inline {
          match named {
            Some(named) => named
            None => raise malformed("a constant page naming no inline value")
          }
        } else {
          page.buffers[0]
        },
        inline,
        phys,
        items,
      ),
    )
  } else {
    None
  }
  for level in def {
    if level <= max_visible {
      if level == 0 {
        let cell = match cell {
          Some(cell) => cell
          None =>
            raise malformed(
              "a constant page with no value for an item that is present",
            )
        }
        match cell {
          VFixed(_, bytes) => builder.push_fixed(bytes, 0, 1, builder.width)
          VVar(data, offsets) =>
            builder.push_span(data, offsets[0].to_int(), offsets[1].to_int())
          VFsl(_, _, _, _) => builder.push_fsl(cell, 0, 1)
        }
      } else if items > 0 {
        builder.push_list(
          Bytes::make(items * builder.width, b'\x00'),
          0,
          None,
          0,
        )
      } else if builder.width > 0 {
        builder.push_nulls(1)
      } else {
        builder.push_span(b"", 0, 0)
      }
    }
  }
  let vals = builder.finish(slots)
  { layers, rep, def, vals, first_row: page.first_row, }
}

///|
/// One value of a full-zip page pushed from the bytes it occupies there. A
/// general compression inflates first. A fixed-width value is a block of
/// one value; a variable-width one is its bytes as they are under a
/// variable encoding, or an fsst-compressed one; a list splits into its
/// items' validity and its items.
fn push_one_value(
  builder : ValsBuilder,
  enc : Enc,
  raw : Bytes,
  items : Int32,
  phys : LType,
) -> Unit raise @types.DataError {
  let width = width_of(phys)
  let (plain, inner) = match enc {
    EGeneral(scheme, inner) => (inflate(scheme, raw), inner)
    _ => (raw, enc)
  }
  if items > 0 {
    let lists = decode_fsl(inner, [plain], 1, phys)
    builder.push_fsl(lists, 0, 1)
  } else {
    match inner {
      EVariable(_, _) => builder.push_span(plain, 0, plain.length())
      EFsst(table, _) => {
        let block = fsst_expand(table, plain, [0L, plain.length().to_int64()])
        builder.push_block(block, 0, 1)
      }
      _ => {
        let block = decode_block(inner, plain, 1, width)
        builder.push_block(block, 0, 1)
      }
    }
  }
}

///|
/// A full-zip page: each level entry a control word — the repetition level
/// over the definition level — then the entry's value when it is visible:
/// `bits_per_value` bits of it for every visible entry of a fixed-width
/// type, a null's zeros included; a length of `bits_per_offset` bits and
/// the bytes for a present value of a variable-width type, and nothing for
/// a null one. An invisible entry has no bytes of its own.
fn decode_fullzip(
  page : PageDef,
  layout : PbMsg,
  phys : LType,
  items : Int32,
) -> LeafPage raise @types.DataError {
  if page.buffers.length() < 1 {
    raise malformed("a full-zip page with no buffer")
  }
  let data = page.buffers[0]
  let layers = layers_of(layout, 8)
  let max_visible = max_visible_of(layers)
  let bits_rep = layout.varint(1).unwrap_or(0UL)
  let bits_def = layout.varint(2).unwrap_or(0UL)
  let word_bits = bits_rep + bits_def
  if bits_rep > 64 || bits_def > 64 {
    raise cannot_carry(
      "a full-zip page of control words \{word_bits} bits wide",
    )
  }
  let word = if word_bits == 0UL {
    0
  } else if word_bits <= 8UL {
    1
  } else if word_bits <= 16UL {
    2
  } else if word_bits <= 32UL {
    4
  } else {
    raise cannot_carry(
      "a full-zip page of control words \{word_bits} bits wide",
    )
  }
  let fixed = layout.has(3)
  let variable = layout.has(4)
  let both = if fixed && variable { "both" } else { "neither" }
  if fixed == variable {
    raise malformed(
      "a full-zip page naming \{both} a value width and an offset width",
    )
  }
  let value_enc = read_enc(layout.sub(7, 3), 3)
  let num_items = layout.varint(5).unwrap_or(0UL)
  let num_visible = layout.varint(6).unwrap_or(0UL)
  let (value_bytes, offset_width) = if fixed {
    let bits = layout.varint(3).unwrap_or(0UL)
    if bits == 0UL || bits % 8UL != 0UL || bits / 8UL > 0x7FFFFFFFUL {
      raise cannot_carry("a full-zip page of values \{bits} bits wide")
    }
    ((bits / 8UL).to_int(), 0)
  } else {
    let bits = layout.varint(4).unwrap_or(0UL)
    if bits != 8UL && bits != 16UL && bits != 32UL && bits != 64UL {
      raise cannot_carry("a full-zip page of offsets \{bits} bits wide")
    }
    (0, (bits / 8UL).to_int())
  }
  let builder = builder_for(phys, items)
  let width = width_of(phys)
  let rep : Array[Int32] = []
  let def : Array[Int32] = []
  let mut at = 0
  let mut slots = 0
  let def_mask = (1UL << bits_def.to_int()) - 1UL
  let no_control = word == 0
  if no_control && num_items == 0UL && data.length() > 0 {
    raise malformed("a full-zip page of values it names no item for")
  }
  let mut entries = 0
  while (if no_control {
          entries < num_items.to_int()
        } else {
          at < data.length()
        }) {
    let control = if no_control {
      0UL
    } else {
      if data.length() - at < word {
        raise malformed("a full-zip page that ends inside a control word")
      }
      let control = uint_at(data, at, word)
      at = at + word
      control
    }
    let rep_level = control >> bits_def.to_int()
    let level = control & def_mask
    if rep_level > 0xFFFFUL || level > 0xFFFFUL {
      raise malformed(
        "a full-zip control word (\{rep_level}, \{level}) outside the levels a page holds",
      )
    }
    rep.push(rep_level.to_int())
    def.push(level.to_int())
    if level <= max_visible.to_uint64() {
      slots = slots + 1
      // A visible entry of a fixed-width type takes its bytes — a null's
      // are zeros; of a variable-width one, a null takes none.
      if fixed {
        if data.length() - at < value_bytes {
          raise malformed("a full-zip page that ends inside a value")
        }
        let raw = view(data, at, at + value_bytes)
        at = at + value_bytes
        if level == 0UL {
          push_one_value(builder, value_enc, raw, items, phys)
        } else if items > 0 {
          builder.push_list(Bytes::make(items * width, b'\x00'), 0, None, 0)
        } else {
          builder.push_nulls(1)
        }
      } else if level == 0UL {
        if data.length() - at < offset_width {
          raise malformed("a full-zip page that ends inside a value's length")
        }
        let length = uint_at(data, at, offset_width)
        at = at + offset_width
        if length > (data.length() - at).to_uint64() {
          raise malformed("a full-zip value of \{length} bytes, past its page")
        }
        let raw = view(data, at, at + length.to_int())
        at = at + length.to_int()
        push_one_value(builder, value_enc, raw, items, phys)
      } else {
        builder.push_span(b"", 0, 0)
      }
    }
    entries = entries + 1
    check_item_budget(rep.length())
  }
  if num_items > 0UL && num_items != rep.length().to_uint64() {
    raise malformed(
      "a full-zip page of \{rep.length()} items where its layout names \{num_items}",
    )
  }
  if num_visible > 0UL && num_visible != slots.to_uint64() {
    raise malformed(
      "a full-zip page of \{slots} visible items where its layout names \{num_visible}",
    )
  }
  let vals = builder.finish(slots)
  { layers, rep, def, vals, first_row: page.first_row, }
}
