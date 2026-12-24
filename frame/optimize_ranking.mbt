// The ranking rewrite rule: `Sort(by)` followed by `Head(k)` becomes the
// ranking selection the same pipeline spells — `TopK` for a uniformly
// descending key list, `BottomK` for a uniformly ascending one — when
// `k >= 0`, every key carries `nulls_last = true`, and the key directions
// agree. The rewrite is exact: `top_k` / `bottom_k` evaluate the same key
// expressions over the whole frame, pin nulls last, sort by the same stable
// order (ties keep input order), and take the same clamped `k` rows. A
// negative `k` stays a window (eager `head` drops from the far end, while a
// negative ranking `k` raises at collect), as does a mixed-direction or
// nulls-first sort key list (the ranking verbs take one direction and pin
// nulls last) and an empty key list (rankings require at least one key).
// The walk is the shared post-order rebuild — total, iterative, DAG-safe.

///|
/// The ranking keys of a sort key list, when the list can be expressed as a
/// `TopK` / `BottomK` key list: non-empty, every key sharing one direction,
/// and every key placing nulls last. Returns `(descending, expressions)`.
fn ranking_sort_keys(
  by : Array[(@expr.Expr, Bool, Bool)],
) -> (Bool, Array[@expr.Expr])? {
  if by.is_empty() {
    return None
  }
  let descending = by[0].1
  let keys : Array[@expr.Expr] = []
  for key in by {
    let (expr, direction, nulls_last) = key
    if direction != descending || !nulls_last {
      return None
    }
    keys.push(expr)
  }
  Some((descending, keys))
}

///|
/// The ranking rewrite rule over the whole plan.
fn LogicalPlan::sort_head_to_ranking(self : LogicalPlan) -> (LogicalPlan, Bool) {
  self.rebuild_postorder(
    source => (Scan(source), false),
    (op, child) => {
      let (input, input_changed) = child
      match op {
        Head(k) if k >= 0 =>
          match input {
            Unary(inner, Sort(by)) =>
              match ranking_sort_keys(by) {
                Some((descending, keys)) =>
                  (
                    Unary(
                      inner,
                      if descending {
                        TopK(k, keys, false)
                      } else {
                        BottomK(k, keys, false)
                      },
                    ),
                    true,
                  )
                None => (Unary(input, op), input_changed)
              }
            _ => (Unary(input, op), input_changed)
          }
        _ => (Unary(input, op), input_changed)
      }
    },
    (options, left, right) => {
      let (l, l_changed) = left
      let (r, r_changed) = right
      (Join(l, r, options), l_changed || r_changed)
    },
    (keys, exprs, below) => {
      let (input, input_changed) = below
      (Aggregate(input, keys, exprs), input_changed)
    },
    (keys, op2, below) => {
      let (input, input_changed) = below
      (AggregateAll(input, keys, op2), input_changed)
    },
  )
}
