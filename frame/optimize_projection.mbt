///|
/// The projection pass's file map: `push_projection` is the iterative,
/// DAG-memoised walk, and the small requirement helpers (`columns_read`,
/// `widened`, `narrow_scan_source`, `add_all`) sit beside it. The pass itself
/// and its per-node requirement rules are documented on `push_projection`.

///|
/// Merge one parent's requirement into a shared node's accumulated
/// requirement. `None` is the widest requirement (whole output) and absorbs
/// every `Some`; two `Some` sets union (mutating the accumulated set).
/// Returns the merged requirement and whether it widened (a `Some` becoming
/// `None`, or any new name entering the set) so the fixed-point worklist
/// only re-visits a node whose requirement actually grew.
fn proj_merge_req(
  accumulated : @flat_map.FlatHashSet[String]?,
  incoming : @flat_map.FlatHashSet[String]?,
) -> (@flat_map.FlatHashSet[String]?, Bool) {
  match accumulated {
    None => (None, false)
    Some(existing) =>
      match incoming {
        None => (None, true)
        Some(extra) => {
          let before = existing.length()
          let items : Array[String] = []
          extra.each(name => items.push(name))
          for name in items {
            ignore(existing.insert(name))
          }
          (Some(existing), existing.length() > before)
        }
      }
  }
}

///|
/// Find the distinct-node index of `child` among the post-order-unique list
/// `nodes` below `upto` (the index of the node whose child this is). The
/// walk's postorder emits every child before its parent, so the identity
/// match exists; the scan stops at the previous slot rather than indexing
/// out of bounds, keeping this total.
fn proj_child_index(
  nodes : Array[LogicalPlan],
  upto : Int32,
  child : LogicalPlan,
) -> Int32 {
  let mut j = 0
  while j + 1 < upto && !physical_equal(nodes[j], child) {
    j = j + 1
  }
  j
}

///|
/// Feed one parent edge's requirement into `child`'s accumulated requirement
/// in the projection fixed point, scheduling the child when it is first
/// reached or when its merged requirement widened.
fn proj_propagate(
  nodes : Array[LogicalPlan],
  seen : Array[Bool],
  reqs : Array[@flat_map.FlatHashSet[String]?],
  pending : Array[Int32],
  upto : Int32,
  child : LogicalPlan,
  child_req : @flat_map.FlatHashSet[String]?,
) -> Unit {
  let ci = proj_child_index(nodes, upto, child)
  if !seen[ci] {
    seen[ci] = true
    reqs[ci] = child_req
    pending.push(ci)
  } else {
    let (merged, widened) = proj_merge_req(reqs[ci], child_req)
    if widened {
      reqs[ci] = merged
      pending.push(ci)
    }
  }
}

