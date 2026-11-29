// Whitebox tests over the schema tree: duplicate ids and names, a schema
// nested past the depth budget, and the dtypes of types spelled without a
// field of their own.

///|
/// A leaf node of the given type.
fn leaf(name : String, ty : LType) -> Node {
  Node::{ field_id: 1, name, ty, children: [], }
}

///|
test "two fields with one id are refused" {
  let fields : Array[FieldDef] = [
    { id: 1, parent: -1, name: "a", logical: "int32", },
    { id: 1, parent: -1, name: "b", logical: "int32", },
  ]
  let outcome : Result[Array[Node], @types.DataError] = Ok(field_tree(fields)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("two fields with one id built a tree")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: two fields with the id 1",
      )
  }
}

///|
test "a field whose parent names no field is refused" {
  let fields : Array[FieldDef] = [
    { id: 1, parent: 9, name: "a", logical: "int32", },
  ]
  let outcome : Result[Array[Node], @types.DataError] = Ok(field_tree(fields)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a field with no parent built a tree")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: the field \"a\" whose parent id 9 names no field",
      )
  }
}

///|
test "a schema whose parent links form a cycle is refused" {
  let looped : Array[FieldDef] = [
    { id: 1, parent: 2, name: "a", logical: "int32", },
    { id: 2, parent: 1, name: "b", logical: "int32", },
  ]
  let outcome : Result[Array[Node], @types.DataError] = Ok(field_tree(looped)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a schema of two fields under each other built a tree")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a schema of 2 fields whose parent links reach 0 under a top-level field",
      )
  }
  // One field under a top-level field, two more under each other.
  let partial : Array[FieldDef] = [
    { id: 1, parent: -1, name: "a", logical: "int32", },
    { id: 2, parent: -1, name: "b", logical: "struct", },
    { id: 3, parent: 4, name: "c", logical: "int32", },
    { id: 4, parent: 3, name: "d", logical: "int32", },
  ]
  let outcome : Result[Array[Node], @types.DataError] = Ok(field_tree(partial)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a schema with a cycle beside a root built a tree")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a schema of 4 fields whose parent links reach 2 under a top-level field",
      )
  }
}

///|
test "a schema nested past the depth budget is refused" {
  // MAX_PB_DEPTH is 48; the fiftieth level is past it.
  let fields : Array[FieldDef] = []
  for i = 0; i < 50; i = i + 1 {
    fields.push({
      id: i + 1,
      parent: if i == 0 {
        -1
      } else {
        i
      },
      name: "f\{i}",
      logical: if i == 49 {
        "int32"
      } else {
        "struct"
      },
    })
  }
  let outcome : Result[Array[Node], @types.DataError] = Ok(field_tree(fields)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a schema of fifty fields built a tree")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a schema nested deeper than 48 fields",
      )
  }
}

///|
test "a struct whose field names repeat is refused" {
  let fields : Array[FieldDef] = [
    { id: 1, parent: -1, name: "s", logical: "struct", },
    { id: 2, parent: 1, name: "x", logical: "int32", },
    { id: 3, parent: 1, name: "x", logical: "int32", },
  ]
  let outcome : Result[Array[Node], @types.DataError] = Ok(field_tree(fields)) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a struct with two fields of one name built a tree")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Unsupported: lance: column \"x\": a struct whose field names repeat",
      )
  }
}

///|
test "a list field holding no child field is refused" {
  let node = leaf("l", LList(0, LInt(4, true)))
  let outcome : Result[@types.DataType, @types.DataError] = Ok(node.dtype("")) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a list field with no child answered a dtype")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: column \"l\": a list field holding no child field",
      )
  }
}

///|
test "a struct with no field is refused" {
  let node = leaf("s", LStruct)
  let outcome : Result[@types.DataType, @types.DataError] = Ok(node.dtype("")) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a struct with no field answered a dtype")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Unsupported: lance: column \"s\": a struct with no field",
      )
  }
}

///|
test "a map whose fields are not an entries struct of a key and a value is refused" {
  let node = Node::{
    field_id: 1,
    name: "m",
    ty: LMap,
    children: [leaf("entries", LStruct)],
  }
  let outcome : Result[@types.DataType, @types.DataError] = Ok(node.dtype("")) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a map with one child of no children answered a dtype")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: column \"m\": a map whose fields are not an entries struct of a key and a value",
      )
  }
}

///|
test "the dtypes a type spells without a field of its own" {
  @test.assert_eq(dtype_of_type(LBytes(3), "c"), @types.DataType::String)
  @test.assert_eq(dtype_of_type(LBytes(0), "c"), @types.DataType::String)
  @test.assert_eq(dtype_of_type(LDate32, "c"), @types.DataType::Date)
  @test.assert_eq(dtype_of_type(LDate64, "c"), @types.DataType::Timestamp)
  @test.assert_eq(dtype_of_type(LNull, "c"), @types.DataType::String)
}

///|
test "a container under a value type is refused with its reason" {
  let cases : Array[(LType, String)] = [
    (LList(0, LInt(4, true)), "list of a type this reader does not carry"),
    (LStruct, "struct the schema spells no field for"),
    (LMap, "map the schema spells no field for"),
    (LDict(4, LInt(4, true)), "dictionary the schema spells no field for"),
  ]
  for (ty, reason) in cases {
    let outcome : Result[@types.DataType, @types.DataError] = Ok(
      dtype_of_type(ty, "c"),
    ) catch {
      e => Err(e)
    }
    match outcome {
      Ok(_) => fail("a container under a value type answered a dtype")
      Err(error) =>
        @test.assert_eq(
          error.message(),
          "Unsupported: lance: column \"c\": a \{reason}",
        )
    }
  }
}

///|
test "a list field holding a count of child fields other than one is refused" {
  let node = Node::{
    field_id: 1,
    name: "l",
    ty: LList(0, LInt(4, true)),
    children: [leaf("a", LInt(4, true)), leaf("b", LInt(4, true))],
  }
  let outcome : Result[@types.DataType, @types.DataError] = Ok(node.dtype("")) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a list of two children answered a dtype")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: column \"l\": a list field holding 2 child fields",
      )
  }
}
