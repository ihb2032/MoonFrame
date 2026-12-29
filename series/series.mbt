///|
/// A one-dimensional, dtype-aware column with a name. `Series` is the
/// per-column unit behind `DataFrame`, exposing the structural, nullability,
/// transform, cast, and statistics surface that the
/// `frame` and `io` layers build on.
///
/// Its backend is an internal representation — Arrow-style storage with an
/// explicit validity bitmap, or an all-valid unboxed numeric fast path — decided
/// by a column's content rather than by its caller: the row rebuilds and the
/// expression engine's computed columns converge a null-free numeric result onto
/// the fast path (`try_column_to_numeric`), the nullable constructors and
/// `cast` produce a `Builtin` column whatever they started from, and the
/// backend-preserving windows leave a column on whichever
/// backend they found it. The **supported** API neither
/// observes nor selects it: the few methods that do (`storage` /
/// `storage_kind` / `is_canonical`) are engine seams, absent from the generated
/// interface and carrying no compatibility promise, so a caller outside this
/// module has no supported way to tell which one a column is on — and no way at
/// all to choose it, since nothing here moves a column onto a backend its
/// content does not call for.
///
/// The engine machinery the verbs build on is the row-rebuild machine (an
/// index vector, a window, a
/// mask, or a column merge turned into a new `Series`) and the storage-backend
/// machine (converge / preserve / read / assert).
/// Both are engine seams serving `frame` and the kernel layer, not
/// `Series` API.
///
/// The fields are `priv`, so the struct is opaque outside this package: reach a
/// column through the value-level accessors (`name()` / `dtype()` / `len()` /
/// `get()` / `to_scalars()` / …) and build one through the named constructors,
/// so the underlying column always keeps its data-and-validity invariants.
#derive(Eq, Debug)
pub struct Series {
  priv name : String
  priv storage : @column.ColumnStorage
}

///|
pub extend Series with Eq::{equal, not_equal}

///|
pub extend Series with Debug::{to_repr}

// ── Constructors ──────────────────────────────────────────────────────

///|
/// Wrap an existing `ColumnStorage` under the given name — the canonical
/// constructor at the backend seam. The backend (and validity / null-count)
/// is whatever the storage already carries. Callers holding a
/// `BuiltinColumn` use `from_builtin` instead.
///
/// Package-private. A `#doc(hidden)` seam is still `pub` to the compiler, so
/// one taking a storage type is an entry point a downstream caller could reach
/// past `Series` with; this one has no caller outside this package, so it need
/// not be `pub` at all. The seams that remain — `storage()` for
/// the kernel layer, `Expr::node` for the evaluator and optimizer — are the
/// ones another package genuinely needs.
fn Series::new(name : String, storage : @column.ColumnStorage) -> Series {
  { name, storage, }
}

///|
/// Wrap an existing `BuiltinColumn` under the given name, behind a
/// `ColumnStorage::Builtin` — the adapter the constructors and transforms in
/// this package use when they have already produced a `BuiltinColumn`.
/// Package-private for the same reason as `new`.
fn Series::from_builtin(
  name : String,
  storage : @column.BuiltinColumn,
) -> Series {
  { name, storage: @column.ColumnStorage::Builtin(storage), }
}

///|
/// An empty (0-row) `Series` of the given dtype — the physical dispatch behind
/// `DataFrame::empty`, kept here in `series` (which owns the column) so `frame`
/// need not match storage backends to build an empty column. A nested dtype
/// has no buffer of its own: its empty body is laid out by the column layer's
/// builder. A `Null` dtype has no physical backend, so it `raise`s
/// `Unsupported`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::empty_of(
  name : String,
  dtype : @types.DataType,
) -> Series raise @types.DataError {
  let storage = if dtype is @types.DataType::List(_) ||
    dtype is @types.DataType::Struct(_) {
    @column.BuiltinColumn::from_scalars(dtype, [], name~)
  } else {
    match dtype.physical() {
      // The I64 riders share one buffer, so the dtype-carrying constructor
      // serves both `Int` and its riders (`Date`) — no per-dtype branch.
      Some(@types.PhysicalType::I64) =>
        @column.BuiltinColumn::from_i64_options(dtype, [])
      Some(@types.PhysicalType::F64) => @column.BuiltinColumn::from_floats([])
      Some(@types.PhysicalType::Bool) => @column.BuiltinColumn::from_bools([])
      Some(@types.PhysicalType::Utf8) => @column.BuiltinColumn::from_strings([])
      Some(@types.PhysicalType::Dec) =>
        @column.BuiltinColumn::from_dec_options([])
      None =>
        raise @types.DataError::Unsupported(
          "cannot build an empty column of dtype Null: \{name}",
        )
    }
  }
  Series::from_builtin(name, storage)
}

