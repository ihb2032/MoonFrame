// Whitebox tests over the levels: the level budgets and the empty list
// layer a page with no entries unravels to.

///|
/// An empty value block for a page whose levels carry the test.
fn no_values() -> Vals {
  VFixed(8, Bytes::make(0, b'\x00'))
}

///|
test "a definition level past its layers is refused" {
  let page = LeafPage::{
    layers: [LAYER_NULLABLE_ITEM],
    rep: [],
    def: [2],
    vals: no_values(),
    first_row: 0L,
  }
  let outcome : Result[Array[Layer], @types.DataError] = Ok(unravel(page, "c")) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a definition level past its layers answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: column \"c\": a definition level 2 outside the 1 its layers spell",
      )
  }
}

///|
test "a repetition level past its list layers is refused" {
  let page = LeafPage::{
    layers: [LAYER_NULLABLE_ITEM],
    rep: [1],
    def: [0],
    vals: no_values(),
    first_row: 0L,
  }
  let outcome : Result[Array[Layer], @types.DataError] = Ok(unravel(page, "c")) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a repetition level past its layers answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: column \"c\": a repetition level 1 outside the 0 list layers its page spells",
      )
  }
}

///|
test "a list layer with no entries unravels to one empty list" {
  let page = LeafPage::{
    layers: [LAYER_NULLABLE_ITEM, LAYER_NULLABLE_LIST],
    rep: [],
    def: [],
    vals: no_values(),
    first_row: 0L,
  }
  let layers = unravel(page, "c")
  @test.assert_eq(layers.length(), 2)
  @test.assert_eq(layers[1].slot_def.length(), 0)
  @test.assert_eq(layers[1].offsets.length(), 2)
  @test.assert_eq(layers[1].offsets[0], 0L)
  @test.assert_eq(layers[1].offsets[1], 0L)
}
