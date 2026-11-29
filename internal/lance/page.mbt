///|
/// The values of one page of a column, one slot per visible item. A
/// fixed-size list's validity is one bit per item of every slot.
priv enum Vals {
  VFixed(Int32, Bytes)
  VVar(Bytes, Array[Int64])
  VFsl(Int32, Int32, Bytes, Array[Bool]?)
}

///|
/// One page of a column, decoded: the layers its levels are read by, its
/// repetition and definition levels — one pair per level entry — and, for
/// every entry, the slot of its value or `-1` when it has none.
priv struct LeafPage {
  layers : Array[Int32]
  rep : Array[Int32]
  def : Array[Int32]
  vals : Vals
  first_row : Int64
}

///|
/// The byte width of the values a leaf's type holds, zero for a
/// variable-width one.
fn width_of(phys : LType) -> Int32 {
  match phys {
    LBool => 1
    LInt(bits, _) => bits
    LFloat(bits) => bits / 8
    LBytes(fixed) => fixed
    LDate32 => 4
    LDate64 => 8
    LTimestamp(_) => 8
    LDuration(_) => 8
    LDecimal(bytes, _) => bytes
    _ => 0
  }
}

///|
/// The bits a flat block must hold per value for a leaf's type: a single
/// bit for a boolean, a whole number of bytes otherwise; `None` for a
/// variable-width type.
fn bits_of(phys : LType) -> Int32? {
  match phys {
    LBool => Some(1)
    LInt(_, _)
    | LFloat(_)
    | LBytes(_)
    | LDate32
    | LDate64
    | LTimestamp(_)
    | LDuration(_)
    | LDecimal(_, _) => Some(width_of(phys) * 8)
    _ => None
  }
}

///|
/// The values a block holds.
fn vals_of(block : Block) -> Vals {
  match block {
    BFixed(bits, bytes) => VFixed(bits, bytes)
    BVar(data, offsets) => VVar(data, offsets)
  }
}