///|
/// The projection pass: a top-down required-columns analysis that narrows each
/// scan source — the in-memory source (by inserting a `Select`) and the file
/// sources (by writing their driver projection) — to the columns its
/// consumers provably read. The per-node requirement rules follow below;
/// this walks them iteratively — `Visit` computes each child's
/// requirement and schedules its rebuild, the rebuild pops the rebuilt
/// child(ren) off an explicit value stack — so a deeply nested plan optimizes
/// without overflowing and aborting (total at any depth). Every narrowing
/// decision and requirement is bit-for-bit the recursion's.
///
/// # The requirement rules
///
/// - `None` — the consumer may observe this node's *entire* output
///   (the plan root, or anything under a barrier node): its layout must
///   survive untouched, so no narrowing happens at this node's leaves
///   unless a descendant re-establishes a requirement of its own.
/// - `Some(s)` — the consumer reads only the named columns, **by name**,
///   and is insensitive to the node's column order and to extra columns.
///   Only the two by-name readers originate this: `Select` and
///   `Aggregate`, whose outputs are fully determined by their expression
///   / key lists. The layout-preserving nodes (`Filter` / `Sort` / `TopK` /
///   `BottomK` / `Head` / `Tail` / `Slice` / `GatherEvery`) pass the
///   requirement through, widened by the columns they read themselves; `WithColumns` subtracts the names
///   its expressions *define* (those need not exist in its input) and
///   adds the names they *read*. `Join` splits the requirement across
///   its sides by output-name provenance (`join_requirements`, which also
///   states why an unattributable side keeps its whole output).
///
/// Why the order insensitivity matters: narrowing a `with_columns` input
/// can turn an in-place column *replacement* into an *append* (the
/// replaced name no longer exists in the narrowed input), perturbing the
/// intermediate column order. That perturbation is only ever visible to
/// the requirement's originator — a by-name reader — never to the plan
/// root, which always starts at `None`. The `Aggregate` executor reads
/// its keys in key-list order, not input order, so it qualifies too.
///
/// DAG-shaped plans (a `LazyFrame` shared on both sides of a join) are
/// handled by the same rules: requirements are accumulated per distinct node
/// by physical identity (a shared node gets the union of every parent's
/// requirement, or `None` if any parent needs its whole output), iterated to
/// a fixed point before the plan is rebuilt bottom-up from a value memo —
/// every shared subplan is rebuilt once and stays shared in the result.
///
/// Deliberately deferred: pruning dead expressions from `Select` /
/// `WithColumns` lists (changes which expressions evaluate, hence which
/// *errors* a failing plan reports), sinking filters below `Sort`, and
/// streaming textual file sources (CSV / NDJSON / JSON still tokenise the
/// whole file, where the columnar and SQL sources stream batch by batch).
fn LogicalPlan::push_projection(
  self : LogicalPlan,
  required : @flat_map.FlatHashSet[String]?,
) -> LogicalPlan {
  let nodes = self.post_order_unique()
  let total = nodes.length()
  let root = total - 1
  let reqs : Array[@flat_map.FlatHashSet[String]?] = Array::make(total, None)
  let seen : Array[Bool] = Array::make(total, false)
  seen[root] = true
  reqs[root] = required
  let pending : Array[Int32] = [root]
  while pending.length() > 0 {
    let i = pop_top(pending)
    let node = nodes[i]
    let req = reqs[i]
    match node {
      Scan(_) => ()
      // A bare-column `Select` sitting directly on an in-memory scan is
      // *already* the narrowing that `narrow_scan_source` would insert
      // below it, so letting the scan narrow too would stack a second,
      // identical projection — and re-optimizing would stack another every
      // pass. Keep this `Select` as the narrowing and hand the scan no
      // requirement, so the pass is idempotent and a bare projection over
      // an in-memory frame is never doubled. Only in-memory: a file
      // source narrows by writing its projection field (no inserted node),
      // which already recomputes to the same set.
      Unary(input, op) if input.already_narrows_inmemory(op) =>
        proj_propagate(nodes, seen, reqs, pending, i, input, None)
      // Every unary op rebuilds identically over its rewritten child; only
      // the requirement it hands its input differs (`frame_op_required`).
      Unary(input, op) =>
        proj_propagate(
          nodes,
          seen,
          reqs,
          pending,
          i,
          input,
          op.frame_op_required(req),
        )
      // A requirement splits across the sides by output-name
      // provenance (see `join_requirements`); an unbounded one leaves
      // both sides whole, the barrier treatment.
      Join(left, right, options) => {
        let (left_req, right_req) = join_requirements(left, right, options, req)
        proj_propagate(nodes, seen, reqs, pending, i, right, right_req)
        proj_propagate(nodes, seen, reqs, pending, i, left, left_req)
      }
      // By-name originator, like a `Select`: keys + aggregated expressions.
      Aggregate(input, keys, exprs) => {
        let needed = columns_read(exprs)
        add_all(needed, columns_read(keys))
        proj_propagate(nodes, seen, reqs, pending, i, input, Some(needed))
      }
      // Barrier: the node aggregates every non-key column of whatever its
      // input produces, and the column list exists only at collect — so
      // nothing below it is provably droppable, and the input keeps its
      // whole output (`None`, the barrier treatment).
      AggregateAll(input, _, _) =>
        proj_propagate(nodes, seen, reqs, pending, i, input, None)
    }
  }
  // Rebuild bottom-up from the distinct postorder, memoising each rebuilt
  // node so shared subplans stay shared and are rebuilt exactly once.
  let rebuilt : Array[LogicalPlan] = []
  for i in 0..<total {
    let node = nodes[i]
    let req = reqs[i]
    let value = match node {
      Scan(source) => node.narrow_scan_source(source, req)
      Unary(input, op) => Unary(dag_child_value(rebuilt, nodes, i, input), op)
      Join(left, right, options) =>
        Join(
          dag_child_value(rebuilt, nodes, i, left),
          dag_child_value(rebuilt, nodes, i, right),
          options,
        )
      Aggregate(input, keys, exprs) =>
        Aggregate(dag_child_value(rebuilt, nodes, i, input), keys, exprs)
      AggregateAll(input, keys, op) =>
        AggregateAll(dag_child_value(rebuilt, nodes, i, input), keys, op)
    }
    rebuilt.push(value)
  }
  rebuilt.unsafe_get(root)
}

