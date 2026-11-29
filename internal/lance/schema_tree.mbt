///|
/// One field of the schema, with the fields it contains.
priv struct Node {
  field_id : Int32
  name : String
  ty : LType
  children : Array[Node]
}

///|
/// Whether the field is a column of a data file when the file carries it:
/// a field with no child field.
fn Node::is_leaf(self : Node) -> Bool {
  self.children.is_empty()
}

///|
/// The field's way from the top-level field that holds it, for a refusal
/// to name.
fn Node::path(self : Node, outer : String) -> String {
  if outer == "" {
    self.name
  } else {
    "\{outer}.\{self.name}"
  }
}

///|
/// The tree of the manifest's fields: children under the field whose id
/// is their parent, top-level fields in the manifest's order. A field
/// whose parent names no field, an id that repeats, and a parent chain
/// that never reaches a top-level field do not hold together; a name that
/// repeats among a struct's fields, or among the top-level fields, is a
/// shape no frame holds.
fn field_tree(fields : Array[FieldDef]) -> Array[Node] raise @types.DataError {
  let ids : Map[Int32, Unit] = Map([])
  for field in fields {
    if ids.contains(field.id) {
      raise malformed("two fields with the id \{field.id}")
    }
    ids[field.id] = ()
  }
  let by_parent : Map[Int32, Array[FieldDef]] = Map([])
  for field in fields {
    if field.parent != -1 {
      if !ids.contains(field.parent) {
        raise malformed(
          "the field \"\{field.name}\" whose parent id \{field.parent} names no field",
        )
      }
    }
    let bucket = match by_parent.get(field.parent) {
      Some(bucket) => bucket
      None => []
    }
    bucket.push(field)
    by_parent[field.parent] = bucket
  }
  let roots : Array[Node] = []
  match by_parent.get(-1) {
    Some(top) =>
      for field in top {
        roots.push(node_of(field, by_parent, 0))
      }
    None => ()
  }
  check_names(roots)
  // Every field hangs under a top-level one exactly once. A field left
  // over has a parent chain that loops back on itself and no root to
  // stop at, so it would be dropped from the tree silently.
  let mut reached = 0
  for root in roots {
    reached = reached + field_count(root)
  }
  if reached != fields.length() {
    raise malformed(
      "a schema of \{fields.length()} fields whose parent links reach \{reached} under a top-level field",
    )
  }
  roots
}

///|
/// How many fields a node holds, itself included.
fn field_count(node : Node) -> Int32 {
  let mut count = 1
  for child in node.children {
    count = count + field_count(child)
  }
  count
}

///|
/// The node of a field, its children built from the fields whose parent
/// it is.
fn node_of(
  field : FieldDef,
  by_parent : Map[Int32, Array[FieldDef]],
  depth : Int32,
) -> Node raise @types.DataError {
  if depth > MAX_PB_DEPTH {
    raise malformed("a schema nested deeper than \{MAX_PB_DEPTH} fields")
  }
  let children : Array[Node] = []
  match by_parent.get(field.id) {
    Some(nested) =>
      for child in nested {
        children.push(node_of(child, by_parent, depth + 1))
      }
    None => ()
  }
  let ty = match type_of(field.logical) {
    // A list's item type is the child field's when the schema spells one;
    // a fixed-size list of a primitive spells none.
    LList(fixed, inner) =>
      if children.is_empty() {
        LList(fixed, inner)
      } else {
        LList(fixed, LStruct)
      }
    other => other
  }
  { field_id: field.id, name: field.name, ty, children, }
}

///|
/// Whether the fields beside each other, and recursively the fields each
/// holds, name each other.
fn check_names(nodes : Array[Node]) -> Unit raise @types.DataError {
  let names : Map[String, Unit] = Map([])
  for node in nodes {
    if names.contains(node.name) {
      raise cannot_carry(
        "column \"\{node.name}\": a struct whose field names repeat",
      )
    }
    names[node.name] = ()
    check_names(node.children)
  }
}

///|
/// Whether a type is one a value holds whole — not a container, and not a
/// dictionary — as the item of a fixed-size list and the value of a
/// dictionary must be.
fn is_value_type(ty : LType) -> Bool {
  match ty {
    LList(_, _) | LStruct | LMap | LDict(_) => false
    _ => true
  }
}

