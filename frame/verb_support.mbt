// The scaffolding the verbs rebuild a frame through — the package-private
// constructors and the expression classifier shared by the verb files, kept
// apart from the type core (the type, its public constructors, and the
// accessors) so each verb family stands on its own. The row-window family
// rebuilds through `with_same_schema` alone and borrows `is_identity_perm`
// besides. Consumers:
//
//   - `from_parts_with_fields` ← select / drop / with_columns / with_row_index
//     (and, through it, the `from_parts` seam io builds frames from)
//   - `with_same_schema`       ← the row-window verbs (head / tail / slice /
//     gather), fill_null, reverse, unique
//   - `carried_field`          ← select / with_columns
//   - `with_renamed_fields`    ← rename / rename_with
//   - `resolve_subset_columns` ← drop / drop_nulls / unique
//   - `is_identity_perm`       ← gather's no-op short-circuit; the expression
//     evaluator's whole-frame scope detection shares it
//   - `identity_scope`         ← every verb that evaluates expressions
//     against an unfiltered frame (the projections, the key materialisers,
//     the sort and join keys, the window verbs)
//   - `claim_eval_rename`      ← select / with_columns
//
// A new verb starts here: pick the rebuild path that matches what it changes
// (rows only, an edited field vector, renamed fields) instead of
// reconstructing one.

///|
/// The whole-frame evaluation scope — the identity permutation
/// `[0, nrows)` — the one spelling of the fact that a verb evaluates its
/// expressions against every row in order. The expression evaluator's
/// whole-frame detection (`is_identity_perm`) is this value's read-side
/// twin.
fn identity_scope(n : Int32) -> Array[Int32] {
  Array::makei(n, i => i)
}

///|
/// Claim one expression's output name, evaluate it, and read the field it
/// carries — the shared body of `select`'s and `with_columns`' expression
/// loops. The name is claimed before the expression runs — one list, one
/// error, either verb — so a duplicate surfaces as the duplicate it is
/// even when the second expression would also fail to evaluate. The
/// broadcast height and where the column lands stay with the caller:
/// `select` defers the broadcast to the height it computes from every
/// result, `with_columns` broadcasts to the frame and places by the
/// schema's index. (`group_by` / `pivot` materialise keys in the other
/// order — evaluated, then named — a deliberate difference their own
/// helper carries.)
fn DataFrame::claim_eval_rename(
  self : DataFrame,
  expr : @expr.Expr,
  seen : @flat_map.FlatHashSet[String],
  source_fields : Array[@types.Field],
  scope : Array[Int32],
) -> (String, Series, @types.Field) raise @types.DataError {
  let name = expr.output_name()
  if seen.contains(name) {
    raise @types.DataError::DuplicateColumn(name)
  }
  ignore(seen.insert(name))
  let column = eval_expr(expr, self, scope)
  let field = self.carried_field(source_fields, expr, column, name)
  (name, column.rename(name), field)
}

///|
/// `from_parts` under a caller-supplied field vector — the constructor behind
/// the projections that *carry* metadata rather than re-derive it (`select`,
/// `drop`, `with_columns`). `fields` is index-aligned with `columns` and
/// agrees with each column's name and dtype; what it can differ in is the
/// declared `nullable`, which a derived field would reset to the `Field`
/// constructor default. Re-validated through `Schema::Schema`, so a repeated
/// name still raises `DuplicateColumn`.
fn DataFrame::from_parts_with_fields(
  columns : Array[Series],
  fields : Array[@types.Field],
  nrows : Int32,
) -> DataFrame raise @types.DataError {
  let columns = columns.copy()
  // INV5, closed here rather than asked of the caller. For a frame with
  // columns the length check below already forces a non-negative height (no
  // `Series` is shorter than empty), but it is vacuous at zero columns —
  // exactly the shape this constructor exists to build — so `N×0` is the one
  // case where a stray negative would reach a `DataFrame` and stay there.
  if nrows < 0 {
    raise @types.DataError::InvalidOperation(
      "a frame's row count cannot be negative: \{nrows}",
    )
  }
  // The first column that disagrees answers with the pair of lengths —
  // which column it was rides the caller's own iteration order, but how
  // far off it sat is the half an `all` would have thrown away.
  for c in columns {
    if c.len() != nrows {
      raise @types.DataError::LengthMismatch(nrows, c.len())
    }
  }
  // INV1, closed here too: the schema's index maps a name onto a position
  // in the column vector, so an arity mismatch would leave `get_column`'s
  // index either past the vector (an abort, not a raise) or naming the
  // wrong column. The docstring holds the caller to the contract; a caller
  // that slips is answered with the frame's own error vocabulary.
  if fields.length() != columns.length() {
    raise @types.DataError::LengthMismatch(fields.length(), columns.length())
  }
  let schema = @types.Schema::Schema(fields)
  { schema, columns, nrows, }
}

