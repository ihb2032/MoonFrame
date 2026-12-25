// The storage-backend machine: everything that reads or changes which
// backend a column sits on, in four faces —
//
//   - converge  `try_column_to_numeric`   the total content → `Numeric` move
//     that every canonicalising path lands through
//   - preserve  `preserve_backend`        re-converge a freshly rebuilt
//     column to its source's backend instead of deriving one from content
//   - read      `validity_bools`          a column's validity as a dense
//     `Array[Bool]`, skipping the synthetic bitmap a `Numeric` column has
//     none of
//   - assert    `Series::storage_kind` /
//     `Series::is_canonical`              the invariant readers `frame`'s
//     tests assert through (declared exceptions: no production caller
//     outside this package)
//
// The `pub` entries are `#doc(hidden)` + `#internal(engine)` engine seams,
// with pinned signatures and consumers. The
// differential parity harness guards exactly this
// machine: the same cells must behave identically whichever backend they
// sit on.

///|
/// Best-effort, **total** move of one column onto the `Numeric` fast-path
/// backend: an all-valid Int / Float `Builtin` column is wrapped on
/// `NumericColumn`; every other column — already `Numeric` or `Constant`,
/// carrying nulls, or non-numeric — is returned unchanged. This is the whole
/// of how a column reaches that backend after construction: the
/// canonicalisation in the row gathers (`gather_series` / `Series::gather` /
/// `gather_series_opt`), in `preserve_backend`, and in the expression
/// engine's computed-column convergence. Total by design, so a column that
/// cannot move is simply kept rather than failing (and rather than leaving a
/// dead error arm, `feedback_lib_no_abort`). The validity check reads the
/// bitmap's all-valid marker in `O(1)` and the move shares the existing
/// buffer view through the zero-copy `NumericColumn` ownership constructors,
/// so a converged column is an `O(1)` wrapper rather than an array copy.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::try_column_to_numeric(self : Series) -> Series {
  match self.storage.kind() {
    @column.StorageKind::Numeric
    | @column.StorageKind::Constant
    | @column.StorageKind::Dictionary => self
    @column.StorageKind::Builtin =>
      match self.storage.data() {
        // The `Numeric` backend is dtype-less: only a *numeric* dtype (the
        // registry's `numeric` flag) with no nulls may converge onto it, so
        // an all-valid `Date` column — also I64-typed, also null-free —
        // keeps its `Builtin` buffer instead of losing its identity on the
        // fast path.
        @column.ColumnData::I64(a) if self.dtype().is_numeric() &&
          @buffer.Bitmap::is_all_valid(self.storage.validity()) =>
          Series::new(
            self.name,
            @column.ColumnStorage::Numeric(
              @column.NumericColumn::from_raw_ints(a),
            ),
          )
        @column.ColumnData::F64(a) if @buffer.Bitmap::is_all_valid(
            self.storage.validity(),
          ) =>
          Series::new(
            self.name,
            @column.ColumnStorage::Numeric(
              @column.NumericColumn::from_raw_floats(a),
            ),
          )
        // Everything else stays `Builtin` as-is: a null-free Int / Float
        // column never reaches this arm (its guard passed), so the arm
        // carries the I64 temporal riders (`Date` / `Timestamp` / `Duration`,
        // numericity false), any null-carrying Int / Float, and Bool / String.
        @column.ColumnData::I64(_)
        | @column.ColumnData::F64(_)
        | @column.ColumnData::Bool(_)
        | @column.ColumnData::Utf8(_)
        // The decimal buffer has no Numeric convergence — Decimal is
        // not numeric — so the column stays as it is, as does a nested
        // column: its body holds children, not one unboxed array.
        | @column.ColumnData::Dec(_)
        | @column.ColumnData::List(_)
        | @column.ColumnData::Struct(_) => self
      }
  }
}

///|
/// Re-converge a freshly rebuilt (`Builtin`-backed) column to `source`'s
/// backend: a `Numeric` source's all-valid rebuild moves back onto the
/// `Numeric` fast path, a `Builtin` (or `Constant`) source's stays `Builtin`.
/// This is the *preserve* class — the transforms that must hold their
/// source's backend rather than derive one
/// from content, `fill_null` being the one that needs it (its filled column is
/// built straight on `Builtin`, except the all-null constant collapse that
/// never reaches this call). A caller whose input already canonicalised —
/// the join assembly, over a gathered result — gets a no-op passthrough; the
/// slices preserve the backend by sharing the validity bitmap and never reach
/// here.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::preserve_backend(self : Series, rebuilt : Series) -> Series {
  match self.storage.kind() {
    @column.StorageKind::Numeric => rebuilt.try_column_to_numeric()
    @column.StorageKind::Builtin
    | @column.StorageKind::Constant
    | @column.StorageKind::Dictionary => rebuilt
  }
}

