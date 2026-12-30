// The parquet file writer — one frame, one row group, one column chunk
// per column: PLAIN-encoded data pages (v1) under OPTIONAL repetition
// with RLE definition levels, and the thrift compact footer every
// parquet reader walks. The compression is UNCOMPRESSED, SNAPPY (via
// `gaato/snappy`), or GZIP. Column-major layout, values in row order: the
// shape every reader expects.

///|
/// The compression a written file carries.
pub(all) enum Codec {
  Uncompressed
  Snappy
  Gzip
}

///|
fn codec_tag(c : Codec) -> Int32 {
  match c {
    Uncompressed => 0
    Snappy => 1
    Gzip => 2
  }
}

///|
/// One written row group's chunk bookkeeping: the per-column offsets and
/// sizes the footer names, and the group's own row count. A group's
/// chunk for column *i* sits at `offsets[i]`, sized `compressed[i]` on
/// disk and `uncompressed[i]` before the codec — the three facts a
/// foreign reader cross-checks.
priv struct WrittenGroup {
  offsets : Array[Int64]
  compressed : Array[Int64]
  uncompressed : Array[Int64]
  rows : Int64
  stats : Array[WrittenColumnStats?]
}

///|
/// One column chunk's encoded statistics: the little-endian PLAIN bytes of
/// the minimum and maximum non-null value (absent when no bound is written)
/// and the count of null cells.
priv struct WrittenColumnStats {
  min : Bytes?
  max : Bytes?
  null_count : Int64
}

///|
/// Render one frame as a whole parquet file. Every column must map
/// (`Null` refuses — a null column has no cells to name a dtype by) and
/// share the frame's one height — a column of another length raises
/// `LengthMismatch` instead of writing a file whose chunks disagree on
/// their row count; a 0-row frame writes its schema with zero-value
/// column chunks, the shape a reader rebuilds into the empty frame.
/// `group_rows` spells the row-group layout: 0 (or a bound at or past
/// the height) writes the historical single group, a smaller bound
/// writes consecutive groups of that many rows with the last one the
/// remainder — each group carrying one chunk per column over its own row
/// window.
pub fn write_parquet_bytes(
  columns : Array[@series.Series],
  names : Array[String],
  codec : Codec,
  group_rows~ : Int64 = 0L,
  height? : Int32,
) -> Bytes raise @types.DataError {
  // The caller's arrays are copied at the boundary — the write is a
  // one-shot consumer, and the copy keeps that a fact of this body
  // rather than of the callee it hands them to.
  let columns = columns.copy()
  let names = names.copy()
  // The footer spells the caller's names; the sink spells the columns'
  // own, so the two are pinned equal up front — a disagreement is a
  // caller's bug, not a file the reader would rebuild under the wrong
  // headings.
  if names.length() != columns.length() {
    raise @types.DataError::InvalidOperation(
      "the parquet writer was handed \{names.length()} names for \{columns.length()} columns",
    )
  }
  for i in 0..<names.length() {
    if names[i] != columns[i].name() {
      raise @types.DataError::InvalidOperation(
        "the parquet writer's name \{i} (\{names[i]}) disagrees with its column's own (\{columns[i].name()})",
      )
    }
  }
  let ncols = columns.length()
  // A caller that knows the frame's height (the io layer always does)
  // pins it even when there are no columns: a parquet row group can
  // carry `num_rows` with zero column chunks, which is how an `N×0`
  // frame survives the round-trip. Without a supplied height, derive
  // it from the first column, and an empty column list is 0.
  let derived = if ncols == 0 { 0 } else { columns[0].len() }
  for i in 1..<ncols {
    if columns[i].len() != derived {
      raise @types.DataError::LengthMismatch(derived, columns[i].len())
    }
  }
  let pinned = match height {
    Some(h) => h
    None => derived
  }
  if ncols > 0 && pinned != derived {
    raise @types.DataError::LengthMismatch(derived, pinned)
  }
  let sink = ParquetSink::sink(codec, group_rows~)
  // The zero-column corner carries its pinned height as its own
  // frameless push — an `N×0` frame round-trips the way the one-shot
  // write spelled it.
  if ncols == 0 {
    sink.push_frameless(pinned)
  } else {
    sink.push(columns)
  }
  sink.finish()
}

///|
/// An incrementally written parquet file: batches pushed in order, each
/// landing as its own row groups (whole per batch by default, or split
/// at `group_rows` inside a batch — a group never spans batches, so the
/// layout follows the pipeline's own batch boundaries), the footer
/// spelling schema and groups at `finish`. The schema is the first
/// push's: a later push must agree column-for-column in name and dtype,
/// the same agreement `vstack` demands. A decimal column's adaptive
/// interchange window is the first push's too — a later batch whose
/// cells need a wider window refuses rather than silently narrowing.
pub struct ParquetSink {
  priv codec : Codec
  priv group_rows : Int64
  // Empty until the first push names the schema.
  priv maps : Array[DtypeMap]
  priv mut names : Array[String]
  priv out : Array[Byte]
  priv groups : Array[WrittenGroup]
  priv mut total_rows : Int64
}