///|
/// The column requirement a unary `FrameOp` hands its input — the `Unary`
/// node's half of `push_projection`, so a new unary verb declares its pruning
/// behaviour here alone. A by-name originator (`Select`) requires exactly what
/// it reads; the layout-preserving readers (`Filter` / `Sort` / `TopK` /
/// `BottomK`) widen the parent's requirement by their own reads; `WithColumns`
/// subtracts the names it defines and adds the ones it reads; pure row
/// selectors (`Head` / `Tail` / `Slice` / `GatherEvery`) pass the requirement
/// through unchanged; every other op is a barrier whose input keeps its whole
/// output (`None`).
fn FrameOp::frame_op_required(
  self : FrameOp,
  req : @flat_map.FlatHashSet[String]?,
) -> @flat_map.FlatHashSet[String]? {
  match self {
    Select(exprs) => Some(columns_read(exprs))
    WithColumns(exprs) =>
      match req {
        None => None
        Some(needed) => {
          let defined : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
          )
          for expr in exprs {
            ignore(defined.insert(expr.output_name()))
          }
          let pass : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
          )
          needed.each(name => {
            if !defined.contains(name) {
              ignore(pass.insert(name))
            }
          })
          add_all(pass, columns_read(exprs))
          Some(pass)
        }
      }
    Filter(predicate) =>
      widened(req, flat_name_set(predicate.referenced_columns()))
    Sort(by) => {
      let keys : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
      )
      for key in by {
        let (expr, _, _) = key
        add_all(keys, flat_name_set(expr.referenced_columns()))
      }
      widened(req, keys)
    }
    // The stride window passes the requirement through, and the ranking
    // selections widen it by their key reads — the `Sort` / `Filter` rule:
    // the reordering reads its keys, so they stay alive regardless of what
    // the parent needs.
    GatherEvery(_, _) => req
    TopK(_, by, _) | BottomK(_, by, _) => widened(req, columns_read(by))
    Head(_) | Tail(_) | Slice(_, _) => req
    Drop(_)
    | Rename(_)
    | RenameWith(_)
    | Reverse
    | WithRowIndex(_, _)
    | Unique(_, _)
    | DropNulls(_)
    | FillNull(_)
    // The directional fills are order-dependent (which value a null takes
    // depends on row order), but they read no columns beyond what the frame
    // already carries — barriers either way, like `FillNull`.
    | FillNullDir(_, _)
    // The reshapes read whichever columns their lists name — a caller-less
    // narrowing would drop a column the reshape re-emits, so they keep
    // their input whole (the `FillNull` treatment).
    | Pivot(_, _, _, _)
    | Unpivot(_, _, _, _)
    | FillNan(_)
    | Reduce(_) => None
  }
}

