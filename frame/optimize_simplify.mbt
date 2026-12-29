// The simplification rule: fold a column-free subtree into the literal it
// always evaluates to, then apply safe algebraic identities bottom-up.
// Folding is *fold-or-keep* — the candidate subtree is evaluated through the
// engine's own evaluator (the `evaluate_column_free` seam), and only a
// successful evaluation replaces the subtree; a raising one leaves it
// verbatim, so the errors a failing plan reports come from the same
// expression at the same stage as as-built. The folded value and the
// collected value are the same computation by construction — one evaluator,
// one input — so the fold cannot diverge from execution. The algebraic
// identities are value-preserving by construction too: they only drop a
// wrapper or a neutral connective whose operand is proven `Bool`-valued, so
// no dtype error or evaluation step disappears that the as-built tree ran.

///|
/// One subtree's fold outcome: the (possibly rewritten) node, whether the
/// subtree is now a bare literal, and whether anything below or at this node
/// changed. The literal flag is what a parent reads to decide whether it has
/// become a fold candidate itself; `changed` reports whether any rewrite
/// occurred during the sweep.
priv struct Folded {
  node : @ir.ExprNode
  lit : Bool
  changed : Bool
}

///|
/// Fold an expression's column-free subtrees into literals. The foldable
/// vocabulary is the row-local pointwise operators — arithmetic, comparison,
/// logic, the unary transforms, the string namespace, casts, ternaries, fills,
/// `clip`, and the set/interval probes — because for those, evaluating a
/// column-free instance once on an empty frame is exactly what evaluating it
/// at collect time does (a column-free tree is length-1 at any scope height,
/// the all-constant projection rule). Deliberately outside it: a `Col` (reads
/// a frame), an `Alias` (its child folds, while the wrapper itself stays so
/// the output name is kept), an `Agg` (its cell reduces a whole scope, not the
/// empty one the fold would consult), a `LitSeries` (it *is* data, of its own
/// length), a `Positional` / `Diff` (its cells move with the broadcast height
/// a scope gives its operand), an `Over` window (opaque), and a `Map` /
/// `MapBatches` (the closure would run at optimize time and stop running at
/// collect — an observable change for an impure closure, and `explain`
/// already runs the optimizer, so it would run twice). Their subtrees are
/// left untouched as whole units. Where a node is not folded to a literal
/// (column-free or not), the safe algebraic identities (`simplify_algebraic`)
/// then run on the rebuilt node. The walk rides the shared gated
/// post-order fold — `fold_descends` is the opacity gate, iterative and
/// total at any depth.
fn fold_expr(expr : @expr.Expr) -> (@expr.Expr, Bool) {
  let top = expr
    .node()
    .fold_postorder_opaque(
      fold_descends,
      // An excluded unit, or a bare column: kept verbatim, never literal.
      node => { node, lit: node is @ir.ExprNode::Lit(_), changed: false, },
      (node, kids) => fold_node(node, kids),
    )
  (@expr.Expr::of_node(top.node), top.changed)
}

///|
/// Whether the walk descends into this node's children. The opaque units are
/// the closure carriers (`Map` / `MapBatches`) and window wrappers (`Over`) —
/// their subtrees are left whole, so their inputs are never walked (the header
/// of `fold_expr` states why). An `Agg` / `Positional` node cannot fold itself, but its operand
/// subtree is ordinary pointwise material: a literal-only subtree inside it
/// folds like anywhere else, so the walk descends and `fold_node` fences
/// only the node's own fold.
fn fold_descends(node : @ir.ExprNode) -> Bool {
  match node {
    @ir.ExprNode::Col(_)
    | @ir.ExprNode::Lit(_)
    | @ir.ExprNode::LitSeries(_)
    | @ir.ExprNode::Map(_, _, _)
    | @ir.ExprNode::MapBatches(_, _, _, _) => false
    @ir.ExprNode::Binary(_, _, _)
    | @ir.ExprNode::Unary(_, _)
    | @ir.ExprNode::Str(_, _)
    | @ir.ExprNode::Cast(_, _)
    | @ir.ExprNode::Alias(_, _)
    | @ir.ExprNode::Ternary(_, _, _)
    | @ir.ExprNode::FillNull(_, _)
    | @ir.ExprNode::FillNan(_, _)
    | @ir.ExprNode::Diff(_, _)
    | @ir.ExprNode::Clip(_, _, _)
    | @ir.ExprNode::IsIn(_, _)
    | @ir.ExprNode::IsBetween(_, _, _, _)
    | @ir.ExprNode::Agg(_, _)
    | @ir.ExprNode::Positional(_, _) => true
    // A window is a closed unit like a closure carrier: folding inside it
    // would rewrite a per-group subtree against the whole frame's
    // literals, a different question than the one its cells answer.
    @ir.ExprNode::Over(_, _) => false
  }
}