///|
/// The block a mini-block chunk's value buffers hold under an encoding,
/// for `count` values of `width` bytes: the chunk-level encodings — a
/// chunk under a general compression has its first buffer compressed, a
/// run-length chunk two buffers — and, under them, the whole-buffer ones.
/// A fixed-size list is decoded by `decode_fsl`, not here.
fn decode_chunk(
  enc : Enc,
  buffers : Array[Bytes],
  count : Int32,
  width : Int32,
) -> Block raise @types.DataError {
  match enc {
    EGeneral(scheme, inner) =>
      if buffers.length() == 0 {
        raise malformed("a chunk under a general compression with no buffer")
      } else {
        let rest : Array[Bytes] = []
        for i = 1; i < buffers.length(); i = i + 1 {
          rest.push(buffers[i])
        }
        rest.insert(0, inflate(scheme, buffers[0]))
        decode_chunk(inner, rest, count, width)
      }
    ERle(values, runs) =>
      if buffers.length() != 2 {
        raise malformed("a run-length chunk with \{buffers.length()} buffers")
      } else {
        let run_count = match infer_count(runs, buffers[1]) {
          Some(run_count) => run_count
          None =>
            raise cannot_carry(
              "a run-length chunk whose run lengths are \{runs.name()}, a spelling whose count the bytes do not tell",
            )
        }
        let lengths = decode_block(runs, buffers[1], run_count, 0)
        let runs_block = decode_block(values, buffers[0], run_count, 0)
        rle_expand(runs_block, lengths, count)
      }
    EBss(inner) =>
      if buffers.length() != 1 || width <= 0 {
        raise malformed(
          "a byte-stream-split chunk with \{buffers.length()} buffers",
        )
      } else {
        let bits = match bits_of_enc(inner) {
          Some(bits) => bits
          None =>
            raise cannot_carry("a byte-stream split of \{inner.name()} values")
        }
        // The values' bytes are counted in the wider integer, and a
        // block wider than a buffer's length can hold is refused before
        // it is allocated.
        let total_bits = count.to_int64() * width.to_int64() * 8L
        if bits == 0 || total_bits % bits.to_int64() != 0L {
          raise malformed(
            "a byte-stream-split chunk of \{count} values of \{width} bytes",
          )
        }
        if total_bits > 2147483647L {
          raise malformed(
            "a byte-stream-split chunk of \{count} values of \{width} bytes, past the 2^31 bits of a block",
          )
        }
        let total = total_bits.to_int()
        let block = decode_block(inner, buffers[0], total / bits, 0)
        let bytes = block.bytes()
        if bits % 8 != 0 || bytes.length() < total / 8 {
          raise malformed("a byte-stream-split chunk shorter than its values")
        }
        // Byte `j` of value `i` sits at `j * count + i`.
        let out = Array::make(count * width, b'\x00')
        for i = 0; i < count; i = i + 1 {
          for j = 0; j < width; j = j + 1 {
            out[i * width + j] = bytes[j * count + i]
          }
        }
        BFixed(width * 8, Bytes::from_array(out))
      }
    EVariable(offsets, scheme) =>
      if buffers.length() != 1 {
        raise malformed(
          "a variable-width chunk with \{buffers.length()} buffers",
        )
      } else {
        let bytes = inflate_opt(scheme, buffers[0])
        let offset_width = match offsets {
          EFlat(offset_bits, None) =>
            if offset_bits == 32 || offset_bits == 64 {
              offset_bits / 8
            } else {
              raise cannot_carry(
                "a variable-width chunk of \{offset_bits}-bit offsets",
              )
            }
          _ =>
            raise cannot_carry(
              "a variable-width chunk whose offsets are \{offsets.name()}",
            )
        }
        let table_end = (count + 1) * offset_width
        if bytes.length() < table_end {
          raise malformed(
            "a variable-width chunk of \{bytes.length()} bytes, shorter than its offsets",
          )
        }
        let table = fixed_cells(
          view(bytes, 0, table_end),
          offset_width * 8,
          count + 1,
          "a variable-width chunk",
        )
        let start = table[0]
        if start < table_end.to_int64() || start > bytes.length().to_int64() {
          raise malformed(
            "a variable-width chunk whose values start inside its offsets",
          )
        }
        variable_of(bytes, table, "a variable-width chunk")
      }
    EFsst(table, inner) =>
      if buffers.length() != 1 {
        raise malformed("an fsst chunk with \{buffers.length()} buffers")
      } else {
        let compressed = decode_chunk(inner, buffers, count, width)
        let (data, offsets) = match compressed {
          BVar(data, offsets) => (data, offsets)
          BFixed(_, _) =>
            raise malformed("an fsst encoding of fixed-width values")
        }
        fsst_expand(table, data, offsets)
      }
    EFlat(_, _) | EConstant(_) | EInlineBitpack(_, _) | EOutOfLine(_, _, _) =>
      if buffers.length() != 1 {
        raise malformed(
          "a \{enc.name()} chunk with \{buffers.length()} buffers",
        )
      } else {
        decode_block(enc, buffers[0], count, width)
      }
    EFsl(_, _, _) =>
      raise cannot_carry("a fixed-size list nested in another fixed-size list")
    ERefused(what) =>
      raise cannot_carry("\{what}, which this reader does not decode")
  }
}

///|
/// The bits per value an encoding's block holds, when it says: a flat, a
/// bit-packed or a constant one by its message, a general one by what it
/// wraps.
fn bits_of_enc(enc : Enc) -> Int32? {
  match enc {
    EFlat(bits, _) => Some(bits)
    EInlineBitpack(bits, _) => Some(bits)
    EOutOfLine(bits, _, _) => Some(bits)
    EGeneral(_, inner) => bits_of_enc(inner)
    _ => None
  }
}

