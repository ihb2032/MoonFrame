// Datasets: the layout message — compact, contiguous and chunked, with the
// version 1 B-tree, the single-chunk and the implicit chunk indexes — the
// filter pipeline, the fill value, and a dataset's data read through its
// filters.

///|
/// The most bytes one chunk may hold, as its layout message says: the
/// size is the file's own claim, and it sizes the buffer the chunk's
/// filters are undone into.
const CHUNK_BYTES_MAX : Int64 = 0x400_0000L

///|
/// The most bytes of data one dataset read answers: the size is the
/// file's own claim, and it sizes the buffers the cells are read from.
const DATA_BYTES_MAX : Int64 = 0x400_0000L

///|
/// One filter of a pipeline: its identification number, whether it is
/// optional — a chunk may skip it — and its client data.
priv struct Filter {
  id : Int32
  optional : Bool
  data : Array[Int64]
}

///|
/// The layout message read off: its version, the storage class, the
/// address it names (-1 when none or unallocated), the dimensions of a
/// chunk, the bytes of compact data, and — for a version 4 message — the
/// chunk index type, the byte it is spelled at, and, for one chunk stored
/// filtered, its size in the file and its filter mask.
priv struct Layout {
  version : Int32
  kind : Int32
  address : Int32
  dims : Array[Int64]
  data_at : Int32
  data_end : Int32
  index : Int32
  index_at : Int32
  size : Int64
  mask : Int32
}

///|
/// A dataset as its header spells it: its datatype, its dataspace, its
/// layout, its filter pipeline, and the bytes one chunk of it holds once
/// its filters are undone.
priv struct Dataset {
  dtype : DType
  space : Space
  layout : Layout
  filters : Array[Filter]
  chunk_bytes : Int64
}

///|
/// One chunk of a chunked dataset: the element offset it starts at, its
/// bytes in the file, its filter mask, and the byte it lies at — -1 when
/// it is not allocated, and reads as zero.
priv struct Chunk {
  offset : Int64
  size : Int64
  mask : Int32
  at : Int32
}

///|
/// The name of a filter the format registers; `unnamed` for any other.
fn filter_name(id : Int32) -> String {
  match id {
    1 => "deflate"
    2 => "shuffle"
    3 => "fletcher32"
    4 => "szip"
    5 => "nbit"
    6 => "scale-offset"
    307 => "lzo"
    32001 => "blosc"
    32004 => "lz4"
    32008 => "bitshuffle"
    32015 => "zstd"
    _ => "unnamed"
  }
}

///|
/// Read the layout message: version 1, 2, 3 or 4, each storage class's
/// own fields. A virtual dataset — the fourth class of version 4 — is
/// refused by name.
fn read_layout(file : File, message : Message) -> Layout raise @types.DataError {
  if message.shared() {
    raise nope(
      "byte \{message.at}: a shared layout message, which this reader does not read",
    )
  }
  let r = message.reader(file)
  let version_at = message.at
  let version = r.u8()
  if version == 1 || version == 2 {
    layout_v12(r, version)
  } else if version == 3 {
    layout_v3(r)
  } else if version == 4 {
    layout_v4(r)
  } else {
    raise bad("byte \{version_at}: layout message version \{version}")
  }
}

///|
/// The compact data of a layout message: a size of four bytes — two when
/// `narrow` — then the data, which must lie in the message. Answers where
/// the data starts and ends.
fn compact(r : Reader, narrow : Bool) -> (Int32, Int32) raise @types.DataError {
  let size_at = r.at
  let size = if narrow { r.u16().to_int64() } else { r.u32() }
  if size > (r.end - r.at).to_int64() {
    raise bad(
      "byte \{size_at}: compact data of \{size} bytes leaves its message",
    )
  }
  (r.at, r.at + size.to_int())
}