///|
/// One node's simplification step: rebuild it over its (already simplified)
/// children, fold it when every child is now a literal (the engine evaluator
/// decides, and a raising evaluation keeps the node as rebuilt), and then
/// apply the safe algebraic identities. Its license is the fold-or-keep and
/// Bool-proven contract on the file header. This is the one place an
/// optimizer rule rewrites expression content.
fn fold_node(node : @ir.ExprNode, kids : Array[Folded]) -> Folded {
  let all_lit = kids.all(k => k.lit)
  let below_changed = kids.any(k => k.changed)
  // The node rebuilt over folded children, when any child moved — the
  // shared shape rebuild, exhaustive over the variant set in the AST
  // package (`rebuild_children`); the shapes the walk never descends into
  // never reach it, their subtrees having moved nothing.
  let rebuilt : @ir.ExprNode = if below_changed {
    let new_kids = kids.map(k => k.node)
    node.rebuild_children(new_kids)
  } else {
    node
  }
  // `Alias` is a naming boundary: the alias is the column's output name, so
  // folding the node away would rename it (a `1 as one` that folds to a bare
  // literal changes the collected schema). Its children fold; the node
  // itself stays. An `Agg` reduces a whole scope, a `Positional` reads the
  // broadcast height, and a `Diff` reads its neighbour rows — none may
  // consult the empty frame the fold uses — and a bare `Lit` is already a
  // literal (folding it again would report a change that moved nothing).
  if all_lit &&
    !(node is @ir.ExprNode::Alias(_, _) ||
    node is @ir.ExprNode::Agg(_, _) ||
    node is @ir.ExprNode::Positional(_, _) ||
    node is @ir.ExprNode::Diff(_, _) ||
    node is @ir.ExprNode::Lit(_)) {
    match evaluate_column_free(@expr.Expr::of_node(rebuilt)) {
      // A null result stays a subtree: `Lit(Null)` is the one literal the
      // engine cannot materialise (no Null-dtype column backend), so
      // folding to it would turn a collectable null cell into an
      // `Unsupported` the as-built plan never raises — and the algebraic
      // identities below only fire on Bool-proven operands, which no
      // null-valued literal tree is.
      Some(@types.Scalar::Null) => ()
      Some(value) =>
        return { node: @ir.ExprNode::Lit(value), lit: true, changed: true, }
      // The fold raises, so the subtree stays — the error it carries must
      // surface at collect exactly where the as-built plan reports it.
      None => ()
    }
  }
  match simplify_algebraic(rebuilt) {
    Some(simplified) =>
      return {
        node: simplified,
        lit: simplified is @ir.ExprNode::Lit(_),
        changed: true,
      }
    None => ()
  }
  { node: rebuilt, lit: false, changed: below_changed, }
}

///|
/// The Bool value a literal node carries, when the node is a Bool literal —
/// how the algebraic rules spot the neutral connectives' operands.
fn bool_literal_value(node : @ir.ExprNode) -> Bool? {
  if node is @ir.ExprNode::Lit(@types.Scalar::Bool(value)) {
    Some(value)
  } else {
    None
  }
}