///|
/// The values of a fixed-size list under `enc` — `count` lists of `items`
/// values of the type `phys` —: a validity bitmap over every item when the
/// encoding says there is one, then the items' own buffers. The items are
/// as wide as the type spells; a boolean's, bits in their block, are one
/// byte each here.
fn decode_fsl(
  enc : Enc,
  buffers : Array[Bytes],
  count : Int32,
  phys : LType,
) -> Vals raise @types.DataError {
  let (items, validity, inner) = match enc {
    EFsl(items, validity, inner) => (items, validity, inner)
    _ => raise cannot_carry("\{enc.name()} where a fixed-size list was due")
  }
  let width = width_of(phys)
  if items == 0 || width <= 0 || count > MAX_PB_ENTRIES / items {
    raise malformed("a fixed-size list of \{items} items times \{count} values")
  }
  let bitmap_bytes = (items * count + 7) / 8
  let (validity_bytes, rest) : (Bytes?, Array[Bytes]) = if validity {
    if buffers.length() < 2 || buffers[0].length() < bitmap_bytes {
      raise malformed(
        "a fixed-size list with \{buffers.length()} buffers, or a validity bitmap shorter than its items",
      )
    }
    let rest : Array[Bytes] = []
    for i = 1; i < buffers.length(); i = i + 1 {
      rest.push(buffers[i])
    }
    (Some(buffers[0]), rest)
  } else {
    if buffers.length() == 0 {
      raise malformed("a fixed-size list with no buffer")
    }
    (None, buffers)
  }
  let block = decode_chunk(inner, rest, items * count, width)
  // A fixed-size list's items are a primitive type, so its block is as
  // wide as one item — a boolean's a single bit.
  let bits = if phys is LBool { 1 } else { width * 8 }
  let bytes = if bits == 1 {
    Bytes::from_array(bool_bytes(block, 0, items * count, "a fixed-size list"))
  } else {
    fixed_bytes(block, bits, items * count, "a fixed-size list")
  }
  let bits_valid : Array[Bool]? = match validity_bytes {
    None => None
    Some(bitmap) => {
      let out : Array[Bool] = []
      for i = 0; i < items * count; i = i + 1 {
        out.push(bit_at(bitmap, i))
      }
      Some(out)
    }
  }
  VFsl(items, bits, bytes, bits_valid)
}

///|
/// The bytes of `count` values of `bits` bits each out of a block. A block
/// of that width is taken as it is — a boolean's, a single bit each, is
/// widened to a byte each, zero or one, and a block of bytes is taken for
/// one when each holds zero or one. A block of another width, or of
/// variable-width values, is refused.
fn fixed_bytes(
  block : Block,
  bits : Int32,
  count : Int32,
  what : String,
) -> Bytes raise @types.DataError {
  let width = if bits % 8 == 0 { bits / 8 } else { 0 }
  match block {
    BFixed(held, bytes) =>
      if held == bits {
        if bytes.length() >= count * width {
          bytes
        } else {
          raise malformed(
            "\{what}: \{bytes.length()} bytes for \{count} values",
          )
        }
      } else if bits == 1 && held == 8 {
        if bytes.length() < count {
          raise malformed(
            "\{what}: \{bytes.length()} bytes for \{count} values",
          )
        }
        let out : Array[Byte] = []
        for i = 0; i < count; i = i + 1 {
          let value = bytes[i].to_uint()
          if value > 1U {
            raise malformed("\{what}: a boolean byte of \{value}")
          }
          out.push(bytes[i])
        }
        Bytes::from_array(out)
      } else {
        raise malformed(
          "\{what}: a block of \{held}-bit values where the type spells \{bits}",
        )
      }
    BVar(_, _) => raise cannot_carry("\{what} of variable-width items")
  }
}

///|
/// The bytes of `count` boolean values — each zero or one — out of a
/// block: a bit each, or a byte each.
fn bool_bytes(
  block : Block,
  first : Int32,
  count : Int32,
  what : String,
) -> Array[Byte] raise @types.DataError {
  match block {
    BFixed(1, bytes) =>
      if first < 0 || first + count > bytes.length() * 8 {
        raise malformed("\{what}: \{bytes.length()} bytes for \{count} values")
      } else {
        let out : Array[Byte] = []
        for i = 0; i < count; i = i + 1 {
          out.push(if bit_at(bytes, first + i) { b'\x01' } else { b'\x00' })
        }
        out
      }
    BFixed(8, bytes) =>
      if first < 0 || first + count > bytes.length() {
        raise malformed("\{what}: \{bytes.length()} bytes for \{count} values")
      } else {
        let out : Array[Byte] = []
        for i = 0; i < count; i = i + 1 {
          let value = bytes[first + i].to_uint()
          if value > 1U {
            raise malformed("\{what}: a boolean byte of \{value}")
          }
          out.push(bytes[first + i])
        }
        out
      }
    BFixed(held, _) =>
      raise malformed("\{what}: a block of \{held}-bit values for booleans")
    BVar(_, _) => raise cannot_carry("\{what} of variable-width values")
  }
}