///|
/// The version 1 or 2 layout message: class, dimensions — of the whole
/// array, or of one chunk — and, for a chunked class, the element size
/// and the address of its chunk index.
fn layout_v12(r : Reader, version : Int32) -> Layout raise @types.DataError {
  let rank_at = r.at
  let rank = r.u8()
  let kind_at = r.at
  let kind = r.u8()
  r.skip(5L)
  let mut address = -1
  if kind == 1 || kind == 2 {
    if version == 1 {
      address = r.address()
    } else {
      match r.address_opt() {
        Some(found) => address = found
        None => ()
      }
    }
  }
  if rank > 32 {
    raise bad("byte \{rank_at}: a layout of rank \{rank}, past the format's 32")
  }
  let dims : Array[Int64] = []
  for _ in 0..<rank {
    dims.push(r.u32())
  }
  if kind == 2 {
    r.skip(4L)
  }
  let (data_at, data_end) = if kind == 0 {
    compact(r, false)
  } else if kind == 1 || kind == 2 {
    (0, 0)
  } else {
    raise bad("byte \{kind_at}: a layout of class \{kind}")
  }
  {
    version,
    kind,
    address,
    dims,
    data_at,
    data_end,
    index: 0,
    index_at: 0,
    size: -1L,
    mask: 0,
  }
}

///|
/// The version 3 layout message: the class, then the class's own fields —
/// a compact size, or an address and a size, or a rank, an address and the
/// chunk dimensions, the last of which is the element's size in bytes.
fn layout_v3(r : Reader) -> Layout raise @types.DataError {
  let kind_at = r.at
  let kind = r.u8()
  let mut address = -1
  let mut size = -1L
  let dims : Array[Int64] = []
  let (data_at, data_end) = if kind == 0 {
    compact(r, true)
  } else if kind == 1 {
    match r.address_opt() {
      Some(found) => address = found
      None => ()
    }
    size = r.length()
    (0, 0)
  } else if kind == 2 {
    let rank_at = r.at
    let rank = r.u8()
    match r.address_opt() {
      Some(found) => address = found
      None => ()
    }
    if rank > 32 || rank.to_int64() * 4L > (r.end - r.at).to_int64() {
      raise bad(
        "byte \{rank_at}: a layout of rank \{rank} that its message cannot hold",
      )
    }
    for _ in 0..<rank {
      dims.push(r.u32())
    }
    (0, 0)
  } else {
    raise bad("byte \{kind_at}: a layout of class \{kind}")
  }
  {
    version: 3,
    kind,
    address,
    dims,
    data_at,
    data_end,
    index: 0,
    index_at: 0,
    size,
    mask: 0,
  }
}

///|
/// The version 4 layout message: the class, then its fields — a compact
/// size; an address and a size; or a chunked class's flags, rank, the
/// width of a dimension, the dimensions, the index type and its
/// information, and the address.
fn layout_v4(r : Reader) -> Layout raise @types.DataError {
  let kind_at = r.at
  let kind = r.u8()
  let mut address = -1
  let mut size = -1L
  let mut index = 0
  let mut index_at = 0
  let mut mask = 0
  let dims : Array[Int64] = []
  let (data_at, data_end) = if kind == 0 {
    compact(r, true)
  } else if kind == 1 {
    match r.address_opt() {
      Some(found) => address = found
      None => ()
    }
    size = r.length()
    (0, 0)
  } else if kind == 2 {
    let flags = r.u8()
    let rank_at = r.at
    let rank = r.u8()
    let width = r.u8()
    if rank > 32 ||
      rank.to_int64() * width.to_int64() > (r.end - r.at).to_int64() {
      raise bad(
        "byte \{rank_at}: a layout of rank \{rank} that its message cannot hold",
      )
    }
    for _ in 0..<rank {
      dims.push(r.number(width))
    }
    index_at = r.at
    index = r.u8()
    if index < 1 || index > 5 {
      raise bad("byte \{index_at}: a chunk index of type \{index}")
    }
    // A single chunk stored filtered carries its size in the file and its
    // filter mask before the address; a fixed array names the bit of its
    // page size, an extensible array its page sizes, and a version 2
    // B-tree its node size, split percent and merge percent, before the
    // address of the index. Each index type's information is always
    // present; the flags only say whether a single chunk is filtered.
    if index == 1 && (flags & 2) != 0 {
      size = r.length()
      mask = r.u32().to_int()
    } else if index == 3 {
      r.skip(1L)
    } else if index == 4 {
      r.skip(5L)
    } else if index == 5 {
      // The node size is four bytes, the split and merge percentages one
      // each.
      r.skip(6L)
    }
    if r.address_opt() is Some(found) {
      address = found
    }
    (0, 0)
  } else if kind == 3 {
    raise nope(
      "byte \{kind_at}: a virtual dataset, which this reader does not read",
    )
  } else {
    raise bad("byte \{kind_at}: a layout of class \{kind}")
  }
  {
    version: 4,
    kind,
    address,
    dims,
    data_at,
    data_end,
    index,
    index_at,
    size,
    mask,
  }
}