///|
/// The dtype a field reads as, or the reason none does — each reason
/// phrased to follow the column's name.
fn Node::dtype(
  self : Node,
  path : String,
) -> @types.DataType raise @types.DataError {
  let here = self.path(path)
  match self.ty {
    LBool => @types.DataType::Bool
    LInt(_, _) => @types.DataType::Int
    LFloat(_) => @types.DataType::Float
    LText => @types.DataType::String
    LBytes(_) => @types.DataType::String
    LDate32 => @types.DataType::Date
    LDate64 => @types.DataType::Timestamp
    LTimestamp(_) => @types.DataType::Timestamp
    LDuration(_) => @types.DataType::Duration
    LDecimal(_, _) => @types.DataType::Decimal
    // A field typed null alone holds nothing but nulls: the column is
    // all-null, of the dtype an all-null column reads as.
    LNull => @types.DataType::String
    LDict(_, inner) => dtype_of_type(inner, here)
    LList(fixed, inner) =>
      if self.children.is_empty() {
        if fixed == 0 {
          raise malformed(
            "column \"\{here}\": a list field holding no child field",
          )
        }
        @types.DataType::List(dtype_of_type(inner, here))
      } else {
        let item = self.only_child(here)
        @types.DataType::List(item.dtype("\{here}[]"))
      }
    LStruct =>
      if self.children.is_empty() {
        raise cannot_carry("column \"\{here}\": a struct with no field")
      } else {
        let fields : Array[@types.Field] = []
        for child in self.children {
          fields.push(@types.Field::Field(child.name, child.dtype(here)))
        }
        @types.DataType::Struct(@types.Schema::Schema(fields))
      }
    // A map is a list of an `entries` struct with a `key` and a `value`.
    LMap =>
      if self.children.length() != 1 || self.children[0].children.length() != 2 {
        raise malformed(
          "column \"\{here}\": a map whose fields are not an entries struct of a key and a value",
        )
      } else {
        let fields : Array[@types.Field] = []
        for child in self.children[0].children {
          fields.push(@types.Field::Field(child.name, child.dtype("\{here}[]")))
        }
        @types.DataType::List(
          @types.DataType::Struct(@types.Schema::Schema(fields)),
        )
      }
    LRefused(reason) => raise cannot_carry("column \"\{here}\": \{reason}")
  }
}

///|
/// The dtype of a type the schema spells without a field of its own: the
/// item of a fixed-size list of a primitive, the value of a dictionary.
fn dtype_of_type(
  ty : LType,
  here : String,
) -> @types.DataType raise @types.DataError {
  match ty {
    LBool => @types.DataType::Bool
    LInt(_, _) => @types.DataType::Int
    LFloat(_) => @types.DataType::Float
    LText => @types.DataType::String
    LBytes(_) => @types.DataType::String
    LDate32 => @types.DataType::Date
    LDate64 => @types.DataType::Timestamp
    LTimestamp(_) => @types.DataType::Timestamp
    LDuration(_) => @types.DataType::Duration
    LDecimal(_, _) => @types.DataType::Decimal
    LNull => @types.DataType::String
    LList(_, _) | LStruct | LMap | LDict(_) =>
      raise cannot_carry("column \"\{here}\": a \{reason_of(ty)}")
    LRefused(reason) => raise cannot_carry("column \"\{here}\": \{reason}")
  }
}

///|
/// Why a type this reader does not carry is not carried.
fn reason_of(ty : LType) -> String {
  match ty {
    LList(_, _) => "list of a type this reader does not carry"
    LStruct => "struct the schema spells no field for"
    LMap => "map the schema spells no field for"
    LDict(_) => "dictionary the schema spells no field for"
    _ => "type this reader does not carry"
  }
}

///|
/// The one child field a list holds; a list with another count of them is
/// not one that holds together.
fn Node::only_child(self : Node, here : String) -> Node raise @types.DataError {
  if self.children.length() != 1 {
    raise malformed(
      "column \"\{here}\": a list field holding \{self.children.length()} child fields",
    )
  }
  self.children[0]
}
