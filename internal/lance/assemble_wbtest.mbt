// Whitebox tests over the assembly: the layer a node reads, the slots a
// list and a struct take, and the fixed-size list of a struct.

///|
/// A leaf node of the given type.
fn node_leaf(name : String, ty : LType) -> Node {
  Node::{ field_id: 1, name, ty, children: [], }
}

///|
/// A layer with its slots and, for a list, its offsets and validity.
fn layer(
  kind : Int32,
  valid_level : Int32,
  slot_def : Array[Int32],
  offsets : Array[Int64],
  list_valid : Array[Bool],
) -> Layer {
  { kind, valid_level, slot_def, offsets, list_valid, }
}

///|
/// A leaf's state over `chain`, with one cursor per layer.
fn state(
  chain : Array[Node],
  layers : Array[Layer],
  cursor : Array[Int32],
  vals : Vals,
  column : String,
) -> LeafState {
  LeafState::{
    chain,
    phys: LInt(4, true),
    items: 0,
    page: LeafPage::{
      layers: layers.map(layer => layer.kind),
      rep: [],
      def: [],
      vals,
      first_row: 0L,
    },
    layers,
    cursor,
    column,
  }
}

///|
/// A budget with room for a test's cells.
fn room() -> Budget {
  Budget::{ left: MAX_CELLS, }
}

///|
/// The text `take` refuses with.
fn take_text(
  node : Node,
  count : Int32,
  depth : Int32,
  states : Array[LeafState],
) -> String {
  let outcome : Result[Array[@types.Scalar], @types.DataError] = Ok(
    take(node, count, depth, states, "", room()),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => "read"
    Err(error) => error.message()
  }
}

///|
test "a fixed-size list's cell is its items, and a state of another shape is refused" {
  let node = node_leaf("c", LList(2, LInt(4, true)))
  let pages = layer(LAYER_NULLABLE_ITEM, 0, [0, 0], [0L], [])
  let st = state([node], [pages], [0], VFixed(8, Bytes::make(8, b'\x00')), "c")
  let listed = LeafState::{
    chain: st.chain,
    phys: st.phys,
    items: 2,
    page: st.page,
    layers: st.layers,
    cursor: st.cursor,
    column: st.column,
  }
  let outcome : Result[@types.Scalar, @types.DataError] = Ok(
    leaf_cell(listed, 0),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a fixed-size list of another shape answered a cell")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: column \"c\": values of another shape than a fixed-size list",
      )
  }
  let wrong = state(
    [node],
    [pages],
    [0],
    VFsl(3, 8, Bytes::make(12, b'\x00'), None),
    "c",
  )
  let mismatched = LeafState::{
    chain: wrong.chain,
    phys: wrong.phys,
    items: 2,
    page: wrong.page,
    layers: wrong.layers,
    cursor: wrong.cursor,
    column: wrong.column,
  }
  let outcome : Result[@types.Scalar, @types.DataError] = Ok(
    leaf_cell(mismatched, 0),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a fixed-size list of another item count answered a cell")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: column \"c\": a fixed-size list of 3 items where the type spells 2",
      )
  }
}

///|

///|
test "a slot past a layer's slots, or a layer past the field it holds, is refused" {
  let node = node_leaf("a", LInt(4, true))
  let st = state(
    [node],
    [layer(LAYER_NULLABLE_ITEM, 0, [0], [0L], [])],
    [0],
    VFixed(32, Bytes::make(4, b'\x00')),
    "a",
  )
  @test.assert_eq(
    take_text(node, 2, 0, [st]),
    "Parse error: lance: column \"a\": 1 slots in its page where the rows need 2",
  )
  let long = state(
    [node],
    [
      layer(LAYER_NULLABLE_ITEM, 0, [0], [0L], []),
      layer(LAYER_NULLABLE_ITEM, 0, [0], [0L], []),
    ],
    [0, 0],
    VFixed(32, Bytes::make(4, b'\x00')),
    "a",
  )
  @test.assert_eq(
    take_text(node, 1, 0, [long]),
    "Parse error: lance: column \"a\": layers past the field it holds",
  )
}

