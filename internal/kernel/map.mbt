///|
/// The `map` escape hatch (`map_elements` / `map_many`): apply an opaque host
/// closure row by row across the already-evaluated inputs, then project the
/// result cells onto a dtype — the first cell that *names* a dtype fixes it
/// (`infer_cells_dtype`; a null names none, and neither does a nested value
/// whose shape leaves a position unnamed), an `Int`/`Float` mix promotes to
/// `Float` (`promote_mixed_int_float`), and a result that names nothing falls
/// back to the leftmost input's *logical dtype* — any input, a literal as much
/// as a column. `infer_cells_dtype` is shared with grouped `agg`.

///|
/// Apply a `Map` node's opaque closure `f` across its already-evaluated
/// inputs — the evaluator pushes each input's `Series` onto the value stack
/// before this combiner runs, so a failing input (unknown column, dtype
/// mismatch) has already propagated. The inputs are stretched to a common
/// height: any column-tall input fixes it (all share the node's `scope`, so a
/// non-1 length is `|scope|`), while all-length-1 inputs (or none at all) keep
/// height 1 — the literal / aggregation broadcast rule. Each row hands `f` one
/// cell per input, in order, a null cell as `Scalar::Null`; `f` runs for every
/// row and may `raise`.
///
/// The output dtype is inferred from the first non-null `Scalar` the closure
/// returns, then `scalars_to_series` projects the cells onto it (an off-type
/// cell becomes null; an all-valid numeric result converges onto `Numeric`).
/// An all-null or empty result has no non-null cell to fix the dtype, so it
/// borrows the leftmost input's *logical dtype* as the type witness and yields
/// an all-null (or empty) column of that dtype — a null-returning map is
/// tolerated. Any input serves as that witness, a literal included:
/// it is the leftmost *evaluated input*, not the leftmost column read. Only the
/// dtype is borrowed, never the input's storage
/// backend: `scalars_to_series` lands the result on the backend its own content
/// implies, so an all-null result stays `Builtin` however the input was stored,
/// and an empty numeric one converges onto `Numeric`. Only a **zero-input** map
/// with no non-null cell (e.g.
/// `map_many([], _ => Null)`) has no dtype witness and raises `Unsupported`,
/// like the `Null` literal. The column is named after the leftmost input (or
/// `"literal"` when there are none) — the data-side mirror of the naming rule
/// `ExprNode::output_name` states; the name is transitory (the consuming verb
/// renames the column through the AST rule) and no behaviour keys off it.
pub fn eval_map_apply(
  evaluated : Array[Series],
  f : (Array[@types.Scalar]) -> @types.Scalar raise @types.DataError,
) -> Series raise @types.DataError {
  let mut height = 1
  for s in evaluated {
    if s.len() != 1 {
      height = s.len()
    }
  }
  let columns : Array[Array[@types.Scalar]] = []
  for s in evaluated {
    columns.push(broadcast_series(s, height).to_scalars())
  }
  let width = columns.length()
  let cells : Array[@types.Scalar] = []
  for i in 0..<height {
    cells.push(f(Array::makei(width, k => columns[k][i])))
  }
  let name = if evaluated.is_empty() { "literal" } else { evaluated[0].name() }
  // A closure returning a mix of `Int` and `Float` unifies to `Float`, as the
  // arithmetic engine does, rather than nulling the minority type.
  let cells = promote_mixed_int_float(cells)
  // No non-null cell fixes the dtype when either the scope is empty (a 0-row
  // frame with a column input calls the closure zero times) or every result
  // cell is null. In both cases fall back to the leftmost input's own dtype as
  // the witness, yielding an empty or all-null column of that dtype rather
  // than raising — so `map` survives an empty frame, and an all-null map is
  // tolerated the same way, mirroring that
  // input's dtype as `name` already mirrors its name. `evaluated.get(0)` is any
  // input, literal included — what a witness needs is a dtype, not a frame
  // column. Only a zero-input map (nothing to borrow a dtype from, e.g.
  // `map_many([], _ => Null)`) has no witness and raises `Unsupported`, like a
  // `Null` literal.
  let probe = match infer_cells_dtype(cells) {
    Some(p) => Some(p)
    None => evaluated.get(0).map(lead => lead.dtype())
  }
  match probe {
    Some(p) => scalars_to_series(p, name, cells)
    None =>
      raise @types.DataError::Unsupported(
        "cannot infer the dtype of a map result with no non-null cell and no input expression: no Null-dtype column backend",
      )
  }
}