///|
/// Split a `Join` consumer's requirement into one per side — the `Join`
/// node's half of `push_projection`. An unbounded requirement (`None`, the
/// plan root or a barrier above) leaves both sides whole. A bounded one is
/// divided by output-name provenance, read off each side's static name set
/// (`output_names`): a left column keeps its name in the join output, so
/// every required name in the left set is a left requirement; a right
/// column is output under its own name when no left column clashes and
/// under `name + suffix` when one does, so a required name reaches the
/// right side either as itself or stripped of the suffix.
///
/// Both mappings may over-keep, and deliberately so — a requirement is a
/// whitelist, so a side that keeps a column no consumer reads merely skips
/// a narrowing it could have made, while a side that drops a live column
/// would change the join's output. The name a left *and* right column
/// share is the one case in point: the join outputs the left one under the
/// bare name and the right one suffixed, so the bare name is really a left
/// requirement — it is still also offered to the right side's set, where it
/// can only keep a column alive, never misroute one.
///
/// Each side's join keys are added to that side's requirement whatever the
/// consumer wants — the join reads its keys from both sides before any
/// output column exists. The existence filters (`Semi` / `Anti`) are the
/// pure case: their output is the left schema alone, so the whole
/// requirement goes left and the right side narrows to its key columns
/// (its rows are probed, never emitted — no output clash can involve them,
/// so their split needs no nameable-side premise). Every other `how` splits
/// through `rename_aware_split`, where a side whose names are not
/// statically knowable (a file source somewhere below it) bars the split
/// in full: both sides keep everything (`None`), the barrier treatment —
/// the semi / anti arms are the one place a still-unknown side narrows,
/// and only to its statically required keys.
fn join_requirements(
  left : LogicalPlan,
  right : LogicalPlan,
  options : JoinOptions,
  req : @flat_map.FlatHashSet[String]?,
) -> (@flat_map.FlatHashSet[String]?, @flat_map.FlatHashSet[String]?) {
  match req {
    None => (None, None)
    Some(needed) => {
      // The key columns each side provably reads: an `on` join reads the
      // same expressions on both sides, a sided join its own list, a cross
      // join nothing.
      let on = options.on_keys()
      let (left_key_reads, right_key_reads) : (
        @flat_map.FlatHashSet[String],
        @flat_map.FlatHashSet[String],
      ) = if on.is_empty() {
        (columns_read(options.left_keys()), columns_read(options.right_keys()))
      } else {
        let shared = columns_read(on)
        let for_left = @flat_map.FlatHashSet::FlatHashSet([])
        add_all(for_left, shared)
        let for_right = @flat_map.FlatHashSet::FlatHashSet([])
        add_all(for_right, shared)
        (for_left, for_right)
      }
      match options.how {
        Semi | Anti => {
          let left_req = @flat_map.FlatHashSet::FlatHashSet([])
          add_all(left_req, needed)
          add_all(left_req, left_key_reads)
          let right_req = @flat_map.FlatHashSet::FlatHashSet([])
          add_all(right_req, right_key_reads)
          (Some(left_req), Some(right_req))
        }
        // The rename sits on the right for these joins; a right join's
        // swapped-left-join reading moves it onto the left, so its split
        // is the same walk with the sides exchanged.
        Right => {
          let (right_req, left_req) = rename_aware_split(
            right,
            left,
            right_key_reads,
            left_key_reads,
            needed,
            options.suffix,
          )
          (left_req, right_req)
        }
        Inner | Left | Outer | Cross => {
          let (left_req, right_req) = rename_aware_split(
            left,
            right,
            left_key_reads,
            right_key_reads,
            needed,
            options.suffix,
          )
          (left_req, right_req)
        }
      }
    }
  }
}