///|
/// The bytes of a fixed-width block; the caller has seen it is one.
fn Block::bytes(self : Block) -> Bytes {
  match self {
    BFixed(_, bytes) => bytes
    BVar(_, _) => b""
  }
}

///|
/// A symbol expansion that would leave the reader's inflation budget is
/// refused before its bytes are pushed. A stream of 268 million bytes is
/// what walks it, so the guard stands unwalked.
#coverage.skip
fn check_fsst_room(out_len : Int32, len : Int32) -> Unit raise @types.DataError {
  if out_len > MAX_INFLATED_BYTES.to_int() - len {
    raise malformed("an fsst stream expanding past \{MAX_INFLATED_BYTES} bytes")
  }
}

///|
/// The values an fsst encoding holds: each compressed value expanded by
/// the symbol table. The table opens with a word whose upper half is the
/// format's mark, whose low byte is the count of symbols and whose fourth
/// byte's low bit says whether the decoder is switched on; a table whose
/// switch is off holds the values as they are. A table without its mark, a
/// symbol length outside one to eight, and an escape whose literal lies
/// outside its value are refused.
fn fsst_expand(
  table : Bytes,
  data : Bytes,
  offsets : Array[Int64],
) -> Block raise @types.DataError {
  if table.length() != 2312 {
    raise malformed("an fsst symbol table of \{table.length()} bytes")
  }
  let header = uint_at(table, 0, 8)
  if header >> 32 != 0x46535354UL {
    raise malformed("an fsst symbol table without its mark")
  }
  let symbols = (header & 0xFFUL).to_int()
  let switched = (header & 0x1000000UL) != 0UL
  if !switched {
    return BVar(data, offsets)
  }
  if symbols == 0 {
    raise malformed("an fsst symbol table switched on with no symbol")
  }
  let lengths : Array[Int32] = []
  for i = 0; i < symbols; i = i + 1 {
    let len = table[8 + symbols * 8 + i].to_int()
    if len < 1 || len > 8 {
      raise malformed("an fsst symbol of \{len} bytes")
    }
    lengths.push(len)
  }
  let out : Array[Byte] = []
  let expanded : Array[Int64] = [0L]
  for i = 0; i < offsets.length() - 1; i = i + 1 {
    let from = offsets[i].to_int()
    let to = offsets[i + 1].to_int()
    let mut at = from
    while at < to {
      let code = data[at].to_int()
      at = at + 1
      if code == 255 {
        if at >= to {
          raise malformed("an fsst escape whose literal lies outside its value")
        }
        out.push(data[at])
        at = at + 1
      } else {
        if code >= symbols {
          raise malformed("an fsst code \{code} past the symbol table")
        }
        let len = lengths[code]
        check_fsst_room(out.length(), len)
        for k = 0; k < len; k = k + 1 {
          out.push(table[8 + code * 8 + k])
        }
      }
    }
    expanded.push(out.length().to_int64())
  }
  BVar(Bytes::from_array(out), expanded)
}

///|
/// The page layout a page's encoding names, under the one type name this
/// reader reads; a page of any other type, or a blob page, is refused by
/// it.
fn layout_message(page : PageDef) -> PbMsg raise @types.DataError {
  if page.url != "/lance.encodings21.PageLayout" {
    raise cannot_carry("a page of the type \"\{page.url}\"")
  }
  let mut found : PbMsg? = None
  for field in page.encoding.fields {
    if field.wire == WIRE_BYTES && field.num >= 1 && field.num <= 4 {
      if field.num == 4 {
        raise cannot_carry("a page of blob values")
      }
      if found is Some(_) {
        raise malformed("a page naming two layouts")
      }
      found = Some(PbMsg::parse(field.bytes, 2))
    }
  }
  match found {
    Some(found) => found
    None => raise malformed("a page naming no layout")
  }
}