///|
/// The output-column dtype probe for a list of result cells: the first
/// cell that names a dtype fixes it (`Int` / `Float` / `Bool` / `String` /
/// the temporal dtypes / `Decimal`, and a `List` / `Struct` only when
/// `Scalar::named_dtype` says its whole shape is named); an empty cell list,
/// or one whose every cell is a null or an unnamed nested value, yields
/// `None`. `Scalar::Null` carries no dtype, and neither does an empty list
/// (its dtype would spell `List(Null)`) or a struct with a null field — both
/// fit any dtype of their shape, so they never fix one, which is why the
/// result is an `Option` rather than a `DataType::Null`. Reading
/// `Scalar::named_dtype` here is what lets the declared dtype / probe win:
/// the builder cannot build a column under a dtype that names no type.
/// Shared by the `Map` evaluator (which falls back to the leftmost input's
/// dtype, raising only when there is no input at all), the `over` stitch
/// (which falls back to the per-group dtype) and grouped `agg` (which falls
/// back to the reduction's empty-scope probe).
pub fn infer_cells_dtype(cells : Array[@types.Scalar]) -> @types.DataType? {
  for cell in cells {
    match cell {
      @types.Scalar::Int(_) => return Some(@types.DataType::Int)
      @types.Scalar::Float(_) => return Some(@types.DataType::Float)
      @types.Scalar::Bool(_) => return Some(@types.DataType::Bool)
      @types.Scalar::String(_) => return Some(@types.DataType::String)
      @types.Scalar::Date(_) => return Some(@types.DataType::Date)
      @types.Scalar::Timestamp(_) => return Some(@types.DataType::Timestamp)
      @types.Scalar::Duration(_) => return Some(@types.DataType::Duration)
      @types.Scalar::Decimal(_) => return Some(@types.DataType::Decimal)
      // A nested cell fixes the dtype only when its whole shape names one:
      // an empty list or a struct with a null field names no type, so it is
      // passed over like a null rather than handing the builder a
      // `List(Null)` / a null-typed field it would refuse to build.
      @types.Scalar::List(_) | @types.Scalar::Struct(_) =>
        match cell.named_dtype() {
          Some(d) => return Some(d)
          None => ()
        }
      @types.Scalar::Null => ()
    }
  }
  None
}

///|
/// Whether the map result cells contain both `Int` and `Float` — the one
/// heterogeneity the engine resolves by promotion (`Int -> Float`, as in
/// `eval_arith` / `eval_ternary`) rather than by nulling the minority type.
/// `Bool` / `String` and other dtypes never participate in promotion.
fn map_mixes_int_and_float(cells : Array[@types.Scalar]) -> Bool {
  let mut has_int = false
  let mut has_float = false
  for c in cells {
    match c {
      @types.Scalar::Int(_) => has_int = true
      @types.Scalar::Float(_) => has_float = true
      @types.Scalar::Bool(_)
      | @types.Scalar::String(_)
      | @types.Scalar::Date(_)
      | @types.Scalar::Timestamp(_)
      | @types.Scalar::Duration(_)
      | @types.Scalar::Decimal(_)
      | @types.Scalar::List(_)
      | @types.Scalar::Struct(_)
      | @types.Scalar::Null => ()
    }
  }
  has_int && has_float
}

///|
/// Promote a mixed `Int`/`Float` cell list to all-`Float` — the engine's
/// `Int -> Float` unification (as in `eval_arith` / `eval_ternary`) — so the
/// minority type is promoted rather than nulled by the first-non-null-cell
/// projection in `infer_cells_dtype`. Non-`Int`/`Float` cells are left
/// untouched (and when `Int` and `Float` are not both present, `cells` is
/// returned unchanged).
pub fn promote_mixed_int_float(
  cells : Array[@types.Scalar],
) -> Array[@types.Scalar] {
  // Return the unpromoted list via an early `return`, not an `else { cells }`
  // block: to the lexical array-copy boundary guard a bare `{ cells }` block is
  // indistinguishable from record-shorthand retention of a public `Array`
  // parameter, which it (rightly, by its conservative design) rejects.
  guard map_mixes_int_and_float(cells) else { return cells }
  cells.map(c => {
    match c {
      @types.Scalar::Int(v) => @types.Scalar::Float(v.to_double())
      @types.Scalar::Float(_)
      | @types.Scalar::Bool(_)
      | @types.Scalar::String(_)
      | @types.Scalar::Date(_)
      | @types.Scalar::Timestamp(_)
      | @types.Scalar::Duration(_)
      | @types.Scalar::Decimal(_)
      | @types.Scalar::List(_)
      | @types.Scalar::Struct(_)
      | @types.Scalar::Null => c
    }
  })
}