///|
/// Materialise a column's validity as a dense `Array[Bool]` (`true = valid`)
/// for a bounded scan. The `Numeric` arm builds the all-`true` array
/// directly and the `Constant` arm fills one repeated bit, skipping the
/// synthetic all-valid / all-null `Bitmap` that `ColumnStorage::validity()`
/// would allocate — a `Numeric` column is present in every slot by
/// construction, and a `Constant` is present in every slot or none.
/// Equivalent to `storage.validity().to_bools()` but without the intermediate
/// bitmap on the fast path. The row-level scanners (`sort` and `drop_nulls`;
/// `group_by` and `join` build keys from `key_cells` instead) and the
/// elementwise expression kernels (the frame evaluator and the kernel layer,
/// whose operands are frequently `Numeric`) read the mask by plain index, so
/// they share this instead of each repacking a throwaway bitmap for a
/// `Numeric` or `Constant` column. Takes the `Series`, not its storage, so a
/// caller reads a column's validity without naming the storage layer.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::validity_bools(self : Series) -> Array[Bool] {
  let storage = self.storage
  match storage {
    @column.ColumnStorage::Numeric(_) => Array::make(storage.len(), true)
    @column.ColumnStorage::Builtin(_) => storage.validity().to_bools()
    @column.ColumnStorage::Constant(c) => {
      let valid = !c.value().is_null()
      Array::make(storage.len(), valid)
    }
    @column.ColumnStorage::Dictionary(_) => storage.validity().to_bools()
  }
}

///|
/// Which storage backend currently backs this column: `Numeric` for the
/// all-valid unboxed fast path (built by `from_ints` / `from_floats`, and
/// preserved through structural transforms), `Builtin` otherwise.
///
/// No production code outside this package calls it — the packages above
/// choose a backend through `try_column_to_numeric` / `preserve_backend`
/// rather than by asking. It stays `pub` for the *assertions*: "an operator's
/// output backend is a function of its content" is engine-wide behaviour, and
/// the operators live in `frame`, whose tests are a separate package and can
/// only observe the backend through a `pub` reader. That is a declared
/// exception in the seam guard's allowlist, not a precedent — the documented
/// contract for an `#internal(engine)` seam.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::storage_kind(self : Series) -> @column.StorageKind {
  self.storage.kind()
}

///|
/// Whether this column sits on its **canonical** storage backend — the fixed
/// point of `try_column_to_numeric`, the representation every
/// content-determined transform (`gather` / `drop_nulls` / `filter`
/// and the expression engine's computed columns) lands its result on.
///
/// A column is canonical unless it is a `Builtin` column that is both
/// all-valid *and* numeric (`Int` / `Float`): that lone shape can move onto
/// the unboxed `Numeric` fast path losslessly, so a content-determined
/// transform never leaves a result there. Every other shape is already
/// canonical — a `Numeric` column (all-valid Int / Float by construction), a
/// `Builtin` column carrying a null (a `NumericColumn` has no validity bitmap
/// to record it), or any non-numeric `Builtin` column (`Bool` / `String` /
/// `Date` / `Timestamp` / `Duration` / `Decimal` / `List` / `Struct` — the
/// fast path is numeric-only).
///
/// This is the representation invariant the query optimizer relies on for
/// `collect ≡ eager` — a derived column's backend is a function of its
/// *content*, not of how it was produced — surfaced as a predicate so tests
/// can assert it directly instead of pinning a specific `storage_kind`. It
/// mirrors `try_column_to_numeric` arm for arm: `is_canonical` is `true`
/// exactly when that total move is a backend no-op. The `ColumnData` match is
/// wildcard-free, so a future dtype must decide here whether it converges onto
/// `Numeric`. A backend-preserving transform (`slice` / `head`) can still
/// return a non-canonical column when its source was one — the invariant
/// governs the content-determined path, not every column. The converse
/// direction exists too: `fill_null` preserves its source's backend by
/// design, so filling the nulls out of a canonical (`Builtin`, nullable)
/// `Int` column returns an all-valid `Builtin` column — non-canonical
/// from a canonical source, because that transform's contract is
/// preservation, not convergence.
///
/// Like every invariant predicate in this repository it has no production
/// caller: what it is *for* is being asserted, once per transform that claims
/// to produce a canonical column. That is why it stays `pub` while the
/// backend-forcing helpers around it did not, and it is listed as such in the
/// seam guard's allowlist.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::is_canonical(self : Series) -> Bool {
  match self.storage.kind() {
    @column.StorageKind::Numeric
    | @column.StorageKind::Constant
    | @column.StorageKind::Dictionary => true
    @column.StorageKind::Builtin =>
      if !@buffer.Bitmap::is_all_valid(self.storage.validity()) {
        // A null forces the bitmap-backed `Builtin` backend — already canonical.
        true
      } else {
        match self.storage.data() {
          // An I64 buffer is non-canonical only when its dtype is numeric:
          // a null-free Date column also rides I64, but the registry's
          // numeric flag keeps `try_column_to_numeric` off it, so `Builtin`
          // is its canonical backend — exactly the arm-for-arm mirror the
          // docstring above promises.
          @column.ColumnData::I64(_) if !self.dtype().is_numeric() => true
          @column.ColumnData::I64(_) | @column.ColumnData::F64(_) => false
          @column.ColumnData::Bool(_)
          | @column.ColumnData::Utf8(_)
          | @column.ColumnData::Dec(_)
          | @column.ColumnData::List(_)
          | @column.ColumnData::Struct(_) => true
        }
      }
  }
}