///|
/// Rebuild the frame from `new_cols` and `nrows`, reusing this frame's schema
/// verbatim. The schema-preserving constructor behind the row-only transforms
/// (`head` / `tail` / `slice` / `gather` / `fill_null` / `reverse` / `unique`):
/// the column values or backing change but the names and dtypes do not, so the
/// schema — and the name→position index it carries — stays valid, and these
/// never pay to rebuild it through `DataFrame::DataFrame` (`O(n)`, and able to
/// raise). Total — the caller guarantees `new_cols` still matches the schema
/// and carries `nrows` rows each.
///
/// Spelt as a struct update so that a field added to `DataFrame` later is
/// carried over by default — only what a row transform actually changes is
/// named here.
fn DataFrame::with_same_schema(
  self : DataFrame,
  new_cols : Array[Series],
  nrows : Int32,
) -> DataFrame {
  { ..self, columns: new_cols, nrows, }
}

///|
/// Peel every top-level `Alias` layer off `expr`, returning the node beneath.
/// A cursor rather than the call stack: `with_alias` stacks without bound, so
/// a recursive peel would overflow on a deep one — the same reason every
/// other expression walk in the engine is iterative. The single statement of
/// the alias-peel rule; the consumers that classify the node beneath it
/// (`projection_source` and `bare_col_agg`) share it
/// instead of each re-deriving the loop and its reason.
fn strip_alias_layers(expr : @ir.ExprNode) -> @ir.ExprNode {
  let mut node = expr
  for ;; {
    match node {
      @ir.ExprNode::Alias(inner, _) => node = inner
      _ => break
    }
  }
  node
}

///|
/// The column an expression only *renames*, if any. `col("x")` reads column
/// `x` and changes nothing about its cells; `col("x").with_alias("y")` changes
/// nothing but the name. Every other expression computes — including `cast`,
/// which keeps the cells but not the dtype — so it has no source column whose
/// metadata the result could inherit.
///
/// Written without a wildcard so a new `ExprNode` variant has to state whether it
/// is a pure rename rather than defaulting to "no".
fn projection_source(expr : @ir.ExprNode) -> String? {
  // `Alias` is listed for exhaustiveness though `strip_alias_layers` never
  // returns one — the match stays wildcard-free, so a new variant must
  // state whether it is a pure rename.
  match strip_alias_layers(expr) {
    @ir.ExprNode::Col(name) => Some(name)
    @ir.ExprNode::Alias(_, _)
    | @ir.ExprNode::Lit(_)
    | @ir.ExprNode::LitSeries(_)
    | @ir.ExprNode::Binary(_, _, _)
    | @ir.ExprNode::Unary(_, _)
    | @ir.ExprNode::Agg(_, _)
    | @ir.ExprNode::Str(_, _)
    | @ir.ExprNode::Positional(_, _)
    | @ir.ExprNode::Diff(_, _)
    | @ir.ExprNode::Clip(_, _, _)
    | @ir.ExprNode::Cast(_, _)
    | @ir.ExprNode::Ternary(_, _, _)
    | @ir.ExprNode::FillNull(_, _)
    | @ir.ExprNode::FillNan(_, _)
    | @ir.ExprNode::IsIn(_, _)
    | @ir.ExprNode::IsBetween(_, _, _, _)
    | @ir.ExprNode::Map(_, _, _)
    | @ir.ExprNode::MapBatches(_, _, _, _)
    | @ir.ExprNode::Over(_, _) => None
  }
}