///|
/// Open a sink under a codec and a per-batch group bound (`0` = one
/// group per batch, however small).
pub fn ParquetSink::sink(
  codec : Codec,
  group_rows~ : Int64 = 0L,
) -> ParquetSink {
  {
    codec,
    group_rows,
    maps: [],
    names: [],
    out: {
      let magic : Array[Byte] = []
      for b in b"PAR1" {
        magic.push(b)
      }
      magic
    },
    groups: [],
    total_rows: 0L,
  }
}

///|
/// The frameless corner: a height with no columns to carry it. The
/// one-shot writer spelled it as one group of `rows` rows and no
/// chunks; the sink takes it as its own push so an `N×0` result
/// round-trips the same way. It is the push for a batch that carries no
/// column — `push` refuses one, since a column carries the height it
/// would otherwise read — and a frameless push after a schema'd one
/// refuses.
pub fn ParquetSink::push_frameless(
  self : ParquetSink,
  rows : Int32,
) -> Unit raise @types.DataError {
  if self.maps.length() > 0 {
    raise @types.DataError::InvalidOperation(
      "a frameless push cannot follow a schema'd one",
    )
  }
  self.groups.push({
    offsets: [],
    compressed: [],
    uncompressed: [],
    rows: rows.to_int64(),
    stats: [],
  })
  self.total_rows = self.total_rows + rows.to_int64()
}

///|
/// Land one batch: the first names the schema (its names through the
/// surrogate guard, its dtypes through the mapping, its decimal columns
/// through the adaptive window); every batch lands as row groups.
pub fn ParquetSink::push(
  self : ParquetSink,
  columns : Array[@series.Series],
) -> Unit raise @types.DataError {
  // The caller's array is copied at the boundary — the sink consumes
  // this batch and holds none of it, but the copy keeps that a fact of
  // the body rather than of every callee it hands the array to.
  let columns = columns.copy()
  let ncols = columns.length()
  if ncols == 0 {
    raise @types.DataError::InvalidOperation(
      "a batch with no columns carries no height: the frameless corner has its own push",
    )
  }
  let derived = columns[0].len()
  for i in 1..<ncols {
    if columns[i].len() != derived {
      raise @types.DataError::LengthMismatch(derived, columns[i].len())
    }
  }
  if self.maps.length() == 0 {
    self.names = columns.map(c => c.name())
    // The footer spells every name through the core UTF-8 encoder,
    // which aborts on an unpaired surrogate. Cell values are guarded
    // by the page encoder; names need the same refusal, before any
    // page is written, so the failure is the `InvalidOperation` the
    // signature promises and never a half-written file.
    for name in self.names {
      match @text.find_unpaired_surrogate(name) {
        Some(_) =>
          raise @types.DataError::InvalidOperation(
            "cannot write a parquet column name containing an unpaired UTF-16 surrogate: the UTF-8 encoding would not round-trip",
          )
        None => ()
      }
    }
    // The maps first — they name the schema rows and the page encoders.
    for i in 0..<ncols {
      self.maps.push(map_or_refuse(columns[i].dtype(), self.names[i]))
    }
    self.decide_decimal_windows(columns)
  } else {
    if ncols != self.maps.length() {
      raise @types.DataError::TypeMismatch(
        @types.TypeMismatchDetail::Message(
          "a pushed batch carries \{ncols} columns but the sink's schema has \{self.maps.length()}",
        ),
      )
    }
    for i in 0..<ncols {
      if columns[i].name() != self.names[i] {
        raise @types.DataError::TypeMismatch(
          @types.TypeMismatchDetail::Message(
            "a pushed batch's column \{i} is \{columns[i].name()} but the sink's schema spells \{self.names[i]}",
          ),
        )
      }
      if columns[i].dtype() != self.maps[i].dtype {
        raise @types.DataError::TypeMismatch(
          @types.TypeMismatchDetail::Message(
            "a pushed batch's column \{i} (\{self.names[i]}) is \{columns[i].dtype()} but the sink's schema spells \{self.maps[i].dtype}",
          ),
        )
      }
    }
    // A decimal column's window is the schema's own: a later batch
    // needing a wider one refuses rather than silently narrowing.
    self.check_decimal_windows(columns)
  }
  self.land_groups(columns)
}

///|
/// The validity bitmap and typed `Decimal` buffer of a column whose mapped
/// dtype is Decimal: the window checks and the PLAIN encoder read the cells
/// straight off the typed buffer. A non-Decimal body answers the empty view;
/// every caller gates the column's mapped dtype, so the fallback only
/// completes the match.
#coverage.skip
fn decimal_cells(
  column : @series.Series,
) -> (@buffer.Bitmap, ArrayView[@types.Dec128]) {
  let storage = column.storage()
  let cells = match storage.data() {
    @column.ColumnData::Dec(values) => values
    @column.ColumnData::I64(_)
    | @column.ColumnData::F64(_)
    | @column.ColumnData::Bool(_)
    | @column.ColumnData::Utf8(_)
    | @column.ColumnData::List(_)
    | @column.ColumnData::Struct(_) => {
      let empty : Array[@types.Dec128] = []
      empty.exact_view()
    }
  }
  (storage.validity(), cells)
}