///|
/// Read the filter pipeline message: each filter's identification number,
/// flags and client data. A filter this reader does not undo — anything
/// but deflate, shuffle and fletcher32 — is refused by name, whether or
/// not a chunk would skip it.
fn pipeline(
  file : File,
  message : Message,
) -> Array[Filter] raise @types.DataError {
  if message.shared() {
    raise nope(
      "byte \{message.at}: a shared filter pipeline message, which this reader does not read",
    )
  }
  let r = message.reader(file)
  let at = message.at
  let version = r.u8()
  if version != 1 && version != 2 {
    raise bad("byte \{at}: filter pipeline message version \{version}")
  }
  let count = r.u8()
  if version == 1 {
    r.skip(6L)
  }
  let filters : Array[Filter] = []
  for _ in 0..<count {
    let filter_at = r.at
    let id = r.u16()
    // A version 2 message stores a filter's name only for a filter the
    // format does not register.
    let name_length = if version == 1 || id >= 256 { r.u16() } else { 0 }
    let flags = r.u16()
    let values = r.u16()
    if name_length > r.end - r.at {
      raise bad(
        "byte \{filter_at}: a filter name of \{name_length} bytes leaves its message",
      )
    }
    r.skip(name_length.to_int64())
    let data : Array[Int64] = []
    for _ in 0..<values {
      let value = r.u32()
      data.push(if value >= 2147483648L { value - 4294967296L } else { value })
    }
    if version == 1 && values % 2 == 1 {
      r.skip(4L)
    }
    if id != 1 && id != 2 && id != 3 {
      raise nope(
        "byte \{filter_at}: the filter \{filter_name(id)} (identification \{id}), which this reader does not read",
      )
    }
    filters.push({ id, optional: (flags & 1) != 0, data, })
  }
  filters
}

///|
/// Refuse a fill value other than zero — the value unallocated storage
/// reads as — from the fill value message, the current one or the old. A
/// dataset without the message, or with its fill value undefined, reads
/// as zero.
fn fill(file : File, header : Header) -> Unit raise @types.DataError {
  let message = match header.find(0x05) {
    Some(found) => found
    None =>
      match header.find(0x04) {
        Some(old) => old
        None => return ()
      }
  }
  if message.shared() {
    raise nope(
      "byte \{message.at}: a shared fill value message, which this reader does not read",
    )
  }
  let r = message.reader(file)
  let at = message.at
  let mut defined = true
  if message.kind == 0x05 {
    let version_at = r.at
    let version = r.u8()
    if version == 1 || version == 2 {
      r.skip(2L)
      // Version 1 always carries a value; version 2 says whether it does.
      defined = version == 1 || r.u8() == 1
    } else if version == 3 {
      let flags = r.u8()
      defined = (flags & 16) == 0 && (flags & 32) != 0
    } else {
      raise bad("byte \{version_at}: fill value message version \{version}")
    }
  }
  if !defined {
    return ()
  }
  let size_at = r.at
  let size = r.u32()
  if size > (r.end - r.at).to_int64() {
    raise bad(
      "byte \{size_at}: a fill value of \{size} bytes leaves its message",
    )
  }
  for i in 0..<size.to_int() {
    if file.bytes[r.at + i] != b'\x00' {
      raise nope(
        "byte \{at}: a dataset with a fill value other than zero, which this reader does not read",
      )
    }
  }
}