///|
test "a leaf's cell is its slot, and a null slot reads as null" {
  let node = node_leaf("a", LInt(4, true))
  let st = state(
    [node],
    [layer(LAYER_NULLABLE_ITEM, 0, [0, 1], [0L], [])],
    [0],
    VFixed(32, Bytes::makei(8, i => if i % 4 == 0 { b'\x01' } else { b'\x00' })),
    "a",
  )
  let cells = take(node, 2, 0, [st], "", room())
  @test.assert_eq(cells[0], @types.Scalar::Int(1L))
  @test.assert_eq(cells[1], @types.Scalar::Null)
}

///|
test "a list field with a count of child fields other than one, or with no leaf under it, is refused or null" {
  let child = node_leaf("item", LInt(4, true))
  let bare = Node::{
    field_id: 1,
    name: "l",
    ty: LList(0, LInt(4, true)),
    children: [child, child],
  }
  @test.assert_eq(
    take_text(bare, 1, 0, []),
    "Parse error: lance: column \"l\": a list field holding 2 child fields",
  )
  let child = node_leaf("item", LInt(4, true))
  let list = Node::{
    field_id: 1,
    name: "l",
    ty: LList(0, LInt(4, true)),
    children: [child],
  }
  let cells = take(list, 2, 0, [], "", room())
  @test.assert_eq(cells[0], @types.Scalar::Null)
  @test.assert_eq(cells[1], @types.Scalar::Null)
}

///|
test "a list whose page spells no list layer is refused" {
  let child = node_leaf("item", LInt(4, true))
  let list = Node::{
    field_id: 1,
    name: "l",
    ty: LList(0, LInt(4, true)),
    children: [child],
  }
  let st = state(
    [child, list],
    [
      layer(LAYER_NULLABLE_ITEM, 0, [0], [0L], []),
      layer(LAYER_ALL_VALID_ITEM, 0, [0], [0L], []),
    ],
    [0, 0],
    VFixed(32, Bytes::make(4, b'\x00')),
    "l",
  )
  @test.assert_eq(
    take_text(list, 1, 0, [st]),
    "Parse error: lance: column \"l\": levels without the list layer the schema spells",
  )
}

///|
test "a list whose offsets or validity are too short, or whose items are too many, is refused" {
  let child = node_leaf("item", LInt(4, true))
  let list = Node::{
    field_id: 1,
    name: "l",
    ty: LList(0, LInt(4, true)),
    children: [child],
  }
  let short = state(
    [child, list],
    [
      layer(LAYER_NULLABLE_ITEM, 0, [0], [0L], []),
      layer(LAYER_NULLABLE_LIST, 0, [0], [0L], []),
    ],
    [0, 0],
    VFixed(32, Bytes::make(4, b'\x00')),
    "l",
  )
  @test.assert_eq(
    take_text(list, 1, 0, [short]),
    "Parse error: lance: column \"l\": 0 lists in its page where the rows need 1",
  )
  let many = state(
    [child, list],
    [
      layer(LAYER_NULLABLE_ITEM, 0, [0], [0L], []),
      layer(LAYER_NULLABLE_LIST, 0, [0], [0L, 100000000L], [true]),
    ],
    [0, 0],
    VFixed(32, Bytes::make(4, b'\x00')),
    "l",
  )
  @test.assert_eq(
    take_text(list, 1, 0, [many]),
    "Parse error: lance: column \"l\": a list range of 100000000 items",
  )
}

///|
test "a list whose offsets do not increase is refused" {
  let child = node_leaf("item", LInt(4, true))
  let list = Node::{
    field_id: 1,
    name: "l",
    ty: LList(0, LInt(4, true)),
    children: [child],
  }
  let st = state(
    [child, list],
    [
      layer(LAYER_NULLABLE_ITEM, 0, [0, 0, 0], [0L], []),
      layer(LAYER_NULLABLE_LIST, 0, [0], [0L, 5L, 3L, 10L], [true, true]),
    ],
    [0, 0],
    VFixed(32, Bytes::make(12, b'\x00')),
    "l",
  )
  @test.assert_eq(
    take_text(list, 2, 0, [st]),
    "Parse error: lance: column \"l\": list offsets that do not increase",
  )
}