///|
/// The decimal columns' adaptive scale over the first batch: the one
/// scale every cell honours — the most fraction digits any cell
/// carries — named in the annotation and exact per cell. A NaN or ±∞
/// cell refuses the write (the fixed-point interchange has no
/// exceptional representation). The payload then follows the
/// magnitudes: every lifted cell inside `Int64` rides the 18-digit
/// INT64 interchange as before; a column only the 16-byte
/// FIXED_LEN_BYTE_ARRAY payload holds (a scale past 18, or a magnitude
/// past `Int64` at a scale that fits) rides precision 38 over 16
/// bytes — and a column past even that window refuses naming the
/// window it leaves.
fn ParquetSink::decide_decimal_windows(
  self : ParquetSink,
  columns : Array[@series.Series],
) -> Unit raise @types.DataError {
  for i in 0..<columns.length() {
    if self.maps[i].converted is Some(DecimalC) {
      let (valid, cells) = decimal_cells(columns[i])
      let n = columns[i].len()
      let mut scale = 0
      for j in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, j) {
          let v = cells.unsafe_get(j)
          if v.is_nan() || v.is_infinite() {
            raise @types.DataError::InvalidOperation(
              "cannot write column \"\{self.names[i]}\": a NaN or infinite decimal cell has no fixed-point interchange spelling",
            )
          }
          let e = v.canonical().exponent().unwrap_or(0)
          if -e > scale {
            scale = -e
          }
        }
      }
      // The lifted digits each cell spells at the chosen scale — the
      // payload decision's own facts, read off the canonical
      // coefficient and exponent once per cell.
      let mut int64_window = scale <= 18
      let mut flba_window = scale <= 38
      for j in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, j) {
          let v = cells.unsafe_get(j)
          if v.is_zero() {
            continue
          }
          let canon = v.canonical()
          let e = canon.exponent().unwrap_or(0)
          let digits = canon.coefficient_digits().unwrap_or([]).length()
          // The lifted magnitude's digit count: the coefficient's own
          // digits plus the zeros the scale-to-exponent shift appends.
          let lifted = digits + scale + e
          if lifted > 18 {
            int64_window = false
          }
          if lifted > 38 {
            flba_window = false
          }
        }
      }
      if int64_window {
        self.maps[i].decimal_scale = scale
        self.maps[i].decimal_precision = 18
      } else if flba_window {
        self.maps[i].decimal_scale = scale
        self.maps[i].decimal_precision = 38
        self.maps[i].physical = FlbaP
        self.maps[i].flba_width = 16
      } else {
        raise @types.DataError::InvalidOperation(
          "cannot write column \"\{self.names[i]}\": its cells leave the decimal interchange's 38-digit window",
        )
      }
    }
  }
}

///|
/// A later batch against the schema's own decimal window: the scale is
/// fixed, so a cell carrying more fraction digits than the schema
/// chose — or a magnitude past the payload the schema picked — refuses
/// naming the batch, rather than lifting to a scale that would
/// silently misround.
fn ParquetSink::check_decimal_windows(
  self : ParquetSink,
  columns : Array[@series.Series],
) -> Unit raise @types.DataError {
  for i in 0..<columns.length() {
    if self.maps[i].converted is Some(DecimalC) {
      let scale = self.maps[i].decimal_scale
      let precision = self.maps[i].decimal_precision
      let (valid, cells) = decimal_cells(columns[i])
      let n = columns[i].len()
      for j in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, j) {
          let v = cells.unsafe_get(j)
          if v.is_nan() || v.is_infinite() {
            raise @types.DataError::InvalidOperation(
              "cannot write column \"\{self.names[i]}\": a NaN or infinite decimal cell has no fixed-point interchange spelling",
            )
          }
          let canon = v.canonical()
          let e = canon.exponent().unwrap_or(0)
          if -e > scale {
            raise @types.DataError::InvalidOperation(
              "a batch's decimal cell carries \{-e} fraction digits, past the \{scale}-digit scale the first batch's column \"\{self.names[i]}\" chose",
            )
          }
          if !v.is_zero() {
            let digits = canon.coefficient_digits().unwrap_or([]).length()
            let lifted = digits + scale + e
            if lifted > precision {
              raise @types.DataError::InvalidOperation(
                "a batch's decimal cell lifts to \{lifted} digits, past the precision-\{precision} window the first batch's column \"\{self.names[i]}\" chose",
              )
            }
          }
        }
      }
    }
  }
}