///|
/// Build an `Int` series from raw values (no nulls). Lands on the `Numeric`
/// fast-path backend — no validity bitmap is allocated.
///
/// `values` is defensively copied, so a `Series` is independent of the
/// caller's array: mutating `values` afterwards does not change the series'
/// cells. (The nullable constructors `from_*_options` likewise copy while
/// boxing into `Option`.)
pub fn Series::from_ints(name : String, values : Array[Int64]) -> Series {
  Series::new(
    name,
    @column.ColumnStorage::Numeric(@column.NumericColumn::from_ints(values)),
  )
}

///|
/// Build an `Int` series where `None` entries are nulls. Nullable, so it
/// lands on the general-purpose `Builtin` backend.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_int_options(
  name : String,
  values : Array[Int64?],
) -> Series {
  Series::from_builtin(name, @column.BuiltinColumn::from_int_options(values))
}

///|
/// Build a nullable series whose `dtype` fixes the identity of an `I64`
/// rider — `Int`, or a date-like dtype such as `Date` — from optional raw
/// cells. Nullable, so it lands on the general-purpose `Builtin` backend.
/// The dtype-carrying rebuild keeps a `Date` column a `Date` (an `Int`
/// rebuild would silently retype every cell), so a kernel arm that rebuilds
/// same-physical columns without knowing which rider it holds goes through
/// here, not `from_int_options`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_i64_options(
  name : String,
  dtype : @types.DataType,
  values : Array[Int64?],
) -> Series {
  Series::from_builtin(
    name,
    @column.BuiltinColumn::from_i64_options(dtype, values),
  )
}

///|
/// Build a `Float` series from raw values (no nulls). Lands on the
/// `Numeric` fast-path backend. Like `from_ints`, `values` is defensively
/// copied, so the series is independent of the caller's array.
pub fn Series::from_floats(name : String, values : Array[Double]) -> Series {
  Series::new(
    name,
    @column.ColumnStorage::Numeric(@column.NumericColumn::from_floats(values)),
  )
}

///|
/// Build a `Float` series where `None` entries are nulls. Nullable, so it
/// lands on the `Builtin` backend.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_float_options(
  name : String,
  values : Array[Double?],
) -> Series {
  Series::from_builtin(name, @column.BuiltinColumn::from_float_options(values))
}

///|
/// Build a `Bool` series from raw values (no nulls). `Bool` is non-numeric,
/// so it lands on the `Builtin` backend. `values` is defensively copied, so
/// the series is independent of the caller's array.
pub fn Series::from_bools(name : String, values : Array[Bool]) -> Series {
  Series::from_builtin(name, @column.BuiltinColumn::from_bools(values))
}

///|
/// Build a `Bool` series where `None` entries are nulls.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_bool_options(
  name : String,
  values : Array[Bool?],
) -> Series {
  Series::from_builtin(name, @column.BuiltinColumn::from_bool_options(values))
}

///|
/// Build a `String` series from raw values (no nulls). `String` is
/// non-numeric, so it lands on the `Builtin` backend. `values` is defensively
/// copied, so the series is independent of the caller's array.
///
/// Raises `InvalidOperation` when the cells' combined UTF-8 payload passes
/// the string layout's bound of `2^31 - 1` bytes — no `Int32`-offset buffer
/// can index more, so the build refuses rather than wraps (reachable only
/// with multi-gigabyte resident strings).
pub fn Series::from_strings(
  name : String,
  values : Array[String],
) -> Series raise @types.DataError {
  Series::from_builtin(name, @column.BuiltinColumn::from_strings(values))
}

///|
/// Build a `String` series where `None` entries are nulls. Raises
/// `InvalidOperation` past the string layout's `2^31 - 1` payload-byte
/// bound, exactly as `Series::from_strings` does.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_string_options(
  name : String,
  values : Array[String?],
) -> Series raise @types.DataError {
  Series::from_builtin(name, @column.BuiltinColumn::from_string_options(values))
}