///|
/// Whether the node's evaluation, whenever it completes without raising,
/// produces a `Bool` result — the proof the algebraic rules need before
/// dropping a negation or a neutral connective, since rewriting a non-Bool
/// operand would delete the dtype error the as-built tree raises. The
/// result-dtype guarantees cover the six comparisons, the two connectives,
/// negation and the validity / value probes, the four Bool-valued string
/// predicates, the membership and range probes, and an `Alias` of a
/// Bool-valued operand; everything else is unproven (conservatively kept).
fn bool_valued(node : @ir.ExprNode) -> Bool {
  match node {
    @ir.ExprNode::Binary(op, _, _) =>
      match op {
        @ir.BinOp::Eq
        | @ir.BinOp::Ne
        | @ir.BinOp::Lt
        | @ir.BinOp::Le
        | @ir.BinOp::Gt
        | @ir.BinOp::Ge
        | @ir.BinOp::And
        | @ir.BinOp::Or => true
        _ => false
      }
    @ir.ExprNode::Unary(op, _) =>
      match op {
        @ir.UnOp::Not
        | @ir.UnOp::IsNull
        | @ir.UnOp::IsNotNull
        | @ir.UnOp::IsNan
        | @ir.UnOp::IsNotNan
        | @ir.UnOp::IsFinite
        | @ir.UnOp::IsInfinite => true
        _ => false
      }
    @ir.ExprNode::Str(op, _) =>
      match op {
        @ir.StrOp::Contains(_)
        | @ir.StrOp::StartsWith(_)
        | @ir.StrOp::EndsWith(_)
        | @ir.StrOp::ContainsRegex(_) => true
        _ => false
      }
    @ir.ExprNode::IsIn(_, _) | @ir.ExprNode::IsBetween(_, _, _, _) => true
    @ir.ExprNode::Alias(inner, _) => bool_valued(inner)
    _ => false
  }
}

///|
/// The safe algebraic identities, applied after the constant fold:
/// - a redundant alias — `Alias(Col(name), name)` or a same-name alias over
///   an alias — neither renames nor computes anything, so the wrapper drops;
/// - `Not(Not(x))` over a Bool-valued operand is `x` (Kleene negation is an
///   involution), and the Bool proof keeps the inner negation's dtype check
///   from disappearing;
/// - `Not(IsNull(x))` / `Not(IsNotNull(x))` are `IsNotNull(x)` / `IsNull(x)`
///   — the validity probes are exact complements and total on every dtype;
/// - `Not(a == b)` / `Not(a != b)` are `a != b` / `a == b` — the equality
///   comparison kernel is its own complement including nulls and IEEE NaN
///   (`Ne` is true where `Eq` is false, on NaN too), and both spellings
///   run the same `compare` kernel so their errors are identical;
/// - a `true` literal on either side of `And` (a `false` literal of `Or`)
///   leaves a Bool-valued other operand unchanged;
/// - a Bool literal compared for equality or inequality against a
///   Bool-valued operand folds to the operand or its `Not`: `x == true` and
///   `x != false` to `x`, `x == false` and `x != true` to `Not(x)`,
///   either literal position alike — Kleene nullability, the evaluation
///   order and the operand's own errors are unchanged, and `Not` on a
///   Bool-valued operand is total.
/// Each rewrite returns the replacement node, or `None` to keep the node.
fn simplify_algebraic(node : @ir.ExprNode) -> @ir.ExprNode? {
  match node {
    @ir.ExprNode::Alias(inner, name) =>
      match inner {
        @ir.ExprNode::Col(column) =>
          if column == name {
            Some(inner)
          } else {
            None
          }
        @ir.ExprNode::Alias(_, inner_name) =>
          if inner_name == name {
            Some(inner)
          } else {
            None
          }
        _ => None
      }
    @ir.ExprNode::Unary(@ir.UnOp::Not, inner) =>
      match inner {
        @ir.ExprNode::Unary(@ir.UnOp::IsNull, operand) =>
          Some(@ir.ExprNode::Unary(@ir.UnOp::IsNotNull, operand))
        @ir.ExprNode::Unary(@ir.UnOp::IsNotNull, operand) =>
          Some(@ir.ExprNode::Unary(@ir.UnOp::IsNull, operand))
        @ir.ExprNode::Unary(@ir.UnOp::Not, operand) =>
          if bool_valued(operand) {
            Some(operand)
          } else {
            None
          }
        @ir.ExprNode::Binary(@ir.BinOp::Eq, left, right) =>
          Some(@ir.ExprNode::Binary(@ir.BinOp::Ne, left, right))
        @ir.ExprNode::Binary(@ir.BinOp::Ne, left, right) =>
          Some(@ir.ExprNode::Binary(@ir.BinOp::Eq, left, right))
        _ => None
      }
    @ir.ExprNode::Binary(@ir.BinOp::And, left, right) =>
      simplify_and(left, right)
    @ir.ExprNode::Binary(@ir.BinOp::Or, left, right) => simplify_or(left, right)
    @ir.ExprNode::Binary(@ir.BinOp::Eq, left, right) =>
      simplify_bool_compare(left, right, true)
    @ir.ExprNode::Binary(@ir.BinOp::Ne, left, right) =>
      simplify_bool_compare(left, right, false)
    _ => None
  }
}