///|
/// Land one batch as row groups: whole per batch (the `0` bound), or
/// split inside the batch at `group_rows` — a group never spans
/// batches, so the file's layout follows the pipeline's own batch
/// boundaries.
fn ParquetSink::land_groups(
  self : ParquetSink,
  columns : Array[@series.Series],
) -> Unit raise @types.DataError {
  let total = columns[0].len()
  let step : Int32 = if self.group_rows <= 0L || self.group_rows > 2147483647L {
    total
  } else {
    self.group_rows.to_int()
  }
  let bounds : Array[(Int32, Int32)] = []
  if total == 0 || step >= total {
    bounds.push((0, total))
  } else {
    let mut start = 0
    while start < total {
      // The window end saturates at the height — spelled as a
      // subtraction, since `start + step` could wrap past
      // `Int32::MAX` for a window near the end of a height-large
      // batch.
      let end = if start > total - step { total } else { start + step }
      bounds.push((start, end))
      start = end
    }
  }
  // One chunk per column per group: the dictionary page is not written
  // (PLAIN only), so each chunk is one data page over the group's own
  // row window, its offset remembered for the footer.
  for bound in bounds {
    let (g0, g1) = bound
    let offsets : Array[Int64] = []
    let compressed : Array[Int64] = []
    let uncompressed : Array[Int64] = []
    let stats : Array[WrittenColumnStats?] = []
    for i in 0..<columns.length() {
      let slice = columns[i].slice_series(g0, g1 - g0)
      stats.push(column_group_stats(slice, self.maps[i]))
      let (page, plain) = encode_data_page(slice, self.maps[i], self.codec)
      offsets.push(self.out.length().to_int64())
      for b in page {
        self.out.push(b)
      }
      compressed.push(page.length().to_int64())
      uncompressed.push(plain)
    }
    self.groups.push({
      offsets,
      compressed,
      uncompressed,
      rows: (g1 - g0).to_int64(),
      stats,
    })
    self.total_rows = self.total_rows + (g1 - g0).to_int64()
  }
}

///|
/// Finish the file: the footer spelling schema and groups, its length,
/// and the trailing magic. A sink nothing was pushed to is the
/// zero-column empty file; a sink only the frameless corner reached
/// carries its height in its own group.
pub fn ParquetSink::finish(self : ParquetSink) -> Bytes {
  // A zero-column write still spells one empty group — the shape the
  // reader rebuilds into the empty frame (and the frameless pushes
  // carry their own groups already).
  if self.maps.length() == 0 && self.groups.length() == 0 {
    self.groups.push({
      offsets: [],
      compressed: [],
      uncompressed: [],
      rows: 0L,
      stats: [],
    })
  }
  let footer = write_footer(
    self.maps,
    self.names,
    self.groups,
    self.total_rows,
    self.codec,
  )
  for b in footer {
    self.out.push(b)
  }
  push_le_i32(self.out, footer.length())
  for b in b"PAR1" {
    self.out.push(b)
  }
  Bytes::from_array(self.out)
}

