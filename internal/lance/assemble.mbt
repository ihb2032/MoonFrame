///|
/// A leaf column while a range of rows is assembled: the field it holds
/// and every field on its way up to the top-level one, the type of its
/// values, the size of the fixed-size list it holds (zero for any other
/// leaf), its page, the page's layers, a cursor into each layer's slots,
/// and the column's name for refusals.
priv struct LeafState {
  chain : Array[Node]
  phys : LType
  items : Int32
  page : LeafPage
  layers : Array[Layer]
  cursor : Array[Int32]
  column : String
}

///|
/// A leaf field with the chain of fields from it up to its top-level one.
priv struct LeafChain {
  node : Node
  chain : Array[Node]
  path : String
}

///|
/// The leaves under a top-level field, each with its chain and its way
/// from the field.
fn leaf_chains(
  node : Node,
  above : Array[Node],
  path : String,
  out : Array[LeafChain],
) -> Unit {
  let chain : Array[Node] = [node]
  for ancestor in above {
    chain.push(ancestor)
  }
  let here = node.path(path)
  if node.is_leaf() {
    out.push({ node, chain, path: here, })
  } else {
    for child in node.children {
      leaf_chains(child, chain, here, out)
    }
  }
}

///|
/// The type a leaf's column holds the values as: a dictionary's column
/// holds its dictionary's values; a fixed-size list of a primitive is one
/// column of the primitive's values; every other leaf, its own type.
fn LeafChain::physical(self : LeafChain) -> LType {
  match self.node.ty {
    LDict(_, inner) => inner
    LList(_, inner) if self.node.children.is_empty() => inner
    other => other
  }
}

///|
/// How many bytes one index of a dictionary leaf's column takes, zero for
/// any other leaf.
fn LeafChain::key_width(self : LeafChain) -> Int32 {
  match self.node.ty {
    LDict(width, _) => width
    _ => 0
  }
}

///|
/// How many items the fixed-size list a leaf holds has, zero for any
/// other leaf.
fn LeafChain::items(self : LeafChain) -> Int32 {
  match self.node.ty {
    LList(fixed, _) if fixed > 0 && self.node.children.is_empty() => fixed
    _ => 0
  }
}

///|
/// How many item entries of a leaf's page one row of the dataset takes:
/// the product of the fixed-size lists of structs the leaf sits in. A
/// column of such a leaf counts its page in items, since one row holds
/// `dimension` of them; every other leaf counts its page in rows.
fn LeafChain::row_scale(self : LeafChain) -> Int64 {
  let mut scale = 1L
  for node in self.chain {
    match node.ty {
      LList(fixed, _) if fixed > 0 && !node.children.is_empty() =>
        scale = scale * fixed.to_int64()
      _ => ()
    }
  }
  scale
}

///|
/// How many rows a page of a leaf's column holds: its item count divided
/// by the fixed-size lists of structs above it.
fn page_rows(page : PageDef, scale : Int64) -> Int64 {
  if scale > 1L {
    page.rows / scale
  } else {
    page.rows
  }
}

///|
/// A leaf's state for one decoded page.
fn leaf_state(
  leaf : LeafChain,
  page : LeafPage,
) -> LeafState raise @types.DataError {
  let layers = unravel(page, leaf.path)
  if layers.length() != leaf.chain.length() {
    raise malformed(
      "column \"\{leaf.path}\": \{layers.length()} layers where the schema spells \{leaf.chain.length()} fields",
    )
  }
  let cursor : Array[Int32] = []
  for _ in layers {
    cursor.push(0)
  }
  {
    chain: leaf.chain,
    phys: leaf.physical(),
    items: leaf.items(),
    page,
    layers,
    cursor,
    column: leaf.path,
  }
}

///|
/// The cell of a leaf's slot: a fixed-size list's items, each valid under
/// the list's validity, or the value itself.
fn leaf_cell(
  leaf : LeafState,
  slot : Int32,
) -> @types.Scalar raise @types.DataError {
  if leaf.items > 0 {
    let (items, bits, bytes, validity) = match leaf.page.vals {
      VFsl(items, bits, bytes, validity) => (items, bits, bytes, validity)
      _ =>
        raise malformed(
          "column \"\{leaf.column}\": values of another shape than a fixed-size list",
        )
    }
    if items != leaf.items {
      raise malformed(
        "column \"\{leaf.column}\": a fixed-size list of \{items} items where the type spells \{leaf.items}",
      )
    }
    let cells : Array[@types.Scalar] = []
    for k = 0; k < items; k = k + 1 {
      let valid = match validity {
        None => true
        Some(validity) =>
          slot * items + k < validity.length() && validity[slot * items + k]
      }
      if valid {
        cells.push(
          cell_of(leaf.phys, VFixed(bits, bytes), slot * items + k, leaf.column),
        )
      } else {
        cells.push(@types.Scalar::Null)
      }
    }
    @types.Scalar::List(@types.ListValue::ListValue(cells))
  } else {
    cell_of(leaf.phys, leaf.page.vals, slot, leaf.column)
  }
}