///|
/// Split a requirement across a join's two sides when the join renames one
/// side's clashing columns — `primary` keeps its column names in the join
/// output, `secondary`'s clashing ones are output under `name + suffix`.
/// The two mappings may over-keep, and deliberately so — a requirement is a
/// whitelist, so a side that keeps a column no consumer reads merely skips
/// a narrowing it could have made, while a side that drops a live column
/// would change the join's output. A suffixed spelling in `needed` maps
/// back onto the secondary column it renamed, and the primary column of
/// the same bare name rides along in the primary requirement: the clash is
/// a *pair*, and narrowing the primary side past it would dissolve the
/// clash at collect time — the join would output the secondary column
/// bare, under the primary column's name.
///
/// A clash also exists when *no consumer reads either side of it*: a
/// secondary column whose renamed spelling (`bare + suffix`) collides with
/// a primary column of that name, or with the secondary frame's own column
/// of that name, makes the un-narrowed join raise `DuplicateColumn` at
/// collect — an error the split must preserve (a plan that fails to
/// collect still fails after optimization), or the narrowed join would
/// collect where the as-built plan raised. Every such clash pins all its
/// participants: the renaming column, the primary column that makes the
/// rename happen, and the column the new spelling collides with.
///
/// The pin can only be computed against names it can see, and a clash
/// names columns on *both* sides — so a side whose names are not
/// statically knowable (a file source somewhere below it) bars the split
/// outright: both sides keep their whole output (the barrier treatment),
/// because narrowing the knowable side alone could drop a clash
/// participant the unknowable side was party to and dissolve the very
/// `DuplicateColumn` the split exists to preserve. Over-keeping is the
/// safe direction a requirement always takes; what is lost is the
/// knowable side's narrowing, until both sides are nameable.
fn rename_aware_split(
  primary : LogicalPlan,
  secondary : LogicalPlan,
  primary_key_reads : @flat_map.FlatHashSet[String],
  secondary_key_reads : @flat_map.FlatHashSet[String],
  needed : @flat_map.FlatHashSet[String],
  suffix : String,
) -> (@flat_map.FlatHashSet[String]?, @flat_map.FlatHashSet[String]?) {
  // The bidirectional barrier: either side unknowable, neither narrows.
  guard primary.output_names() is Some(p) && secondary.output_names() is Some(s) else {
    return (None, None)
  }
  let mapped_back = @flat_map.FlatHashSet::FlatHashSet([])
  let pin_secondary = @flat_map.FlatHashSet::FlatHashSet([])
  let pin_primary = @flat_map.FlatHashSet::FlatHashSet([])
  s.each(bare => {
    if p.contains(bare) {
      // The suffix spelling this secondary column takes: with an empty
      // suffix it stays `bare`, colliding with the primary column of
      // that name by definition. The primary's own `bare` column is
      // pinned alongside: it is what makes the rename happen, so
      // pruning it would leave the secondary column un-renamed and
      // dissolve the clash after all.
      let suffixed = bare + suffix
      if p.contains(suffixed) {
        ignore(pin_secondary.insert(bare))
        ignore(pin_primary.insert(bare))
        ignore(pin_primary.insert(suffixed))
      }
      // The secondary frame's own column of the suffixed name: the
      // rename collides inside the join's secondary inventory.
      if s.contains(suffixed) {
        ignore(pin_secondary.insert(bare))
        ignore(pin_secondary.insert(suffixed))
        ignore(pin_primary.insert(bare))
      }
    }
  })
  let secondary_acc = @flat_map.FlatHashSet::FlatHashSet([])
  needed.each(name => {
    if s.contains(name) {
      ignore(secondary_acc.insert(name))
    }
    // A suffixed output name maps back to the secondary column it
    // renamed; an empty suffix strips nothing, so the `contains` test
    // above already made the same offer.
    if suffix != "" && name.has_suffix(suffix) {
      let bare = name[0:name.length() - suffix.length()].to_owned()
      if s.contains(bare) {
        ignore(secondary_acc.insert(bare))
        ignore(mapped_back.insert(bare))
      }
    }
  })
  add_all(secondary_acc, secondary_key_reads)
  add_all(secondary_acc, pin_secondary)
  let primary_acc = @flat_map.FlatHashSet::FlatHashSet([])
  needed.each(name => if p.contains(name) { ignore(primary_acc.insert(name)) })
  mapped_back.each(name => {
    if p.contains(name) {
      ignore(primary_acc.insert(name))
    }
  })
  add_all(primary_acc, primary_key_reads)
  add_all(primary_acc, pin_primary)
  (Some(primary_acc), Some(secondary_acc))
}

///|
/// Copy a core `Set[String]` (the public `Expr::referenced_columns` result)
/// into the optimizer's flat set.
fn flat_name_set(names : @set.Set[String]) -> @flat_map.FlatHashSet[String] {
  let out : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([])
  names.each(name => ignore(out.insert(name)))
  out
}

///|
/// Union of every column the expressions read, via
/// `Expr::referenced_columns` (which deliberately includes a ternary's
/// condition columns — pruning must keep them alive).
fn columns_read(exprs : Array[@expr.Expr]) -> @flat_map.FlatHashSet[String] {
  let acc : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([])
  for expr in exprs {
    add_all(acc, flat_name_set(expr.referenced_columns()))
  }
  acc
}

///|
/// Fold one name set into an accumulator (core `Set` has no in-place
/// union).
fn add_all(
  acc : @flat_map.FlatHashSet[String],
  names : @flat_map.FlatHashSet[String],
) -> Unit {
  names.each(name => ignore(acc.insert(name)))
}

///|
/// Whether a kept-column count means the in-memory scan actually narrows:
/// at least one column kept and at least one dropped. The single statement
/// of the in-memory narrowing condition — `narrow_scan_source` inserts its
/// `Select` under it, and `already_narrows_inmemory` recognises that
/// `Select` by it — so the guard and the narrowing it guards cannot drift
/// apart (a drift would stack a second `Select` on re-optimization).
fn inmemory_narrows_to(kept : Int32, total : Int32) -> Bool {
  kept > 0 && kept < total
}