///|
/// The Bool-literal equality / inequality identities: comparing a
/// Bool-valued operand against a `true` / `false` literal is the operand
/// itself when the literal agrees with the polarity (`== true`, `!= false`)
/// and its Kleene `Not` otherwise. Either literal position folds alike; a
/// non-Bool-literal side or an unproven operand stays.
fn simplify_bool_compare(
  left : @ir.ExprNode,
  right : @ir.ExprNode,
  equal : Bool,
) -> @ir.ExprNode? {
  match (bool_literal_value(left), bool_literal_value(right)) {
    (Some(flag), _) =>
      if bool_valued(right) {
        Some(bool_compare_result(right, flag, equal))
      } else {
        None
      }
    (_, Some(flag)) =>
      if bool_valued(left) {
        Some(bool_compare_result(left, flag, equal))
      } else {
        None
      }
    _ => None
  }
}

///|
/// The rewritten operand of a Bool-literal comparison: the operand itself
/// when the literal equals the polarity's neutral flag (`true` for `Eq`,
/// `false` for `Ne`), its `Not` otherwise. Total over the two flags.
fn bool_compare_result(
  operand : @ir.ExprNode,
  flag : Bool,
  equal : Bool,
) -> @ir.ExprNode {
  if flag == equal {
    operand
  } else {
    @ir.ExprNode::Unary(@ir.UnOp::Not, operand)
  }
}

///|
/// The `And` identity: `true` on either side of a Bool-valued operand is
/// neutral under Kleene conjunction (the three-valued truth table agrees
/// with the operand on null as well as on true / false). Any other literal
/// or an unproven operand stays.
fn simplify_and(left : @ir.ExprNode, right : @ir.ExprNode) -> @ir.ExprNode? {
  match bool_literal_value(left) {
    Some(true) => if bool_valued(right) { Some(right) } else { None }
    _ =>
      match bool_literal_value(right) {
        Some(true) => if bool_valued(left) { Some(left) } else { None }
        _ => None
      }
  }
}

///|
/// The `Or` identity: `false` on either side of a Bool-valued operand is
/// neutral under Kleene disjunction, `simplify_and`'s dual.
fn simplify_or(left : @ir.ExprNode, right : @ir.ExprNode) -> @ir.ExprNode? {
  match bool_literal_value(left) {
    Some(false) => if bool_valued(right) { Some(right) } else { None }
    _ =>
      match bool_literal_value(right) {
        Some(false) => if bool_valued(left) { Some(left) } else { None }
        _ => None
      }
  }
}

///|
/// Fold one expression when its rewrite is available — the `Option` shape
/// keeps "unchanged" cheap for the caller (no second array built for the
/// common no-fold expression).
fn fold_one(expr : @expr.Expr) -> (@expr.Expr?, Bool) {
  let (folded, changed) = fold_expr(expr)
  if changed {
    (Some(folded), true)
  } else {
    (None, false)
  }
}

///|
/// Fold every expression in a list under the shared rewrite's changed flag.
fn fold_list(exprs : Array[@expr.Expr]) -> (Array[@expr.Expr], Bool) {
  map_expr_list(exprs, fold_one)
}