///|
/// One column's data page: the v1 page header (thrift), then the RLE
/// definition levels (bit width 1 — max def level 1 under OPTIONAL)
/// behind the 4-byte little-endian length a V1 page prefixes every
/// level run with, and the PLAIN values, compressed per the codec. The
/// answer carries both sizes: the page bytes as written, and the
/// uncompressed total (header plus uncompressed body) the footer's
/// size fields name — the header rides uncompressed in either size, so
/// the two differ by exactly what the codec did to the body.
fn encode_data_page(
  column : @series.Series,
  map : DtypeMap,
  codec : Codec,
) -> (Bytes, Int64) raise @types.DataError {
  let n = column.len()
  let storage = column.storage()
  let valid = storage.validity()
  // The definition levels: 1 per present cell, 0 per null.
  let levels : Array[Int32] = Array::makei(n, i => {
    if @buffer.Bitmap::is_valid_total(valid, i) {
      1
    } else {
      0
    }
  })
  let level_bytes = rle_encode(levels, 1)
  // The PLAIN payload over the present cells, read straight off the typed
  // values buffer. BOOLEAN rides its own bit-packing — eight cells to a
  // byte, LSB first, the tail padded with zeros — because a byte
  // accumulates bits from up to eight cells, so the encoding carries
  // state across the per-cell walk.
  let payload : Array[Byte] = []
  match (map.physical, storage.data()) {
    (Boolean, @column.ColumnData::Bool(values)) => {
      let mut cur = 0
      let mut filled = 0
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          if values.unsafe_get(i) {
            cur = cur | (1 << filled)
          }
          filled = filled + 1
          if filled == 8 {
            payload.push(cur.to_byte())
            cur = 0
            filled = 0
          }
        }
      }
      if filled > 0 {
        payload.push(cur.to_byte())
      }
    }
    (Int64P, @column.ColumnData::I64(values)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          push_le_i64(payload, values.unsafe_get(i))
        }
      }
    (DoubleP, @column.ColumnData::F64(values)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          push_le_f64(payload, values.unsafe_get(i))
        }
      }
    // Parquet's DATE is an INT32 day count; a day value outside that range
    // cannot ride the annotation and refuses — the calendar years a
    // rendering shows all sit far inside it.
    (Int32P, @column.ColumnData::I64(values)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let days = values.unsafe_get(i)
          if days < -2147483648L || days > 2147483647L {
            raise @types.DataError::InvalidOperation(
              "parquet DATE day count \{days} leaves the INT32 annotation",
            )
          }
          push_le_i32(payload, days.to_int())
        }
      }
    (ByteArrayP, @column.ColumnData::Utf8(values)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let bytes = values.cell_bytes(i)
          // The encoded bytes carry a WTF-8 three-byte spelling for an
          // unpaired UTF-16 surrogate; the UTF-8 PLAIN interchange has no
          // such spelling, so the guard refuses before writing the cell.
          if bytes_has_lone_surrogate(bytes) {
            raise @types.DataError::InvalidOperation(
              "cannot write a parquet string cell containing an unpaired UTF-16 surrogate: the UTF-8 encoding would not round-trip",
            )
          }
          push_le_i32(payload, bytes.length())
          for p in 0..<bytes.length() {
            payload.push(bytes.at(p))
          }
        }
      }
    (Int64P, @column.ColumnData::Dec(values)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          // The cell lifted to the column's adaptive scale — exact by the
          // write-side gate (the scale is the most fraction digits any
          // cell carries), the magnitude inside Int64 by the same gate.
          // The lift multiplies by 10^scale (the *unscaled* magnitude the
          // annotation names), spelled as the value 1 × 10^-(-scale).
          let lifted = values
            .unsafe_get(i)
            .mul(@types.Dec128::of_int64_scale(1L, scale=-map.decimal_scale))
          match lifted.to_int64() {
            Some(u) => push_le_i64(payload, u)
            None =>
              raise @types.DataError::InvalidOperation(
                "cannot write a decimal cell past the INT64 interchange",
              )
          }
        }
      }
    (FlbaP, @column.ColumnData::Dec(values)) =>
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          // The same lift, spelled over the 16-byte payload: the unscaled
          // magnitude as big-endian two's complement, the width the
          // write-side gate chose and the footer's type_length names.
          push_flba16_decimal(payload, values.unsafe_get(i), map.decimal_scale)
        }
      }
    _ =>
      raise @types.DataError::InvalidOperation(
        "parquet encoder met a \{map.dtype} column whose typed buffer has another physical shape",
      )
  }
  let page_body : Array[Byte] = []
  // The V1 page's own shape: each level run opens with a 4-byte
  // little-endian length naming the encoded run's byte count — the
  // prefix every foreign reader strips before decoding the levels.
  push_le_i32(page_body, level_bytes.length())
  for b in level_bytes {
    page_body.push(b)
  }
  for b in payload {
    page_body.push(b)
  }
  let body = match codec {
    Uncompressed => Bytes::from_array(page_body)
    Snappy => @snappy.compress_raw(Bytes::from_array(page_body))
    Gzip => @gzip.compress(Bytes::from_array(page_body))
  }
  // The page header: DATA_PAGE (0), sizes, and the v1 header — num
  // values, PLAIN encoding, RLE definition levels, RLE repetition
  // levels (the flat schema's max repetition is 0, but the field must
  // name an encoding; RLE with a zero-width stream is what the spec's
  // own flat writers emit... spelled as BIT_PACKED(4) — the historical
  // flat default — would decode as no bytes at width 0 either way; RLE
  // keeps the one decoder honest).
  let w = thrift_writer()
  w.i32_field(1, 0)
  w.i32_field(2, page_body.length())
  w.i32_field(3, body.length())
  w.struct_field_begin(5)
  w.i32_field(1, n)
  w.i32_field(2, 0)
  w.i32_field(3, 3)
  w.i32_field(4, 3)
  w.struct_end()
  w.struct_end()
  let header = w.finish()
  let out : Array[Byte] = []
  for b in header {
    out.push(b)
  }
  for b in body {
    out.push(b)
  }
  (Bytes::from_array(out), (header.length() + page_body.length()).to_int64())
}

///|
/// Whether a cell's WTF-8 bytes contain the three-byte spelling of an
/// unpaired UTF-16 surrogate (ED A0..BF 80..BF). The plain UTF-8 PLAIN
/// interchange has no such spelling, so the writer refuses the cell. No
/// multi-byte sequence hides a lead byte at these positions: a
/// continuation byte always starts with the bits 10.
fn bytes_has_lone_surrogate(bytes : BytesView) -> Bool {
  let n = bytes.length()
  let mut i = 0
  while i + 2 < n {
    if bytes.at(i).to_int() == 0xED {
      let b1 = bytes.at(i + 1).to_int()
      let b2 = bytes.at(i + 2).to_int()
      if b1 >= 0xA0 && b1 <= 0xBF && b2 >= 0x80 && b2 <= 0xBF {
        return true
      }
    }
    i = i + 1
  }
  false
}

///|
/// Little-endian bytes of the low `width` bytes of `value` — the PLAIN
/// statistics encoding for INT32 / INT64 / FLOAT / DOUBLE values.
fn stat_le_bytes(value : Int64, width : Int32) -> Bytes {
  Bytes::makei(width, i => ((value >> (i * 8)) & 0xFFL).to_byte())
}