///|
/// Read the dataset whose header this is: its datatype, dataspace and
/// layout messages, its filter pipeline, and its fill value. The chunk's
/// size in bytes is checked against what one chunk may hold.
fn dataset(file : File, owner : Object) -> Dataset raise @types.DataError {
  let addr = owner.addr
  let dtype_message = match owner.header.find(0x03) {
    Some(found) => found
    None =>
      raise bad(
        "byte \{addr}: a dataset whose header carries no datatype message",
      )
  }
  if dtype_message.shared() {
    raise nope(
      "byte \{dtype_message.at}: a shared datatype message, which this reader does not read",
    )
  }
  let dtype = datatype(dtype_message.reader(file), 0)
  let space_message = match owner.header.find(0x01) {
    Some(found) => found
    None =>
      raise bad(
        "byte \{addr}: a dataset whose header carries no dataspace message",
      )
  }
  if space_message.shared() {
    raise nope(
      "byte \{space_message.at}: a shared dataspace message, which this reader does not read",
    )
  }
  let space = dataspace(space_message.reader(file))
  let layout_message = match owner.header.find(0x08) {
    Some(found) => found
    None =>
      raise bad(
        "byte \{addr}: a dataset whose header carries no layout message",
      )
  }
  let store = read_layout(file, layout_message)
  let filters = match owner.header.find(0x0B) {
    Some(found) => pipeline(file, found)
    None => []
  }
  fill(file, owner.header)
  let width = dtype.size(file)
  let rank = space.dims.length()
  // A chunked layout spells one dimension more than the dataspace's rank:
  // the element's own, the element's size in bytes. Only the dataspace's
  // dimensions size a chunk.
  let mut chunk_bytes = 0L
  if store.kind == 2 {
    if store.dims.length() != rank + 1 {
      raise bad(
        "byte \{layout_message.at}: a chunked layout of \{store.dims.length()} dimensions under a dataspace of rank \{rank}",
      )
    }
    let mut elements = 1L
    for dim in 0..<rank {
      let length = store.dims[dim]
      if length <= 0L || length > 9223372036854775807L / elements {
        raise bad(
          "byte \{layout_message.at}: a chunk of \{length} elements in dimension \{dim}",
        )
      }
      elements = elements * length
    }
    if elements != 0L && width != 0L && elements > 9223372036854775807L / width {
      raise bad(
        "byte \{layout_message.at}: a chunk of more bytes than a count can hold",
      )
    }
    chunk_bytes = elements * width
    if chunk_bytes > CHUNK_BYTES_MAX {
      raise nope(
        "byte \{layout_message.at}: a chunk of \{chunk_bytes} bytes, past the \{CHUNK_BYTES_MAX} bytes this reader reads",
      )
    }
  }
  { dtype, space, layout: store, filters, chunk_bytes, }
}

///|
/// The chunks of the chunked dataset in the file's order. The index is a
/// version 1 B-tree, or — for a version 4 layout — a single chunk, or an
/// implicit row of chunks; the fixed-array, the extensible-array and the
/// version 2 B-tree indexes are refused by name. An index that is not
/// allocated leaves no chunk, and the data reads as zero.
fn chunks(file : File, set : Dataset) -> Array[Chunk] raise @types.DataError {
  let store = set.layout
  if store.address < 0 {
    return []
  }
  if store.version < 4 {
    // Every entry of the B-tree is spelled in thirty-two bytes of the
    // file, so the list the walk answers is bounded by the file itself.
    let found : Array[Chunk] = []
    chunk_tree(file, store.address, set.space.dims.length(), found, [], 0)
    return found
  }
  let out : Array[Chunk] = []
  let bytes = set.chunk_bytes
  if store.index == 1 {
    let size = if store.size >= 0L { store.size } else { bytes }
    if !fits(file.bytes, store.address, size) {
      raise bad(
        "byte \{store.address}: a chunk of \{size} bytes that leaves the file",
      )
    }
    out.push({ offset: 0L, size, mask: store.mask, at: store.address, })
  } else if store.index == 2 {
    if set.space.dims.length() != 1 {
      raise nope(
        "byte \{store.address}: an implicit chunk index over \{set.space.dims.length()} dimensions, which this reader does not read",
      )
    }
    // Implicit storage lays the chunks of the fixed extent out in a row.
    let extent = set.space.dims[0]
    let length = store.dims[0]
    if length <= 0L {
      raise bad("byte \{store.address}: a chunk of \{length} elements")
    }
    if extent > 9223372036854775807L - (length - 1L) {
      raise bad("byte \{store.address}: more chunks than a count can hold")
    }
    let count = (extent + length - 1L) / length
    if count > file.bytes.length().to_int64() {
      raise bad(
        "byte \{store.address}: an implicit chunk index of \{count} chunks, more than the file can spell",
      )
    }
    for i in 0..<count.to_int() {
      let at = store.address.to_int64() + i.to_int64() * bytes
      if !fits(file.bytes, at.to_int(), bytes) {
        raise bad(
          "byte \{store.address}: an implicit chunk of \{bytes} bytes at byte \{at} that leaves the file",
        )
      }
      out.push({
        offset: i.to_int64() * length,
        size: bytes,
        mask: 0,
        at: at.to_int(),
      })
    }
  } else if store.index == 3 {
    raise nope(
      "byte \{store.index_at}: a dataset indexed by a fixed array, which this reader does not read",
    )
  } else if store.index == 4 {
    raise nope(
      "byte \{store.index_at}: a dataset indexed by an extensible array, which this reader does not read",
    )
  } else {
    raise nope(
      "byte \{store.index_at}: a dataset indexed by a version 2 B-tree, which this reader does not read",
    )
  }
  out
}