///|
/// The one public nullable constructor, spelled for a statically-typed
/// language: the cells carry their own nullness as `Scalar`, and the
/// column's dtype is `dtype~` when given, or the dtype of the first cell
/// that *names* one (`Scalar::named_dtype`) when not. The null-free
/// `from_ints` / `from_floats` / `from_bools` / `from_strings` constructors
/// stay the typed fast path; this is the door for cells that may be null —
/// including `Scalar::Date`, which has no other public constructor.
///
/// Every non-null cell must carry the target dtype exactly — an `Int` cell in
/// a `Float` column is a `cast`, not a construction, so it `raise`s
/// `TypeMismatch(Expected(target, got, name))` here (on the first offending
/// cell, in cell order). Two targets cannot be inferred and `raise` instead:
/// a cell list whose every cell is null or names no dtype (an empty list, a
/// struct with a null field) without `dtype~` has nothing to decide from
/// (`InvalidOperation`), and `dtype~ = Null` names no physical column
/// (`Unsupported`). A nullable series lands on the general-purpose `Builtin`
/// backend, like every `from_*_options` build.
pub fn Series::from_scalars(
  name : String,
  cells : Array[@types.Scalar],
  dtype? : @types.DataType,
) -> Series raise @types.DataError {
  let target : @types.DataType = match dtype {
    Some(d) => d
    None => {
      let mut found : @types.DataType? = None
      for cell in cells {
        // The inference reads the same naming rule the build enforces
        // (`Scalar::named_dtype`): a cell whose dtype names no type — an
        // empty list, a struct with a null field — is passed over, since
        // it fits any dtype of its shape, and a struct names one only
        // when *every* field does (a struct's dtype spells each field).
        match cell.named_dtype() {
          Some(d) => {
            found = Some(d)
            break
          }
          None => ()
        }
      }
      match found {
        Some(d) => d
        None =>
          raise @types.DataError::InvalidOperation(
            "cannot infer a dtype for column \"\{name}\": every cell is null or names no dtype (an empty list, a struct of nulls); pass dtype~ to lock one",
          )
      }
    }
  }
  let n = cells.length()
  match target {
    @types.DataType::Int => {
      let b = @column.ColumnBuilder::new_i64(target, n)
      for cell in cells {
        match cell {
          @types.Scalar::Null => @column.ColumnBuilder::push_i64(b, 0L, false)
          @types.Scalar::Int(v) => @column.ColumnBuilder::push_i64(b, v, true)
          other =>
            raise @types.DataError::TypeMismatch(
              @types.TypeMismatchDetail::Expected(target, other.dtype(), name),
            )
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(b))
    }
    @types.DataType::Float => {
      let b = @column.ColumnBuilder::new_f64(n)
      for cell in cells {
        match cell {
          @types.Scalar::Null => @column.ColumnBuilder::push_f64(b, 0.0, false)
          @types.Scalar::Float(v) => @column.ColumnBuilder::push_f64(b, v, true)
          other =>
            raise @types.DataError::TypeMismatch(
              @types.TypeMismatchDetail::Expected(target, other.dtype(), name),
            )
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(b))
    }
    @types.DataType::Bool => {
      let b = @column.ColumnBuilder::new_bool(n)
      for cell in cells {
        match cell {
          @types.Scalar::Null =>
            @column.ColumnBuilder::push_bool(b, false, false)
          @types.Scalar::Bool(v) => @column.ColumnBuilder::push_bool(b, v, true)
          other =>
            raise @types.DataError::TypeMismatch(
              @types.TypeMismatchDetail::Expected(target, other.dtype(), name),
            )
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(b))
    }
    @types.DataType::String =>
      Series::from_string_options(
        name,
        typed_cells(cells, target, name, cell => {
          if cell is @types.Scalar::String(v) {
            Some(v)
          } else {
            None
          }
        }),
      )
    @types.DataType::Date => {
      let b = @column.ColumnBuilder::new_i64(target, n)
      for cell in cells {
        match cell {
          @types.Scalar::Null => @column.ColumnBuilder::push_i64(b, 0L, false)
          @types.Scalar::Date(v) => @column.ColumnBuilder::push_i64(b, v, true)
          other =>
            raise @types.DataError::TypeMismatch(
              @types.TypeMismatchDetail::Expected(target, other.dtype(), name),
            )
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(b))
    }
    @types.DataType::Timestamp => {
      let b = @column.ColumnBuilder::new_i64(target, n)
      for cell in cells {
        match cell {
          @types.Scalar::Null => @column.ColumnBuilder::push_i64(b, 0L, false)
          @types.Scalar::Timestamp(v) =>
            @column.ColumnBuilder::push_i64(b, v, true)
          other =>
            raise @types.DataError::TypeMismatch(
              @types.TypeMismatchDetail::Expected(target, other.dtype(), name),
            )
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(b))
    }
    @types.DataType::Decimal => {
      let b = @column.ColumnBuilder::new_decimal(n)
      for cell in cells {
        match cell {
          @types.Scalar::Null =>
            @column.ColumnBuilder::push_decimal(b, @types.Dec128::nan(), false)
          @types.Scalar::Decimal(v) =>
            @column.ColumnBuilder::push_decimal(b, v, true)
          other =>
            raise @types.DataError::TypeMismatch(
              @types.TypeMismatchDetail::Expected(target, other.dtype(), name),
            )
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(b))
    }
    @types.DataType::Duration => {
      let b = @column.ColumnBuilder::new_i64(target, n)
      for cell in cells {
        match cell {
          @types.Scalar::Null => @column.ColumnBuilder::push_i64(b, 0L, false)
          @types.Scalar::Duration(v) =>
            @column.ColumnBuilder::push_i64(b, v, true)
          other =>
            raise @types.DataError::TypeMismatch(
              @types.TypeMismatchDetail::Expected(target, other.dtype(), name),
            )
        }
      }
      Series::from_builtin(name, @column.ColumnBuilder::finish(b))
    }
    @types.DataType::Null =>
      raise @types.DataError::Unsupported(
        "cannot build a column of dtype Null: \{name}",
      )
    @types.DataType::List(_) | @types.DataType::Struct(_) => {
      // The strict rule above, one level down: a present cell must fit
      // the dtype's whole shape (its elements and fields included), and
      // the first cell that does not names the refusal.
      for cell in cells {
        if !(cell is @types.Scalar::Null) && !target.fits_value(cell) {
          raise @types.DataError::TypeMismatch(
            @types.TypeMismatchDetail::Expected(target, cell.dtype(), name),
          )
        }
      }
      Series::from_builtin(
        name,
        @column.BuiltinColumn::from_scalars(target, cells, name~),
      )
    }
  }
}

///|
/// Decode `Scalar` cells into the typed optional cells a nullable constructor
/// takes: `Scalar::Null` becomes `None`, a cell `decode` recognises is
/// unwrapped, and anything else `raise`s
/// `TypeMismatch(Expected(target, got, name))`. Cells are visited in order, so
/// the reported cell is the first offending one.
fn[T] typed_cells(
  cells : Array[@types.Scalar],
  target : @types.DataType,
  name : String,
  decode : (@types.Scalar) -> T?,
) -> Array[T?] raise @types.DataError {
  cells.map(cell => {
    match cell {
      @types.Scalar::Null => None
      c =>
        match decode(c) {
          Some(v) => Some(v)
          None =>
            raise @types.DataError::TypeMismatch(
              @types.TypeMismatchDetail::Expected(target, c.dtype(), name),
            )
        }
    }
  })
}

///|
/// Build a `Date` series from optional raw day-counts (whole days since the
/// Unix epoch, `1970-01-01` = day `0`), `None` entries nulls. The date face
/// of the shared `I64` buffer constructor: the cells are the same `Int64`
/// buffer an int column carries, with date semantics on read — the registry's
/// per-dtype lift turns a cell back into a `Scalar::Date`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_date_options(
  name : String,
  values : Array[Int64?],
) -> Series {
  Series::from_builtin(
    name,
    @column.BuiltinColumn::from_i64_options(@types.DataType::Date, values),
  )
}

///|
/// Build a `Timestamp` series from optional raw microsecond-counts (whole
/// microseconds since the Unix epoch, `1970-01-01T00:00:00` = microsecond
/// `0`), `None` entries nulls. The timestamp face of the shared `I64` buffer
/// constructor: the cells are the same `Int64` buffer an int column carries,
/// with timestamp semantics on read — the registry's per-dtype lift turns a
/// cell back into a `Scalar::Timestamp`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_timestamp_options(
  name : String,
  values : Array[Int64?],
) -> Series {
  Series::from_builtin(
    name,
    @column.BuiltinColumn::from_i64_options(@types.DataType::Timestamp, values),
  )
}

///|
/// Build a `Duration` series from optional raw microsecond spans (whole
/// microseconds, negative for a backwards span), `None` entries nulls.
/// The duration face of the shared `I64` buffer constructor: the cells
/// are the same `Int64` buffer an int column carries, with span
/// semantics on read — the registry's per-dtype lift turns a cell back
/// into a `Scalar::Duration`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_duration_options(
  name : String,
  values : Array[Int64?],
) -> Series {
  Series::from_builtin(
    name,
    @column.BuiltinColumn::from_i64_options(@types.DataType::Duration, values),
  )
}

///|
/// Build a `Decimal` series from optional `Dec128` cells, `None` entries
/// nulls — the decimal dtype's own buffer, every cell the IEEE value it
/// is (a 34-digit coefficient with its own exponent, the exceptional
/// shapes included).
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_decimals(
  name : String,
  values : Array[@types.Dec128?],
) -> Series {
  Series::from_builtin(name, @column.BuiltinColumn::from_dec_options(values))
}

// ── Inspection ────────────────────────────────────────────────────────

///|
/// Column name.
pub fn Series::name(self : Series) -> String {
  self.name
}

///|
/// Logical dtype. Delegates to the underlying column so the two never
/// drift apart.
pub fn Series::dtype(self : Series) -> @types.DataType {
  self.storage.dtype()
}

///|
/// Number of cells (valid plus null).
pub fn Series::len(self : Series) -> Int32 {
  self.storage.len()
}

///|
/// `true` when the series has zero cells.
pub fn Series::is_empty(self : Series) -> Bool {
  self.storage.is_empty()
}

///|
/// Number of null cells.
pub fn Series::null_count(self : Series) -> Int32 {
  self.storage.null_count()
}

///|
/// Whether any **present** cell holds the IEEE `NaN` — a `Float` or a
/// `Decimal` column can (a null cell is missing, not NaN; the other
/// dtypes' cells are finite by construction). A direct buffer scan with
/// no boxing: the fill that consults it either returns the series
/// verbatim or pays the full re-materialisation, and a NaN-free column
/// deserves the former. Total.
pub fn Series::has_nan(self : Series) -> Bool {
  // The two floating dtypes hold a `NaN`; every other dtype's cells are
  // finite by construction. The validity array is built inside the two
  // arms: a non-floating column never reads it, so it skips the O(n)
  // allocation entirely.
  match (self.dtype(), self.storage.data()) {
    (@types.DataType::Float, @column.ColumnData::F64(buf)) => {
      let validity = self.storage.validity()
      for i in 0..<buf.length() {
        if @buffer.Bitmap::is_valid_total(validity, i) && buf[i].is_nan() {
          return true
        }
      }
      false
    }
    (@types.DataType::Decimal, @column.ColumnData::Dec(buf)) => {
      let validity = self.storage.validity()
      for i in 0..<buf.length() {
        if @buffer.Bitmap::is_valid_total(validity, i) && buf[i].is_nan() {
          return true
        }
      }
      false
    }
    (_, _) => false
  }
}

///|
/// Replace every present `NaN` cell with `value` in a floating column — a
/// `Float` column's NaN cells or a `Decimal` column's NaN cells (converted
/// through the correctly-rounded `from_double`), leaving nulls, finite
/// values and ±∞ untouched. Any other column is returned as is. Reads the
/// typed buffer and validity bitmap directly; the rebuilt column takes the
/// usual gather-style backend canonicalisation (an all-valid numeric result
/// lands on `Numeric`).
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::fill_nan_cells(self : Series, value : Double) -> Series {
  match (self.dtype(), self.storage.data()) {
    (@types.DataType::Float, @column.ColumnData::F64(buf)) => {
      let validity = self.storage.validity()
      let builder = @column.ColumnBuilder::new_f64(self.len())
      for i in 0..<self.len() {
        let present = @buffer.Bitmap::is_valid_total(validity, i)
        let cell = if present { buf[i] } else { 0.0 }
        @column.ColumnBuilder::push_f64(
          builder,
          if present && cell.is_nan() {
            value
          } else {
            cell
          },
          present,
        )
      }
      Series::from_builder(self.name, builder).try_column_to_numeric()
    }
    (@types.DataType::Decimal, @column.ColumnData::Dec(buf)) => {
      let validity = self.storage.validity()
      let dec_value = @types.Dec128::from_double(value)
      let builder = @column.ColumnBuilder::new_decimal(self.len())
      for i in 0..<self.len() {
        let present = @buffer.Bitmap::is_valid_total(validity, i)
        let cell = if present { buf[i] } else { @types.Dec128::nan() }
        @column.ColumnBuilder::push_decimal(
          builder,
          if present && cell.is_nan() {
            dec_value
          } else {
            cell
          },
          present,
        )
      }
      Series::from_builder(self.name, builder).try_column_to_numeric()
    }
    (_, _) => self
  }
}

///|
/// Whether cell `i` is null. Out-of-bounds indices bubble the
/// underlying `IndexOutOfBounds` error.
pub fn Series::is_null(self : Series, i : Int32) -> Bool raise @types.DataError {
  self.storage.is_null(i)
}

///|
/// Read cell `i` as a `Scalar` (`Null` for null cells) — the bracket
/// spelling `s[0]`. Out-of-bounds indices bubble the underlying
/// `IndexOutOfBounds` error; a negative index does **not** wrap
/// from the end (MoonBit indexing convention — the slice spelling `s[-1:]`
/// is where negatives count from the end).
#alias("_[_]")
pub fn Series::get(
  self : Series,
  i : Int32,
) -> @types.Scalar raise @types.DataError {
  self.storage.get(i)
}

///|
/// Materialise every cell as a `Scalar` (`Null` for null cells), in order.
/// Total — reads the backing array and validity mask once. Renderers (CSV
/// / JSON / Markdown) use this to walk a column without a per-cell
/// bounds-checked `get`. Each present cell lifts through the dtype registry
/// (`scalar_of`), so an `I64`-riding dtype like `Date` surfaces its own
/// `Scalar` variant, not the buffer's.
pub fn Series::to_scalars(self : Series) -> Array[@types.Scalar] {
  let valid = self.validity_bools()
  let data = self.storage.data()
  let dtype = self.dtype()
  Array::makei(valid.length(), i => {
    if valid[i] {
      @column.scalar_of(dtype, data, i)
    } else {
      @types.Scalar::Null
    }
  })
}

///|
/// Iterate the cells lazily, in row order — the `for cell in s` spelling.
/// Each step yields one `Scalar`, `Null` for a null cell, lifted through
/// the same dtype-registry read `to_scalars` performs per batch: an
/// I64-riding dtype like `Date` surfaces its own variant, not the
/// buffer's. The one-pass materialising read stays `to_scalars`' job (the
/// renderers use it); this is the streaming counterpart — a cell at a
/// time, with the `Iter` combinator family (`map`, `filter`, `fold`, …)
/// reachable without paying for the intermediate array. Yielding a boxed
/// cell is the standard shape for this surface — one variant carries every
/// cell, nulls included.
pub fn Series::iter(self : Series) -> Iter[@types.Scalar] {
  let len = self.len()
  let valid = self.validity_bools()
  let data = self.storage.data()
  let dtype = self.dtype()
  let mut i = 0
  Iter(
    fn() {
      guard i < len else { None }
      let cell = if valid[i] {
        @column.scalar_of(dtype, data, i)
      } else {
        @types.Scalar::Null
      }
      i += 1
      Some(cell)
    },
    size_hint=len,
  )
}

///|
/// Expose the underlying `ColumnStorage`. The one caller outside this package
/// is the kernel layer, which walks `data()` — alongside the mask
/// `validity_bools` hands it — to run a
/// column pass without `Scalar` boxing; `frame` and above never call it — they
/// hold the `Series`.
/// The type handed back is `ColumnStorage` rather than a bare
/// `BuiltinColumn`; the `data()` / `validity()` surface is the same either
/// way, so a column-reading call site does not care which backend it got.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::storage(self : Series) -> @column.ColumnStorage {
  self.storage
}

///|
/// Return a copy of this series with a different column name. Storage
/// is shared (immutable), so this is `O(1)`.
pub fn Series::rename(self : Series, new_name : String) -> Series {
  { name: new_name, storage: self.storage, }
}