///|
/// Compute one column chunk's statistics for a row-group slice: min / max
/// over the non-null cells for the numeric and boolean dtypes the reader
/// decodes statistics for, plus the null count. String, decimal and nested
/// columns (and float columns carrying NaN or a signed zero, whose bound
/// ordering would need special handling) write no bounds; an all-null
/// column writes only the null count.
fn column_group_stats(
  column : @series.Series,
  map : DtypeMap,
) -> WrittenColumnStats? {
  let kind = if map.dtype is @types.DataType::Int ||
    map.dtype is @types.DataType::Date ||
    map.dtype is @types.DataType::Timestamp ||
    map.dtype is @types.DataType::Duration {
    1
  } else if map.dtype is @types.DataType::Float {
    2
  } else if map.dtype is @types.DataType::Bool {
    3
  } else {
    return None
  }
  let storage = column.storage()
  let valid = storage.validity()
  let n = column.len()
  let mut nulls = 0L
  let mut seen = 0L
  match (kind, storage.data()) {
    (1, @column.ColumnData::I64(values)) => {
      let mut min_i = 0L
      let mut max_i = 0L
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let v = values.unsafe_get(i)
          if seen == 0L {
            min_i = v
            max_i = v
          } else {
            if v < min_i {
              min_i = v
            }
            if v > max_i {
              max_i = v
            }
          }
          seen = seen + 1
        } else {
          nulls = nulls + 1
        }
      }
      if seen == 0L {
        Some({ min: None, max: None, null_count: nulls, })
      } else {
        let width = if map.physical is Int32P { 4 } else { 8 }
        Some({
          min: Some(stat_le_bytes(min_i, width)),
          max: Some(stat_le_bytes(max_i, width)),
          null_count: nulls,
        })
      }
    }
    (2, @column.ColumnData::F64(values)) => {
      let mut min_f = 0.0
      let mut max_f = 0.0
      let mut float_bounds = true
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let v = values.unsafe_get(i)
          if v.is_nan() || v == 0.0 {
            float_bounds = false
          }
          if seen == 0L {
            min_f = v
            max_f = v
          } else {
            if v < min_f {
              min_f = v
            }
            if v > max_f {
              max_f = v
            }
          }
          seen = seen + 1
        } else {
          nulls = nulls + 1
        }
      }
      if seen == 0L || !float_bounds {
        Some({ min: None, max: None, null_count: nulls, })
      } else {
        Some({
          min: Some(
            stat_le_bytes(
              min_f.reinterpret_as_uint64().reinterpret_as_int64(),
              8,
            ),
          ),
          max: Some(
            stat_le_bytes(
              max_f.reinterpret_as_uint64().reinterpret_as_int64(),
              8,
            ),
          ),
          null_count: nulls,
        })
      }
    }
    (3, @column.ColumnData::Bool(values)) => {
      let mut min_b = false
      let mut max_b = false
      for i in 0..<n {
        if @buffer.Bitmap::is_valid_total(valid, i) {
          let v = values.unsafe_get(i)
          if seen == 0L {
            min_b = v
            max_b = v
          } else {
            min_b = min_b && v
            max_b = max_b || v
          }
          seen = seen + 1
        } else {
          nulls = nulls + 1
        }
      }
      if seen == 0L {
        Some({ min: None, max: None, null_count: nulls, })
      } else {
        Some({
          min: Some(Bytes::from_array([if min_b { b'\x01' } else { b'\x00' }])),
          max: Some(Bytes::from_array([if max_b { b'\x01' } else { b'\x00' }])),
          null_count: nulls,
        })
      }
    }
    _ => None
  }
}