///|
/// The `Field` a projected column carries. An expression that only renames a
/// column leaves its cells untouched, so the result keeps that column's
/// declared `nullable` under the output name; a computed one gets a field
/// derived from the result, whose flag is the `Field` constructor default.
///
/// `source_fields` is the frame's own field vector, materialised once by the
/// caller rather than per expression. A named source column is always present:
/// the expression was evaluated against this frame first, and a name the frame
/// lacks raised `ColumnNotFound` there — so the total `index_maybe` probe can
/// never miss, and an error-branching lookup would be dead code.
fn DataFrame::carried_field(
  self : DataFrame,
  source_fields : Array[@types.Field],
  expr : @expr.Expr,
  column : Series,
  name : String,
) -> @types.Field {
  let carried = match projection_source(expr.node()) {
    Some(src) => self.schema.index_maybe(src).map(i => source_fields[i])
    None => None
  }
  match carried {
    Some(field) => field.rename(name)
    None => @types.Field::Field(name, column.dtype())
  }
}

///|
/// Rebuild the frame under an edited field vector — the rename verbs' sibling
/// of `with_same_schema`. `fields` is index-aligned with the column vector and
/// differs from `self.schema`'s only in the field *names* (`rename` /
/// `rename_with` map each through `Field::rename`), so this re-validates it
/// through `Schema::Schema` — `raise DuplicateColumn(name)` on the first repeat —
/// which also builds the fresh name→position index the moved names need, and
/// retitles each column to its field's name. Row count and column order are
/// untouched.
///
/// Carrying the fields rather than re-deriving them through `DataFrame::DataFrame` is
/// what keeps a renamed column's metadata: that constructor names every field
/// with the `Field` constructor default, resetting a declared `nullable = false`,
/// while a rename by contract changes nothing but the name.
fn DataFrame::with_renamed_fields(
  self : DataFrame,
  fields : Array[@types.Field],
) -> DataFrame raise @types.DataError {
  let schema = @types.Schema::Schema(fields)
  // `fields` is index-aligned with the column vector, so `columns[i]` is
  // in-bounds and the rebuilt schema mirrors the columns name-for-name.
  let new_cols = fields.mapi((i, f) => self.columns[i].rename(f.name()))
  { schema, columns: new_cols, nrows: self.nrows, }
}

///|
/// Resolve a `subset` selector — an `Array[Expr]` of column keys — to the named
/// columns, validating in order. Each key names a column through
/// `Expr::output_name` (a bare `col("x")` names `"x"`, an alias names the
/// alias), and `get_column` raises `ColumnNotFound` on the first name absent
/// from the frame, before any per-row work runs. The key expression is **never
/// evaluated** — only its output name is consulted — the shared "name-only"
/// contract behind the `subset` of `drop`, `drop_nulls`, and `unique`. A
/// repeated key resolves the same column twice; each caller absorbs that (a
/// collapsing drop set, an AND of validity masks, a repeated group-key cell).
/// The keys arrive as a borrowed view — resolution reads each name once and
/// never retains the caller's array.
fn DataFrame::resolve_subset_columns(
  self : DataFrame,
  keys : ArrayView[@expr.Expr],
) -> Array[Series] raise @types.DataError {
  keys.map(key => self.get_column(key.output_name()))
}

///|
/// Whether `indices` is the identity permutation `[0, 1, ..., nrows - 1]` —
/// the case where a gather reproduces the frame unchanged. Lets `gather`
/// short-circuit a no-op copy (an already-ordered `sort`, a `filter`
/// that keeps every row). Fails fast: a length mismatch or the first
/// out-of-place index returns `false` before the rest is scanned. The
/// expression evaluator reuses it to detect a whole-frame scope.
fn is_identity_perm(indices : Array[Int32], nrows : Int32) -> Bool {
  if indices.length() != nrows {
    return false
  }
  for i in 0..<indices.length() {
    if indices[i] != i {
      return false
    }
  }
  true
}