///|
/// The page's values: its levels and the values of its visible items,
/// read by the layout it names. `phys` is the type the column holds, of
/// `width` bytes when it is fixed-width, `items` the size of the
/// fixed-size list it holds when the leaf is one, and `key_width` the
/// bytes one index of its dictionary takes when it is one.
fn decode_page(
  page : PageDef,
  phys : LType,
  items : Int32,
  key_width : Int32,
) -> LeafPage raise @types.DataError {
  let layout = layout_message(page)
  // A constant page names its rows in no bytes, so the page's own counts
  // are checked before a level or a value is built for each.
  if page.rows > MAX_PAGE_ITEMS ||
    (items > 0 && page.rows * items.to_int64() > MAX_PAGE_ITEMS) {
    raise malformed(
      "the page at row \{page.first_row}: \{page.rows} rows of \{items} items, past the reader's budget of \{MAX_PAGE_ITEMS}",
    )
  }
  let mut chosen = 0
  for field in page.encoding.fields {
    if field.wire == WIRE_BYTES && field.num >= 1 && field.num <= 3 {
      chosen = field.num
    }
  }
  let decoded = if chosen == 2 {
    decode_constant(page, layout, phys, items)
  } else if chosen == 3 {
    decode_fullzip(page, layout, phys, items)
  } else {
    decode_miniblock(page, layout, phys, items, key_width)
  }
  check_levels(decoded, page)
  decoded
}

///|
/// A page's levels checked against its layers and its rows: a level wider
/// than its layers spell, and — when the page is not a list's — more level
/// entries than rows.
fn check_levels(page : LeafPage, def : PageDef) -> Unit raise @types.DataError {
  let lists = count_lists(page.layers)
  let max_rep = lists
  let max_def = count_def_levels(page.layers)
  for i, rep in page.rep {
    if rep > max_rep || page.def[i] > max_def {
      raise malformed(
        "the page at row \{page.first_row}: a level pair (\{rep}, \{page.def[i]}) outside its layers",
      )
    }
  }
  if lists == 0 && page.rep.length() != def.rows.to_int() {
    raise malformed(
      "the page at row \{page.first_row}: \{page.rep.length()} items for \{def.rows} rows",
    )
  }
}

///|
/// How many list layers a page's layers spell.
fn count_lists(layers : Array[Int32]) -> Int32 {
  let mut lists = 0
  for layer in layers {
    if layer >= 2 && layer != 3 {
      lists = lists + 1
    }
  }
  lists
}

///|
/// How many definition levels a page's layers spell: none for an
/// all-valid layer, two for a list that may be null and empty, one for
/// every other.
fn count_def_levels(layers : Array[Int32]) -> Int32 {
  let mut levels = 0
  for layer in layers {
    if layer == 6 {
      levels = levels + 2
    } else if layer != 1 && layer != 2 {
      levels = levels + 1
    }
  }
  levels
}

///|
/// The layers a layout spells, read from its repeated field.
fn layers_of(
  layout : PbMsg,
  num : Int32,
) -> Array[Int32] raise @types.DataError {
  let out : Array[Int32] = []
  for layer in layout.varints(num) {
    if layer == 0UL || layer > 6UL {
      raise malformed("a repetition and definition layer of \{layer}")
    }
    out.push(layer.to_int())
    if out.length() > MAX_PB_DEPTH {
      raise malformed("a page of more than \{MAX_PB_DEPTH} layers")
    }
  }
  out
}