///|
/// The FileMetaData footer: the schema (a root element carrying the
/// column children), the row groups with their column chunks, and the
/// created-by string. Each chunk names its compressed bytes (field 7) and
/// its uncompressed ones (field 6) separately, and each row group's own
/// total_byte_size is its uncompressed sum — the sizes a foreign reader
/// cross-checks, each naming the truth it measures.
fn write_footer(
  maps : Array[DtypeMap],
  names : Array[String],
  groups : Array[WrittenGroup],
  nrows : Int64,
  codec : Codec,
) -> Bytes {
  let w = thrift_writer()
  // Field 1: version.
  w.i32_field(1, 1)
  // Field 2: the schema list. The root element first (num_children,
  // no type), then one element per column.
  w.field_header(2, 9)
  w.list_header(maps.length() + 1, 12)
  // The root.
  w.struct_field_begin_list_elem()
  w.text_field(4, "schema")
  w.i32_field(5, maps.length())
  w.struct_end()
  for i in 0..<maps.length() {
    w.struct_field_begin_list_elem()
    w.i32_field(1, physical_tag(maps[i].physical))
    if maps[i].physical is FlbaP {
      // The FIXED_LEN_BYTE_ARRAY element's own field: the payload width
      // the decoder strides by.
      w.i32_field(2, maps[i].flba_width)
    }
    w.i32_field(3, 1) // OPTIONAL repetition
    w.text_field(4, names[i])
    match maps[i].converted {
      Some(c) => {
        w.i32_field(6, converted_tag(c))
        if c is DecimalC {
          // The scale and the precision the adaptive pass chose — 18
          // over the INT64 payload, 38 over the 16-byte one.
          w.i32_field(7, maps[i].decimal_scale)
          w.i32_field(8, maps[i].decimal_precision)
        }
        write_logical_type(
          w,
          c,
          maps[i].decimal_scale,
          maps[i].decimal_precision,
        )
      }
      None => ()
    }
    w.struct_end()
  }
  // Field 3: num_rows — the file-wide total the groups' own counts sum
  // to.
  w.i64_field(3, nrows)
  // Field 4: the row group list, one element per written group.
  w.field_header(4, 9)
  w.list_header(groups.length(), 12)
  for group in groups {
    w.struct_field_begin_list_elem()
    // RowGroup field 1: columns (list of ColumnChunk).
    w.field_header(1, 9)
    w.list_header(maps.length(), 12)
    let mut total_uncompressed = 0L
    for i in 0..<maps.length() {
      total_uncompressed = total_uncompressed + group.uncompressed[i]
      w.struct_field_begin_list_elem()
      // ColumnChunk field 2: file_offset; field 3: meta_data.
      w.i64_field(2, group.offsets[i])
      w.struct_field_begin(3)
      w.i32_field(1, physical_tag(maps[i].physical))
      // Field 2: encodings (PLAIN 0, RLE 3).
      w.field_header(2, 9)
      w.list_header(2, 5)
      w.i32_list_elem(0)
      w.i32_list_elem(3)
      // Field 3: path_in_schema.
      w.field_header(3, 9)
      w.list_header(1, 8)
      w.text_list_elem(names[i])
      w.i32_field(4, codec_tag(codec))
      w.i64_field(5, group.rows)
      w.i64_field(6, group.uncompressed[i])
      w.i64_field(7, group.compressed[i])
      // Field 9: data_page_offset — the chunk's own offset (no
      // dictionary page precedes it).
      w.i64_field(9, group.offsets[i])
      // Field 12: statistics — null count always; min / max value bytes
      // when bounds were computed for the column's dtype.
      match group.stats[i] {
        Some(s) => {
          w.struct_field_begin(12)
          w.i64_field(3, s.null_count)
          match s.max {
            Some(b) => w.binary_field(5, b)
            None => ()
          }
          match s.min {
            Some(b) => w.binary_field(6, b)
            None => ()
          }
          w.struct_end()
        }
        None => ()
      }
      w.struct_end()
      w.struct_end()
    }
    // RowGroup field 2: total_byte_size — the row group's uncompressed
    // total; field 3: num_rows, this group's own count.
    w.i64_field(2, total_uncompressed)
    w.i64_field(3, group.rows)
    w.struct_end()
  }
  // Field 6: created_by.
  w.text_field(6, "MoonFrame")
  w.struct_end()
  w.finish()
}

///|
/// The logicalType annotation (SchemaElement field 10) a converted
/// annotation's modern spelling rides — the parquet format's own rule
/// that a writer carries both: the LogicalType union the modern readers
/// read, alongside the converted type (field 6) the legacy ones do.
/// Each variant is the union's own field id holding its parameter
/// struct: STRING (1) and DATE (6) are empty structs, DECIMAL (5)
/// carries scale (1) then precision (2), TIMESTAMP (8) carries the
/// isAdjustedToUTC bool (1) — a MoonFrame timestamp is an epoch count,
/// so UTC-adjusted — and the MICROS (2) unit inside its TimeUnit union.
fn write_logical_type(
  w : ThriftWriter,
  c : Converted,
  scale : Int32,
  precision : Int32,
) -> Unit {
  w.struct_field_begin(10)
  match c {
    Utf8C => w.empty_struct_field(1)
    DateC => w.empty_struct_field(6)
    DecimalC => {
      w.struct_field_begin(5)
      w.i32_field(1, scale)
      w.i32_field(2, precision)
      w.struct_end()
    }
    TimestampMicrosC => {
      w.struct_field_begin(8)
      w.bool_field(1, true)
      w.struct_field_begin(2)
      w.empty_struct_field(2)
      w.struct_end()
      w.struct_end()
    }
  }
  w.struct_end()
}

///|
/// A struct element inside a list — the writer's list-element spelling
/// (the list header already opened; the element begins like a nested
/// struct field at the id the list field itself named).
fn ThriftWriter::struct_field_begin_list_elem(self : ThriftWriter) -> Unit {
  self.stack.push(self.last_id)
  self.last_id = 0
  // A list element struct carries no field header of its own — its
  // bytes begin with the element struct's first field header directly.
}

///|
/// One i32 element inside an already-open list.
fn ThriftWriter::i32_list_elem(self : ThriftWriter, v : Int32) -> Unit {
  self.write_zigzag(v.to_int64())
}

///|
/// One string element inside an already-open list. The length prefix
/// names the UTF-8 byte count — the wire counts bytes, while a
/// `String`'s own length counts UTF-16 code units, so a non-ASCII or
/// astral name under that count would write a prefix the reader's
/// binary walk misreads (a BMP name undercounts, an astral one still
/// disagrees), corrupting the footer at the very name the chunk pairing
/// reads.
fn ThriftWriter::text_list_elem(self : ThriftWriter, v : String) -> Unit {
  let encoded = @utf8.encode(v)
  self.write_varint(encoded.length().to_uint64())
  for b in encoded {
    self.buf.push(b)
  }
}