///|
/// Read the version 1 B-tree that indexes chunks from the node at `node`,
/// and file its leaves' chunks: each key — the chunk's size, its filter
/// mask and its offsets, one per dimension of the dataspace and one more
/// — describes the child that follows it. A node at level zero holds
/// chunk addresses; one above holds nodes one level below it.
fn chunk_tree(
  file : File,
  node : Int32,
  rank : Int32,
  found : Array[Chunk],
  visited : Array[Int32],
  under : Int32,
) -> Unit raise @types.DataError {
  if seen(visited, node) {
    raise bad(
      "byte \{node}: a version 1 B-tree node that is its own descendant",
    )
  }
  visited.push(node)
  let r = file.reader(node)
  r.signature("TREE", "version 1 B-tree node")
  let kind_at = r.at
  let kind = r.u8()
  if kind != 1 {
    raise bad(
      "byte \{kind_at}: a version 1 B-tree of type \{kind} where a chunk index's is type 1",
    )
  }
  let level_at = r.at
  let level = r.u8()
  if under > 0 && level != under - 1 {
    raise bad(
      "byte \{level_at}: a B-tree node at level \{level} under one at level \{under - 1}",
    )
  }
  let entries = r.u16()
  r.skip(file.off.to_int64() * 2L)
  for _ in 0..<entries {
    let at = r.at
    let size = r.u32()
    let mask = r.u32()
    let mut offset = 0L
    let offsets = rank + 1
    for d in 0..<offsets {
      let value = r.u64()
      if d == 0 {
        offset = if value > 9223372036854775807UL {
          9223372036854775807L
        } else {
          value.reinterpret_as_int64()
        }
      }
    }
    let address = r.address_opt()
    if level == 0 {
      match address {
        Some(position) => {
          // A leaf's chunk that leads back into the tree is the same loop.
          if seen(visited, position) {
            raise bad(
              "byte \{node}: a version 1 B-tree node that is its own descendant",
            )
          }
          visited.push(position)
          if !fits(file.bytes, position, size) {
            raise bad(
              "byte \{at}: a chunk of \{size} bytes at byte \{position} that leaves the file",
            )
          }
          found.push({ offset, size, mask: mask.to_int(), at: position, })
        }
        None => found.push({ offset, size, mask: mask.to_int(), at: -1, })
      }
    } else {
      match address {
        Some(child) => chunk_tree(file, child, rank, found, visited, level)
        None =>
          raise bad(
            "byte \{at}: a B-tree node's child named by the undefined address",
          )
      }
    }
  }
}