///|
/// The levels of a buffer under an encoding: `count` of them, each an
/// unsigned 16-bit integer.
fn levels_of_block(
  enc : Enc,
  data : Bytes,
  count : Int32,
  what : String,
) -> Array[Int32] raise @types.DataError {
  let block = decode_block(enc, data, count, 2)
  match block {
    BFixed(16, bytes) => {
      let out : Array[Int32] = []
      for i = 0; i < count; i = i + 1 {
        out.push(uint_at(bytes, i * 2, 2).to_int())
      }
      out
    }
    BFixed(bits, _) =>
      raise cannot_carry("\{what}: a level stream of \{bits}-bit values")
    BVar(_, _) =>
      raise cannot_carry("\{what}: a level stream of variable width")
  }
}

///|
/// How many of a page's level entries are visible items and hold a slot
/// of its values: those whose definition level is at most `max_visible`.
fn visible_count(def : Array[Int32], max_visible : Int32) -> Int32 {
  let mut slots = 0
  for level in def {
    if level <= max_visible {
      slots = slots + 1
    }
  }
  slots
}

///|
/// How many definition levels the innermost layers up to the first list
/// one spell: a level entry whose definition level is at most this is a
/// visible item, with or without a value of its own.
fn max_visible_of(layers : Array[Int32]) -> Int32 {
  let mut visible = 0
  for layer in layers {
    if layer == 2 || layer == 4 || layer == 5 || layer == 6 {
      break
    }
    if layer == 3 {
      visible = visible + 1
    }
  }
  visible
}

///|
/// The values of a leaf's page assembled slot by slot as its chunks, or
/// its items, are decoded. `kind` is 0 until the first value says which;
/// `list_validity` is 0 until the first list says whether its items carry
/// one.
priv struct ValsBuilder {
  mut kind : Int32
  bits : Int32
  width : Int32
  bytes : Array[Byte]
  offsets : Array[Int64]
  items : Int32
  validity : Array[Bool]
  mut list_validity : Int32
  mut slots : Int32
}

///|
/// A builder for a leaf of `phys`: fixed-width — a boolean one byte a
/// value —, variable-width or a fixed-size list of `items` primitive
/// values.
fn builder_for(
  phys : LType,
  items : Int32,
) -> ValsBuilder raise @types.DataError {
  let width = width_of(phys)
  if items > 0 && width <= 0 {
    raise cannot_carry("a fixed-size list of variable-width items")
  }
  let bits = match bits_of(phys) {
    Some(bits) => bits
    None => 0
  }
  {
    kind: 0,
    bits,
    width,
    bytes: [],
    offsets: [0L],
    items,
    validity: [],
    list_validity: 0,
    slots: 0,
  }
}

///|
/// `count` fixed-width values of `width` bytes from `bytes` at `from`.
fn ValsBuilder::push_fixed(
  self : ValsBuilder,
  bytes : Bytes,
  from : Int32,
  count : Int32,
  width : Int32,
) -> Unit raise @types.DataError {
  if self.kind == 0 {
    self.kind = 1
  }
  if self.kind != 1 || from + count * width > bytes.length() {
    raise malformed("a page mixing fixed-width and variable-width values")
  }
  for i = 0; i < count * width; i = i + 1 {
    self.bytes.push(bytes[from + i])
  }
  self.slots = self.slots + count
}

///|
/// `count` empty fixed-width slots of the builder's width: a null value's
/// place.
fn ValsBuilder::push_nulls(
  self : ValsBuilder,
  count : Int32,
) -> Unit raise @types.DataError {
  if self.kind == 0 {
    self.kind = 1
  }
  if self.kind != 1 {
    raise malformed("a page mixing fixed-width and variable-width values")
  }
  for i = 0; i < count * self.width; i = i + 1 {
    self.bytes.push(b'\x00')
  }
  self.slots = self.slots + count
}

///|
/// One variable-width value: the bytes of `data` from `from` to `to`.
fn ValsBuilder::push_span(
  self : ValsBuilder,
  data : Bytes,
  from : Int32,
  to : Int32,
) -> Unit raise @types.DataError {
  if self.kind == 0 {
    self.kind = 2
  }
  if self.kind != 2 || from < 0 || to < from || to > data.length() {
    raise malformed("a page mixing variable-width and fixed-width values")
  }
  for i = from; i < to; i = i + 1 {
    self.bytes.push(data[i])
  }
  self.offsets.push(self.bytes.length().to_int64())
  self.slots = self.slots + 1
}