///|
/// The ×10-and-add-digit step the 16-byte decimal accumulator folds
/// by. The low half's add-digit carry is reachable: `10 · 3689348814741910323`
/// wraps to `2^64 − 2`, so adding the next digit `2` carries into the
/// high half. The guard keeps that carry; the whitebox case below pins
/// it.
fn times10_plus(
  acc_hi : UInt64,
  acc_lo : UInt64,
  d : UInt64,
) -> (UInt64, UInt64) {
  let lo_prod = mul_u64(10UL, acc_lo)
  let hi_prod = mul_u64(10UL, acc_hi)
  let new_hi = hi_prod.0 + lo_prod.1
  let new_lo = lo_prod.0 + d
  if new_lo < lo_prod.0 {
    (new_hi + 1UL, new_lo)
  } else {
    (new_hi, new_lo)
  }
}

///|
/// One decimal cell's 16-byte FIXED_LEN_BYTE_ARRAY spelling: the value
/// lifted to the column's adaptive scale, then written as big-endian
/// two's complement — the interchange's own PLAIN form for the wide
/// decimal payload. The lifted magnitude's decimal digits accumulate
/// into a 128-bit (hi, lo) pair two UInt64s carry (38 digits sit far
/// inside), the negative side taking the two's complement, and the
/// pair writes out big-endian: hi's eight bytes, then lo's.
fn push_flba16_decimal(
  buf : Array[Byte],
  v : @types.Dec128,
  scale : Int32,
) -> Unit {
  let lifted = v.mul(@types.Dec128::of_int64_scale(1L, scale=-scale))
  let neg = lifted.is_negative()
  let canon = lifted.abs().canonical()
  let e = canon.exponent().unwrap_or(0)
  let digits = canon.coefficient_digits().unwrap_or([])
  // (hi, lo) × 10 + d over the 128-bit pair, once per decimal digit
  // and once per trailing zero the shift appends — the write-side gate
  // bounds the whole run at 38 digits, so no bit ever drops past 128.
  let mut hi = 0UL
  let mut lo = 0UL
  for d in digits {
    let acc = times10_plus(hi, lo, d.to_uint64())
    hi = acc.0
    lo = acc.1
  }
  for _ in 0..<e {
    let acc = times10_plus(hi, lo, 0UL)
    hi = acc.0
    lo = acc.1
  }
  if neg {
    // Two's complement over 128 bits: each half's flip is the all-ones
    // mask minus the half (no bitwise-NOT operator rides the pair),
    // then one adds through the low half with its carry.
    hi = 0xFFFF_FFFF_FFFF_FFFFUL - hi
    lo = 0xFFFF_FFFF_FFFF_FFFFUL - lo
    lo = lo + 1UL
    if lo == 0UL {
      hi = hi + 1UL
    }
  }
  push_be_u64(buf, hi)
  push_be_u64(buf, lo)
}

///|
/// The low and high halves of a UInt64 product (little pair: low,
/// high) — the multiply the 128-bit decimal accumulator rides.
fn mul_u64(a : UInt64, b : UInt64) -> (UInt64, UInt64) {
  let a_lo = a & 0xFFFF_FFFFUL
  let a_hi = a >> 32
  let b_lo = b & 0xFFFF_FFFFUL
  let b_hi = b >> 32
  let ll = a_lo * b_lo
  let lh = a_lo * b_hi
  let hl = a_hi * b_lo
  let hh = a_hi * b_hi
  // lo = ll + (lh << 32) + (hl << 32), assembled with carries.
  let mid1 = ll + (lh << 32)
  let carry1 = if mid1 < ll { 1UL } else { 0UL }
  let mid2 = mid1 + (hl << 32)
  let carry2 = if mid2 < mid1 { 1UL } else { 0UL }
  let lo = mid2
  let hi = hh + (lh >> 32) + (hl >> 32) + carry1 + carry2
  (lo, hi)
}

///|
/// One UInt64 as eight big-endian bytes — the FLBA payload's halves.
fn push_be_u64(buf : Array[Byte], v : UInt64) -> Unit {
  for shift in [56, 48, 40, 32, 24, 16, 8, 0] {
    buf.push(((v >> shift) & 0xFFUL).to_byte())
  }
}

///|
/// The mapping's refusal, spelled as its own function so the guard is
/// reachable directly: a dtype with no parquet row refuses the write
/// naming the column. Today that covers `Null` and the nested `List` /
/// `Struct` dtypes (any future dtype landing without a parquet row hits this
/// on its first write, and the mapping-refusal reference test pins it).
fn map_or_refuse(
  dtype : @types.DataType,
  name : String,
) -> DtypeMap raise @types.DataError {
  match dtype_map(dtype) {
    Some(m) => m
    None =>
      raise @types.DataError::Unsupported(
        "parquet cannot carry column \"\{name}\" of dtype \{dtype}",
      )
  }
}