///|
/// The leaves under a node — those whose chain holds the node `depth`
/// fields below the top-level field.
fn leaves_under(
  states : Array[LeafState],
  depth : Int32,
  node : Node,
) -> Array[LeafState] {
  let out : Array[LeafState] = []
  for leaf in states {
    let j = leaf.chain.length() - 1 - depth
    if j >= 0 && leaf.chain[j].field_id == node.field_id {
      out.push(leaf)
    }
  }
  out
}

///|
/// The layer of a leaf's chain that stands for the node `depth` fields
/// below the top-level field.
fn layer_at(leaf : LeafState, depth : Int32) -> (Int32, Layer) {
  let j = leaf.layers.length() - 1 - depth
  (j, leaf.layers[j])
}

///|
/// The slots of a layer a cursor points at: `count` of them from it, when
/// the layer holds them.
fn slots_at(
  leaf : LeafState,
  layer : Layer,
  from : Int32,
  count : Int32,
) -> Unit raise @types.DataError {
  if from < 0 || from + count > layer.slot_def.length() {
    raise malformed(
      "column \"\{leaf.column}\": \{layer.slot_def.length()} slots in its page where the rows need \{from + count}",
    )
  }
}

///|
/// The cells of a node's next `count` slots, taken from the leaves under
/// it: the node's own value when it is a leaf; a list's items cut at the
/// layer's offsets; a struct's children zipped under the layer's
/// validity. A leaf the fragment's files do not carry reads as null, and
/// so does a node none of whose leaves they carry. The cursors of every
/// leaf under the node advance by the slots taken.
fn take(
  node : Node,
  count : Int32,
  depth : Int32,
  states : Array[LeafState],
  path : String,
  budget : Budget,
) -> Array[@types.Scalar] raise @types.DataError {
  let here = node.path(path)
  let cells : Array[@types.Scalar] = []
  budget.spend(count.to_int64(), "column \"\{here}\"")
  let leaves = leaves_under(states, depth, node)
  if node.is_leaf() {
    if leaves.length() == 0 {
      for _ in 0..<count {
        cells.push(@types.Scalar::Null)
      }
      return cells
    }
    let leaf = leaves[0]
    let (j, layer) = layer_at(leaf, depth)
    if j != 0 {
      raise malformed(
        "column \"\{leaf.column}\": layers past the field it holds",
      )
    }
    let from = leaf.cursor[j]
    slots_at(leaf, layer, from, count)
    for s in 0..<count {
      if layer.slot_def[from + s] == 0 {
        cells.push(leaf_cell(leaf, from + s))
      } else {
        cells.push(@types.Scalar::Null)
      }
    }
    leaf.cursor[j] = from + count
    return cells
  }
  match node.ty {
    LList(_, _) | LMap => {
      // A map is a list of its entries.
      let fixed = match node.ty {
        LList(fixed, _) => fixed
        _ => 0
      }
      if node.children.length() != 1 {
        raise malformed(
          "column \"\{here}\": a list field holding \{node.children.length()} child fields",
        )
      }
      if fixed > 0 {
        // A fixed-size list of a struct: a layer of its items, with no
        // offsets — a fixed number of them a list.
        return take_fixed(node, fixed, count, depth, states, here, budget)
      }
      if leaves.length() == 0 {
        for _ in 0..<count {
          cells.push(@types.Scalar::Null)
        }
        return cells
      }
      let lead = leaves[0]
      let (j, layer) = layer_at(lead, depth)
      if !is_list_layer(layer.kind) {
        raise malformed(
          "column \"\{lead.column}\": levels without the list layer the schema spells",
        )
      }
      let from = lead.cursor[j]
      if from < 0 ||
        from + count >= layer.offsets.length() ||
        from + count > layer.list_valid.length() {
        raise malformed(
          "column \"\{lead.column}\": \{layer.list_valid.length()} lists in its page where the rows need \{from + count}",
        )
      }
      let base = layer.offsets[from]
      let held = layer.offsets[from + count] - base
      if held < 0L || held > MAX_PB_ENTRIES.to_int64() * 64L {
        raise malformed(
          "column \"\{lead.column}\": a list range of \{held} items",
        )
      }
      let items = take(
        node.children[0],
        held.to_int(),
        depth + 1,
        leaves,
        here,
        budget,
      )
      for s in 0..<count {
        let start = layer.offsets[from + s] - base
        let end = layer.offsets[from + s + 1] - base
        if start < 0L || end < start || end > held {
          raise malformed(
            "column \"\{lead.column}\": list offsets that do not increase",
          )
        }
        if layer.list_valid[from + s] {
          let list : Array[@types.Scalar] = []
          for i = start.to_int(); i < end.to_int(); i = i + 1 {
            list.push(items[i])
          }
          cells.push(@types.Scalar::List(@types.ListValue::ListValue(list)))
        } else {
          cells.push(@types.Scalar::Null)
        }
      }
      for leaf in leaves {
        let (j, _) = layer_at(leaf, depth)
        leaf.cursor[j] = leaf.cursor[j] + count
      }
      cells
    }
    LStruct => {
      let children : Array[Array[@types.Scalar]] = []
      for child in node.children {
        children.push(take(child, count, depth + 1, leaves, here, budget))
      }
      let valid : Array[Bool] = []
      if leaves.length() == 0 {
        for _ in 0..<count {
          valid.push(false)
        }
      } else {
        let lead = leaves[0]
        let (j, layer) = layer_at(lead, depth)
        if is_list_layer(layer.kind) {
          raise malformed(
            "column \"\{lead.column}\": levels with a list layer where the schema spells a struct",
          )
        }
        let from = lead.cursor[j]
        slots_at(lead, layer, from, count)
        for s in 0..<count {
          valid.push(
            layer.kind == LAYER_ALL_VALID_ITEM ||
            layer.slot_def[from + s] <= layer.valid_level,
          )
        }
      }
      for s in 0..<count {
        if valid[s] {
          let fields : Array[@types.FieldValue] = []
          for k, child in node.children {
            fields.push(
              @types.FieldValue::FieldValue(child.name, children[k][s]),
            )
          }
          cells.push(
            @types.Scalar::Struct(@types.StructValue::StructValue(fields)),
          )
        } else {
          cells.push(@types.Scalar::Null)
        }
      }
      for leaf in leaves {
        let (j, _) = layer_at(leaf, depth)
        leaf.cursor[j] = leaf.cursor[j] + count
      }
      cells
    }
    LDict(_, _)
    | LNull
    | LBool
    | LInt(_, _)
    | LFloat(_)
    | LText
    | LBytes(_)
    | LDate32
    | LDate64
    | LTimestamp(_)
    | LDuration(_)
    | LDecimal(_, _)
    | LRefused(_) => {
      // A field of a value type that the schema gives children: the
      // column is read through them, none of which is here.
      for _ in 0..<count {
        cells.push(@types.Scalar::Null)
      }
      cells
    }
  }
}