///|
/// The folding and algebraic-simplification rule over a plan: every
/// expression a stage carries — a filter's predicates, a selection's or
/// `with_columns` list, a sort's or top-k keys, an aggregate's keys and
/// aggregations — has its column-free subtrees folded and its safe
/// algebraic identities applied. Node order and stage shape are untouched,
/// so the push-down passes' placement decisions survive verbatim; only
/// expression content moves, under the fold-or-keep and Bool-proven
/// contracts. Join expressions are deliberately left for a later batch (the
/// key pairs ride inside the options record, and no query shape has asked
/// yet). The walk is the shared post-order rebuild — total, iterative.
fn LogicalPlan::simplify_expressions(self : LogicalPlan) -> (LogicalPlan, Bool) {
  self.rebuild_postorder(
    source => (Scan(source), false),
    (op, child) => {
      let (input, input_changed) = child
      let (new_op, op_changed) = op.map_exprs(e => fold_one(e))
      (Unary(input, new_op), input_changed || op_changed)
    },
    (options, left, right) => {
      let (l, l_changed) = left
      let (r, r_changed) = right
      (Join(l, r, options), l_changed || r_changed)
    },
    (keys, exprs, below) => {
      let (input, input_changed) = below
      let (new_keys, k_changed) = fold_list(keys)
      let (new_exprs, e_changed) = fold_list(exprs)
      (
        Aggregate(input, new_keys, new_exprs),
        input_changed || k_changed || e_changed,
      )
    },
    (keys, op2, below) => {
      let (input, input_changed) = below
      let (new_keys, k_changed) = fold_list(keys)
      (AggregateAll(input, new_keys, op2), input_changed || k_changed)
    },
  )
}

///|
/// Apply a rewrite to every expression a unary frame operation carries,
/// rebuilding the operation only when a rewrite came back. The foldable
/// half of the `FrameOp` vocabulary; the remaining ops carry no expressions
/// (or, for `Drop` / `Unique` / `DropNulls`, only bare column-reference
/// lists with nothing to fold) and pass through as themselves.
fn FrameOp::map_exprs(
  self : FrameOp,
  f : (@expr.Expr) -> (@expr.Expr?, Bool),
) -> (FrameOp, Bool) {
  match self {
    Select(exprs) => {
      let (out, changed) = map_expr_list(exprs, f)
      (Select(out), changed)
    }
    WithColumns(exprs) => {
      let (out, changed) = map_expr_list(exprs, f)
      (WithColumns(out), changed)
    }
    Filter(predicates) => {
      let (out, changed) = map_expr_list(predicates, f)
      (Filter(out), changed)
    }
    Sort(by) => {
      let mut changed = false
      let out : Array[(@expr.Expr, Bool, Bool)] = []
      for key in by {
        let (expr, desc, nulls) = key
        let (folded, moved) = f(expr)
        match folded {
          Some(e) => {
            out.push((e, desc, nulls))
            changed = true
          }
          None => out.push(key)
        }
        changed = changed || moved
      }
      (Sort(out), changed)
    }
    TopK(n, by, nulls) => {
      let (out, changed) = map_expr_list(by, f)
      (TopK(n, out, nulls), changed)
    }
    BottomK(n, by, nulls) => {
      let (out, changed) = map_expr_list(by, f)
      (BottomK(n, out, nulls), changed)
    }
    Drop(_)
    | Rename(_)
    | RenameWith(_)
    | Reverse
    | WithRowIndex(_, _)
    | Head(_)
    | Tail(_)
    | Slice(_, _)
    | GatherEvery(_, _)
    | Unique(_, _)
    | DropNulls(_)
    | FillNull(_)
    | FillNullDir(_, _)
    | FillNan(_)
    | Pivot(_, _, _, _)
    | Unpivot(_, _, _, _)
    | Reduce(_) => (self, false)
  }
}

///|
/// Apply a rewrite to every expression in a list under a `changed` flag.
fn map_expr_list(
  exprs : Array[@expr.Expr],
  f : (@expr.Expr) -> (@expr.Expr?, Bool),
) -> (Array[@expr.Expr], Bool) {
  let mut changed = false
  let out : Array[@expr.Expr] = []
  for expr in exprs {
    let (folded, moved) = f(expr)
    match folded {
      Some(e) => {
        out.push(e)
        changed = true
      }
      None => out.push(expr)
    }
    changed = changed || moved
  }
  (out, changed)
}