///|
/// Whether `op` sitting on `input` is a bare-column `Select` that already
/// narrows an in-memory scan — the shape `narrow_scan_source` would otherwise
/// insert a duplicate of. True when `input` is `Scan(InMemory(df))` and `op` is
/// a `Select` whose entries are all bare `col(name)` naming a *proper, non-empty
/// subset* of `df`'s columns: exactly the requirement the scan would narrow to,
/// so the `Select` is that narrowing and no second one is needed. A `Select`
/// that reads every column (nothing to narrow) or computes (not a pure
/// projection) is not this shape and narrows — or not — through the normal path.
fn LogicalPlan::already_narrows_inmemory(
  self : LogicalPlan,
  op : FrameOp,
) -> Bool {
  guard self is Scan(InMemory(df)) && op is Select(exprs) else { return false }
  let cols = df.columns()
  // The scan's names as a membership set, built once. Scanning the name array
  // per expression instead would cost `O(exprs · columns)` on every `Select`
  // over an in-memory scan — which a wide frame pays in full, since a projection
  // that keeps most columns reaches the last expression before answering.
  let available : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet(
    cols.exact_view(),
  )
  let read : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
  )
  for expr in exprs {
    // Any computed entry, or a name the scan lacks, means this is not a clean
    // projection onto the scan's columns: it either transforms or raises
    // `ColumnNotFound`, so it is not the narrowing the scan would insert. Let
    // the normal path narrow to whatever real columns it does read.
    guard expr.node() is @ir.ExprNode::Col(name) && available.contains(name) else {
      return false
    }
    ignore(read.insert(name))
  }
  inmemory_narrows_to(read.length(), cols.length())
}

///|
/// Narrow one `Scan` source to the required columns — the `Scan` leaf's half of
/// the projection pass, so a new scannable format declares its narrowing here
/// alone. The in-memory source gets a bare-column `Select` inserted only when
/// the requirement is a proper, non-empty subset of its columns (it carries no
/// projection field); a file source writes the requirement into its own
/// projection (sorted, for a deterministic `explain` — the file's columns
/// aren't known until it is parsed, so there is nothing to intersect here, and
/// the reader filters the requirement against the real header at collect time,
/// keeping the file's own column order; the driver and any absorbed predicate
/// ride along verbatim). An unbounded requirement (`None`) or an empty one —
/// an all-literal consumer that reads no source column — leaves the scan whole
/// (mirroring the in-memory guard), so the read still yields its columns
/// and a row count rather than collapsing to nothing. A required name absent
/// from the file is simply never built; whichever expression references it
/// raises the same `ColumnNotFound` it would in the unoptimized plan.
fn LogicalPlan::narrow_scan_source(
  self : LogicalPlan,
  source : ScanSource,
  req : @flat_map.FlatHashSet[String]?,
) -> LogicalPlan {
  match source {
    InMemory(df) =>
      match req {
        None => self
        Some(needed) => {
          let cols = df.columns()
          let survivors = cols.filter(name => needed.contains(name))
          if inmemory_narrows_to(survivors.length(), cols.length()) {
            Unary(self, Select(survivors.map(name => @expr.col(name))))
          } else {
            self
          }
        }
      }
    File(fs) =>
      match req {
        None => self
        Some(needed) => {
          // The name set as a sorted array — the deterministic column list
          // written into the file source's projection. Core `Set` iteration
          // is unordered, so without the sort `explain(optimized=true)`
          // would vary run to run; ordering is dictionary order, like every
          // other user-facing ordering in MoonFrame. It is presentation
          // only — the reader re-derives the read order from the file's own
          // header.
          let columns : Array[String] = []
          needed.each(name => columns.push(name))
          columns.sort_by((a, b) => @text.compare_string_lex(a, b))
          if columns.is_empty() {
            self
          } else {
            Scan(File({ ..fs, projection: Some(columns), }))
          }
        }
      }
  }
}

///|
/// The pass-through rule for layout-preserving nodes that read columns of
/// their own: an unbounded requirement stays unbounded (the node's whole
/// output may be observed, and `extra` is necessarily part of "whole"),
/// and a bounded one is widened — into a fresh set, never mutating the
/// caller's — by the names this node reads.
fn widened(
  required : @flat_map.FlatHashSet[String]?,
  extra : @flat_map.FlatHashSet[String],
) -> @flat_map.FlatHashSet[String]? {
  match required {
    None => None
    Some(needed) => {
      let acc : @flat_map.FlatHashSet[String] = @flat_map.FlatHashSet::FlatHashSet([],
      )
      add_all(acc, needed)
      add_all(acc, extra)
      Some(acc)
    }
  }
}