///|
/// One fixed-size list: `items` values of the builder's width out of
/// `bytes` at `from`, its items' validity out of `validity` from `vfrom`,
/// one bit per item. Every list of a page carries a validity bitmap or
/// none does.
fn ValsBuilder::push_list(
  self : ValsBuilder,
  bytes : Bytes,
  from : Int32,
  validity : Array[Bool]?,
  vfrom : Int32,
) -> Unit raise @types.DataError {
  if self.kind == 0 {
    self.kind = 3
  }
  if self.kind != 3 || from + self.items * self.width > bytes.length() {
    raise malformed("a page mixing a fixed-size list and other values")
  }
  let carries = if validity is Some(_) { 2 } else { 1 }
  if self.list_validity == 0 {
    self.list_validity = carries
  }
  if self.list_validity != carries {
    raise malformed(
      "a fixed-size list page where some lists carry a validity bitmap",
    )
  }
  if validity is Some(validity) && vfrom + self.items > validity.length() {
    raise malformed("a fixed-size list whose validity bitmap ends early")
  }
  if validity is Some(validity) {
    for i = 0; i < self.items; i = i + 1 {
      self.validity.push(validity[vfrom + i])
    }
  }
  for i = 0; i < self.items * self.width; i = i + 1 {
    self.bytes.push(bytes[from + i])
  }
  self.slots = self.slots + 1
}

///|
/// The values built: `slots` of them must have been pushed.
fn ValsBuilder::finish(
  self : ValsBuilder,
  slots : Int32,
) -> Vals raise @types.DataError {
  if self.slots != slots {
    raise malformed(
      "a page whose values hold \{self.slots} slots for \{slots} items",
    )
  }
  let bytes = Bytes::from_array(self.bytes)
  if self.kind == 3 {
    VFsl(
      self.items,
      self.bits,
      bytes,
      if self.list_validity == 2 {
        Some(self.validity)
      } else {
        None
      },
    )
  } else if self.kind == 2 {
    VVar(bytes, self.offsets)
  } else {
    VFixed(self.bits, bytes)
  }
}

///|
/// `count` values out of a block, pushed one slot each from `first`. A
/// boolean's bits, or its bytes, become one byte each.
fn ValsBuilder::push_block(
  self : ValsBuilder,
  block : Block,
  first : Int32,
  count : Int32,
) -> Unit raise @types.DataError {
  match block {
    BFixed(bits, bytes) => {
      if self.bits == 1 {
        if self.kind == 0 {
          self.kind = 1
        }
        if self.kind != 1 {
          raise malformed("a page mixing fixed-width and variable-width values")
        }
        for value in bool_bytes(block, first, count, "a boolean page") {
          self.bytes.push(value)
        }
        self.slots = self.slots + count
        return
      }
      if bits != self.bits {
        raise malformed(
          "a value block of \{bits} bits where the type spells \{self.bits}",
        )
      }
      self.push_fixed(bytes, first * self.width, count, self.width)
    }
    BVar(data, offsets) =>
      if first + count > offsets.length() - 1 {
        raise malformed("a value block with fewer values than the page needs")
      } else {
        for i = 0; i < count; i = i + 1 {
          self.push_span(
            data,
            offsets[first + i].to_int(),
            offsets[first + i + 1].to_int(),
          )
        }
      }
  }
}

///|
/// `count` values out of a fixed-size list's values, pushed one list each
/// from `first`.
fn ValsBuilder::push_fsl(
  self : ValsBuilder,
  vals : Vals,
  first : Int32,
  count : Int32,
) -> Unit raise @types.DataError {
  let (items, bits, bytes, validity) = match vals {
    VFsl(items, bits, bytes, validity) => (items, bits, bytes, validity)
    _ => raise malformed("a dictionary of a shape other than its column's")
  }
  if items != self.items || bits != self.bits {
    raise malformed("a dictionary of a shape other than its column's")
  }
  for i = 0; i < count; i = i + 1 {
    self.push_list(
      bytes,
      (first + i) * items * self.width,
      validity,
      (first + i) * items,
    )
  }
}
