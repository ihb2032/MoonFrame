// The window-function evaluator behind `Expr::over` — the one place a
// frame-tall expression reads its own grouping. The keys evaluate against
// the whole frame (identity scope), rows partition through the same row
// table `group_by` builds (first-appearance order, a null key its own
// group — invisible here, since the output stitches back in row order),
// and the inner expression evaluates once per group through the ordinary
// evaluator under the group's row scope. The stitch rule is the length
// contract's window half: a group-length result lands cell-for-cell, a
// length-1 result (an aggregation) broadcasts over the group, anything
// else is the caller's shape error.

///|
/// Evaluate one window: partition `df`'s rows by `keys`, evaluate `inner`
/// once per group, and stitch the per-group results back into one
/// frame-tall column. The output keeps the inner expression's own name
/// (the naming verb renames through `output_name`). A window nesting a
/// window — in its inner or in a key — refuses, as does a group result
/// whose length is neither the group's own nor one.
fn eval_over(
  df : DataFrame,
  inner : @ir.ExprNode,
  keys : Array[@ir.ExprNode],
) -> Series raise @types.DataError {
  if contains_window(inner) {
    raise @types.DataError::InvalidOperation(
      "an over window cannot nest inside another",
    )
  }
  for key in keys {
    if contains_window(key) {
      raise @types.DataError::InvalidOperation(
        "an over window cannot appear in another window's keys",
      )
    }
  }
  let n = df.nrows()
  // The keys evaluate against the whole frame, broadcast to frame height
  // the way `group_by`'s own key expressions do — and they evaluate even
  // when the frame has no rows, so a bad key column name raises
  // `ColumnNotFound` on a 0-row frame exactly as it does on any other
  // (`group_by`'s reading; the groups an empty frame lacks would otherwise
  // swallow the error).
  let identity = identity_scope(n)
  let key_columns : Array[Series] = []
  for key in keys {
    let evaluated = eval_expr(@expr.Expr::of_node(key), df, identity)
    key_columns.push(@kernel.broadcast_series(evaluated, n))
  }
  // A frame with no rows has no groups to evaluate; the inner still runs
  // once over the empty frame so the output column carries the dtype the
  // windowed expression produces. The result is a zero-row column: a
  // window is frame-tall, and an aggregation's empty-scope probe answers
  // one cell, which is a dtype witness — not a row this frame has.
  if n == 0 {
    let probe = eval_expr(@expr.Expr::of_node(inner), df, identity)
    return scalars_to_series(probe.dtype(), probe.name(), [])
  }
  // The partition: the same columnar row table `group_by` builds — group
  // ids in first-appearance order, each group's rows in ascending row
  // order — so the null-key and NaN-folding rules cannot drift between the
  // two.
  let table = @rowhash.RowTable::build(key_columns, n)
  let groups = table.group_index()
  let ng = table.ngroups()
  // Stitch: each group's result lands back at the group's own rows, a
  // length-1 result broadcast within the group. `output_rows` indexes the
  // group results concatenated in group order — the typed stitch below
  // gathers through it when every group answers one dtype. Groups
  // evaluate the same expression, but a `map` closure can answer a
  // different dtype per group — the boxed fallback then promotes an
  // `Int`/`Float` disagreement and nulls any other cell it cannot
  // express, the grouped `agg` rule, so the first group's dtype survives
  // only as the fallback's witness when the stitched cells name no dtype
  // of their own (an empty list, a struct of nulls).
  let mut dtype = @types.DataType::Null
  let mut first = true
  let mut uniform = true
  let parts : Array[Series] = []
  let output_rows : Array[Int32] = Array::make(n, 0)
  let mut total = 0
  let rows : Array[Int32] = []
  for gid in 0..<ng {
    rows.clear()
    let mut row = groups.group_head(gid)
    while row >= 0 {
      rows.push(row)
      row = groups.next_row(row)
    }
    let part = eval_expr(@expr.Expr::of_node(inner), df, rows)
    let g = rows.length()
    if part.len() != g && part.len() != 1 {
      raise @types.DataError::InvalidOperation(
        "an over expression returned \{part.len()} cells for a group of \{g} rows (a group-length or single-cell result is required)",
      )
    }
    if first {
      dtype = part.dtype()
      first = false
    } else if part.dtype() != dtype {
      uniform = false
    }
    let broadcast = part.len() == 1
    for r = 0; r < g; r = r + 1 {
      output_rows[rows[r]] = total + (if broadcast { 0 } else { r })
    }
    total = total + part.len()
    parts.push(part)
  }
  let out_name = @expr.Expr::of_node(inner).output_name()
  if uniform {
    let stacked = @series.concat_series(parts, out_name, dtype)
    return stacked.gather_series(output_rows)
  }
  // Cross-group dtype stitching rides the same promotion-and-projection
  // the grouped `agg` and `map` evaluators use: an `Int` group beside a
  // `Float` group promotes to `Float` (the arithmetic engine's rule)
  // rather than raising a misleading `TypeMismatch`, and the tolerant
  // projection (`scalars_to_series`) nulls a minority cell it cannot
  // express — a `Decimal` cell beside cells of another dtype lands as
  // null, like `map`'s own mixed result does.
  let cells : Array[@types.Scalar] = Array::makei(n, _ => @types.Scalar::Null)
  for gid in 0..<ng {
    rows.clear()
    let mut row = groups.group_head(gid)
    while row >= 0 {
      rows.push(row)
      row = groups.next_row(row)
    }
    let part = parts[gid]
    let g = rows.length()
    let part_cells = part.to_scalars()
    for r = 0; r < g; r = r + 1 {
      cells[rows[r]] = part_cells[if part.len() == 1 { 0 } else { r }]
    }
  }
  let cells = @kernel.promote_mixed_int_float(cells)
  let witness = @kernel.infer_cells_dtype(cells).unwrap_or(dtype)
  scalars_to_series(witness, out_name, cells)
}

///|
/// Whether a tree carries a window anywhere — the nesting fence. Walks
/// the same shape encoding every engine walk rides; total and iterative.
fn contains_window(root : @ir.ExprNode) -> Bool {
  let stack : Array[@ir.ExprNode] = [root]
  for ;; {
    match stack.pop() {
      None => return false
      Some(node) =>
        if node is @ir.ExprNode::Over(_, _) {
          return true
        } else {
          node.each_child(k => stack.push(k))
        }
    }
  }
}