///|
/// The whole of the dataset's data, its filters undone: a compact or a
/// contiguous layout is taken from where it lies; a chunked one is
/// assembled chunk by chunk, an unallocated chunk or a gap reading as
/// zero, as the format's default fill does.
///
/// Raises `Unsupported`, naming the dataset, for data past the size this
/// reader answers at once and for a chunked dataset of more than one
/// dimension. Raises `ParseError`, naming the byte, for a chunk that
/// leaves the file, that decodes to another size than its layout says, or
/// whose filters cannot be undone.
fn Dataset::bytes(self : Dataset, file : File) -> Bytes raise @types.DataError {
  let width = self.dtype.size(file)
  let elements = self.space.elements
  if width != 0L && elements > DATA_BYTES_MAX / width {
    raise nope(
      "a dataset of \{elements} values of \{width} bytes, past the \{DATA_BYTES_MAX} bytes this reader reads at once",
    )
  }
  let total = (elements * width).to_int()
  let out : FixedArray[Byte] = FixedArray::make(total, b'\x00')
  if self.layout.kind == 0 {
    let size = (self.layout.data_end - self.layout.data_at).to_int64()
    if size != total.to_int64() {
      raise bad(
        "byte \{self.layout.data_at}: compact data of \{size} bytes where the dataset's \{elements} values of \{width} bytes need \{total}",
      )
    }
    for i in 0..<total {
      out[i] = file.bytes[self.layout.data_at + i]
    }
  } else if self.layout.kind == 1 {
    if self.layout.address >= 0 {
      // A version 1 or 2 layout message stores no size: the dataspace's
      // elements and the datatype's width are the data's size. A version 3
      // or 4 message stores one, and it must hold every element.
      let size = if self.layout.size >= 0L {
        self.layout.size
      } else {
        total.to_int64()
      }
      if size < total.to_int64() ||
        !fits(file.bytes, self.layout.address, total.to_int64()) {
        raise bad(
          "byte \{self.layout.address}: contiguous data of \{size} bytes where the dataset's \{elements} values of \{width} bytes need \{total}",
        )
      }
      for i in 0..<total {
        out[i] = file.bytes[self.layout.address + i]
      }
    }
  } else {
    if self.space.dims.length() != 1 {
      raise nope(
        "a chunked dataset of rank \{self.space.dims.length()}, which this reader does not read",
      )
    }
    for chunk in chunks(file, self) {
      // A chunk past the current extent is left over from an extent since
      // shortened, and is passed over.
      if chunk.at < 0 || chunk.offset >= elements {
        continue
      }
      let raw = file.bytes[chunk.at:chunk.at + chunk.size.to_int()]
      let data = unfilter(chunk, raw, self.filters, self.chunk_bytes)
      let from = (chunk.offset * width).to_int()
      let copy = if from + data.length() > total {
        total - from
      } else {
        data.length()
      }
      for i in 0..<copy {
        out[from + i] = data[i]
      }
    }
  }
  Bytes::makei(total, i => out[i])
}

///|
/// The chunk's data as it was before its filters: the pipeline is undone
/// from its last filter to its first, a filter the chunk's mask skips
/// being passed over, and the result must be the chunk's full size.
fn unfilter(
  chunk : Chunk,
  raw : BytesView,
  filters : Array[Filter],
  full : Int64,
) -> Bytes raise @types.DataError {
  let at = chunk.at
  let mut data = raw.to_owned()
  let mut i = filters.length() - 1
  while i >= 0 {
    let filter = filters[i]
    let skipped = i < 32 && ((chunk.mask >> i) & 1) != 0
    if skipped {
      if !filter.optional {
        raise bad(
          "byte \{at}: the chunk skips the mandatory filter \{filter_name(filter.id)}",
        )
      }
    } else if filter.id == 1 {
      // A stream deflated in a pipeline that also holds a fletcher32
      // filter inflates to the checksum's four bytes more than the chunk:
      // one such filter at most each.
      data = inflate(data, full + 4L * filters.length().to_int64(), at)
    } else if filter.id == 2 {
      data = unshuffle(data, filter, at)
    } else {
      data = unfletcher(data, at)
    }
    i = i - 1
  }
  if data.length().to_int64() != full {
    raise bad(
      "byte \{at}: a chunk that decodes to \{data.length()} bytes where its layout says \{full}",
    )
  }
  data
}

///|
/// The chunk with its fletcher32 checksum verified and cut off: the four
/// last bytes, stored little-endian, are the checksum of the bytes before
/// them — sixteen-bit big-endian words, both sums modulo 65535.
fn unfletcher(data : Bytes, at : Int32) -> Bytes raise @types.DataError {
  let len = data.length()
  if len < 5 {
    raise bad(
      "byte \{at}: a chunk of \{len} bytes with a fletcher32 checksum to hold",
    )
  }
  let stored = uint_at(data, len - 4, 4, false)
  let given = fletcher32(data, len - 4)
  if stored != given {
    raise bad(
      "byte \{at}: a chunk whose fletcher32 checksum is \{hex32(stored)} where its bytes give \{hex32(given)}",
    )
  }
  data[:len - 4].to_owned()
}