///|
test "a struct with no leaf under it reads null" {
  let child = node_leaf("x", LInt(4, true))
  let structure = Node::{
    field_id: 1,
    name: "s",
    ty: LStruct,
    children: [child],
  }
  let cells = take(structure, 2, 0, [], "", room())
  @test.assert_eq(cells[0], @types.Scalar::Null)
  @test.assert_eq(cells[1], @types.Scalar::Null)
}

///|
test "a struct whose page spells a list layer is refused" {
  let child = node_leaf("x", LInt(4, true))
  let structure = Node::{
    field_id: 1,
    name: "s",
    ty: LStruct,
    children: [child],
  }
  let st = state(
    [child, structure],
    [
      layer(LAYER_NULLABLE_ITEM, 0, [0], [0L], []),
      layer(LAYER_NULLABLE_LIST, 0, [0], [0L], []),
    ],
    [0, 0],
    VFixed(32, Bytes::make(4, b'\x00')),
    "s",
  )
  @test.assert_eq(
    take_text(structure, 1, 0, [st]),
    "Parse error: lance: column \"s\": levels with a list layer where the schema spells a struct",
  )
}

///|
test "a value-type field with children reads null through them" {
  let child = node_leaf("x", LInt(4, true))
  let odd = Node::{ field_id: 1, name: "b", ty: LBool, children: [child], }
  let cells = take(odd, 2, 0, [], "", room())
  @test.assert_eq(cells[0], @types.Scalar::Null)
  @test.assert_eq(cells[1], @types.Scalar::Null)
}

///|
/// The chain of a fixed-size list of a struct: the item field `item`, the
/// value field `x`, and the list field `c`.
fn fsl_chain() -> (Node, Node, Node) {
  let x = node_leaf("x", LInt(4, true))
  let item = Node::{ field_id: 2, name: "item", ty: LStruct, children: [x], }
  let list = Node::{
    field_id: 1,
    name: "c",
    ty: LList(3, LStruct),
    children: [item],
  }
  (list, item, x)
}

///|
test "a fixed-size list with no leaf under it reads nulls, and one whose page spells a list layer is refused" {
  let (list, item, x) = fsl_chain()
  let cells = take(list, 1, 0, [], "", room())
  @test.assert_eq(cells[0], @types.Scalar::Null)
  let st = state(
    [x, item, list],
    [
      layer(LAYER_NULLABLE_ITEM, 0, [0, 0, 0], [0L], []),
      layer(LAYER_NULLABLE_ITEM, 0, [0, 0, 0], [0L], []),
      layer(LAYER_NULLABLE_LIST, 0, [0], [0L], []),
    ],
    [0, 0, 0],
    VFixed(32, Bytes::make(4, b'\x00')),
    "c",
  )
  @test.assert_eq(
    take_text(list, 1, 0, [st]),
    "Parse error: lance: column \"c\": levels with a list layer where the schema spells a fixed-size list",
  )
}

///|
test "a fixed-size list whose count or cursor is past its slots is refused" {
  let (list, item, x) = fsl_chain()
  let st = state(
    [x, item, list],
    [
      layer(LAYER_NULLABLE_ITEM, 0, [0, 0, 0], [0L], []),
      layer(LAYER_NULLABLE_ITEM, 0, [0, 0, 0], [0L], []),
      layer(LAYER_NULLABLE_ITEM, 0, [0, 0, 0], [0L], []),
    ],
    [0, 0, 0],
    VFixed(32, Bytes::make(12, b'\x00')),
    "c",
  )
  @test.assert_eq(
    take_text(list, 400000, 0, [st]),
    "Parse error: lance: column \"c\": a fixed-size list range past its slots",
  )
  let behind = state(
    [x, item, list],
    [
      layer(LAYER_NULLABLE_ITEM, 0, [0, 0, 0], [0L], []),
      layer(LAYER_NULLABLE_ITEM, 0, [0, 0, 0], [0L], []),
      layer(LAYER_NULLABLE_ITEM, 0, [0, 0, 0], [0L], []),
    ],
    [0, 0, -1],
    VFixed(32, Bytes::make(12, b'\x00')),
    "c",
  )
  @test.assert_eq(
    take_text(list, 1, 0, [behind]),
    "Parse error: lance: column \"c\": a fixed-size list range past its slots",
  )
}