///|
/// The cells of a fixed-size list of a struct's next `count` slots: a
/// layer of the list's items, `fixed` of them a slot, each slot valid by
/// the level of its first item; the items themselves, the struct's fields
/// zipped, are taken under the slot's validity. The leaves' cursors
/// advance by the slots taken.
fn take_fixed(
  node : Node,
  fixed : Int32,
  count : Int32,
  depth : Int32,
  states : Array[LeafState],
  path : String,
  budget : Budget,
) -> Array[@types.Scalar] raise @types.DataError {
  let here = node.path(path)
  let cells : Array[@types.Scalar] = []
  let leaves = leaves_under(states, depth, node)
  let valid : Array[Bool] = []
  let mut layer_index = 0
  if leaves.length() == 0 {
    for _ in 0..<count {
      valid.push(false)
    }
  } else {
    let lead = leaves[0]
    let (j, layer) = layer_at(lead, depth)
    layer_index = j
    if is_list_layer(layer.kind) {
      raise malformed(
        "column \"\{lead.column}\": levels with a list layer where the schema spells a fixed-size list",
      )
    }
    let from = lead.cursor[j]
    if from < 0 || count > MAX_PB_ENTRIES / fixed {
      raise malformed(
        "column \"\{lead.column}\": a fixed-size list range past its slots",
      )
    }
    // The layer holds the list's items: `fixed` level entries a slot.
    slots_at(lead, layer, from * fixed, count * fixed)
    for s = 0; s < count; s = s + 1 {
      valid.push(
        layer.kind == LAYER_ALL_VALID_ITEM ||
        layer.slot_def[(from + s) * fixed] <= layer.valid_level,
      )
    }
  }
  let items = take(
    node.children[0],
    count * fixed,
    depth + 1,
    leaves,
    here,
    budget,
  )
  for s = 0; s < count; s = s + 1 {
    if valid[s] {
      let fields : Array[@types.Scalar] = []
      for k = 0; k < fixed; k = k + 1 {
        fields.push(items[s * fixed + k])
      }
      cells.push(@types.Scalar::List(@types.ListValue::ListValue(fields)))
    } else {
      cells.push(@types.Scalar::Null)
    }
  }
  for leaf in leaves {
    leaf.cursor[layer_index] = leaf.cursor[layer_index] + count
  }
  cells
}