///|
/// Constant column construction seam: wrap one repeated scalar — or
/// `Scalar::Null` for an all-null column — of `dtype` and length `len`.
/// `None` when the dtype has no constant form (`Null` / nested `List` /
/// `Struct`), when a non-null `value`'s dtype differs from `dtype`, or when
/// repeating a long `String` would pass the string payload bound, so callers
/// fall back to a dense gather that keeps its own refusal.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_constant(
  name : String,
  dtype : @types.DataType,
  value : @types.Scalar,
  len : Int32,
) -> Series? {
  match @column.ConstantColumn::new(dtype, value, len) {
    Some(c) => Some(Series::new(name, @column.ColumnStorage::Constant(c)))
    None => None
  }
}

///|
/// Dictionary column construction seam: wrap a finished `DictionaryColumn`
/// under `name`. The column already carries its logical dtype, shared value
/// set, codes and validity; the backend is transparent to the supported API
/// (`dtype` / `get` / `to_scalars` behave like its dense twin).
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_dictionary(
  name : String,
  column : @column.DictionaryColumn,
) -> Series {
  Series::new(name, @column.ColumnStorage::Dictionary(column))
}

///|
/// Wrap a finished column builder under `name` — the engine seam the kernel
/// layer builds nullable result columns through, without materialising
/// `Option`-boxed cell arrays or naming the column layer's storage type in a
/// public package's interface.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_builder(
  name : String,
  builder : @column.ColumnBuilder,
) -> Series {
  Series::from_builtin(name, @column.ColumnBuilder::finish(builder))
}

///|
/// Wrap a freshly built all-valid `Int` buffer as a `Numeric` column without
/// copying — the all-valid fast-path output seam for numeric kernels.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_raw_numeric_ints(
  name : String,
  data : ArrayView[Int64],
) -> Series {
  Series::new(
    name,
    @column.ColumnStorage::Numeric(@column.NumericColumn::from_raw_ints(data)),
  )
}

///|
/// Wrap a freshly built all-valid `Float` buffer as a `Numeric` column
/// without copying — the `Float` twin of `from_raw_numeric_ints`.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_raw_numeric_floats(
  name : String,
  data : ArrayView[Double],
) -> Series {
  Series::new(
    name,
    @column.ColumnStorage::Numeric(@column.NumericColumn::from_raw_floats(data)),
  )
}

///|
/// Wrap a freshly built all-valid `Bool` buffer as a `Builtin` column without
/// copying — the all-valid fast-path output seam for comparison and probe
/// kernels.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Series::from_raw_all_valid_bools(
  name : String,
  data : ArrayView[Bool],
) -> Series {
  Series::from_builtin(
    name,
    @column.BuiltinColumn::from_raw_bools(
      data,
      @buffer.Bitmap::all_valid(data.length()),
    ),
  )
}