///|
/// The fletcher32 checksum of the first `len` bytes of `data`: a
/// trailing odd byte is a high half-word.
fn fletcher32(data : BytesView, len : Int32) -> UInt64 {
  let mut sum1 = 0
  let mut sum2 = 0
  let mut i = 0
  while i < len {
    let word = if i + 1 < len {
      (data[i].to_int() << 8) | data[i + 1].to_int()
    } else {
      data[i].to_int() << 8
    }
    sum1 = (sum1 + word) % 65535
    sum2 = (sum2 + sum1) % 65535
    i = i + 2
  }
  (sum2.to_uint64() << 16) | sum1.to_uint64()
}

///|
/// The chunk with its shuffle undone: the filter keeps the size of one
/// element, and the chunk holds that size's bytes of all the elements in
/// turn. A size the chunk cannot be split into is refused.
fn unshuffle(
  data : Bytes,
  filter : Filter,
  at : Int32,
) -> Bytes raise @types.DataError {
  let size = match filter.data.get(0) {
    Some(found) => found
    None => 0L
  }
  let len = data.length().to_int64()
  if size < 1L || size > len {
    raise bad("byte \{at}: a shuffle filter whose element size is \{size}")
  }
  let elem = size.to_int()
  let len32 = data.length()
  if len32 % elem != 0 {
    raise bad(
      "byte \{at}: a shuffled chunk of \{len32} bytes that \{elem}-byte elements cannot spell",
    )
  }
  let count = len32 / elem
  Bytes::makei(len32, i => data[i % elem * count + i / elem])
}

///|
/// Turn a zlib decoding error into a chunk refusal naming `at`.
fn zlib_fault(e : @zlib.ZlibError, at : Int32) -> @types.DataError {
  let why = match e {
    @zlib.ZlibError(@zlib.Truncated, _) => "ends before its trailer"
    @zlib.ZlibError(@zlib.ChecksumMismatch, _) => "fails its Adler-32 checksum"
    _ => "is not a zlib stream"
  }
  bad("byte \{at}: a zlib stream that \{why}")
}

///|
/// Inflate the zlib stream `data` into no more than `cap` bytes: the cap
/// is what the chunk's layout says the stream can hold, so a stream that
/// inflates past it is refused before it can exhaust memory. Once all
/// input is accepted, `check_end` declares EOF so a stream cut short is
/// refused, and every step either consumes input, fills the view or ends
/// the stream, so the loop terminates.
fn inflate(
  data : Bytes,
  cap : Int64,
  at : Int32,
) -> Bytes raise @types.DataError {
  let room = cap.to_int()
  let out : FixedArray[Byte] = FixedArray::make(room, b'\x00')
  let decoder = @zlib.Decoder::Decoder()
  let mut rest : BytesView = data
  let mut produced = 0
  let mut done = false
  while !done {
    let step = decoder.step(rest, out.mut_view(start=produced)) catch {
      e => raise zlib_fault(e, at)
    }
    rest = rest[step.consumed:]
    produced = produced + step.produced
    let status = if step.status is NeedMoreInput && rest.length() == 0 {
      decoder.check_end() catch {
        e => raise zlib_fault(e, at)
      }
    } else {
      step.status
    }
    if status is Done {
      done = true
      // Bytes the decoder accepted past the trailer, and bytes it left
      // after it: a chunk holds one stream and nothing more.
      let spare = decoder.unused_input().length() + rest.length()
      if spare != 0 {
        raise bad(
          "byte \{at}: \{spare} bytes follow the zlib stream a chunk holds",
        )
      }
    } else if status is NeedMoreOutput && produced >= room {
      raise bad(
        "byte \{at}: a zlib stream that inflates past the \{cap} bytes its chunk's layout allows",
      )
    }
  }
  Bytes::makei(produced, i => out[i])
}
