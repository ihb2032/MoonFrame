// Whitebox tests over the reader's budgets and the count conversions.

///|
test "a level count past the page budget is refused by its number" {
  let outcome : Result[Int64, @types.DataError] = Ok(
    level_count_of(8388609UL, "a page"),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a count past the budget answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: a page: 8388609, past the reader's budget of 8388608",
      )
  }
}

///|
test "a level count within the page budget is its own number" {
  @test.assert_eq(level_count_of(7UL, "a page"), 7L)
  @test.assert_eq(level_count_of(8388608UL, "a page"), 8388608L)
}

///|
test "a frame's budget refuses a spend past what is left" {
  let budget = Budget::{ left: 10L, }
  let outcome : Result[Unit, @types.DataError] = Ok(
    budget.spend(11L, "column \"a\""),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a spend past the budget answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: column \"a\": a frame of more than 4194304 cells, the reader's budget",
      )
  }
  let outcome : Result[Unit, @types.DataError] = Ok(
    budget.spend(-1L, "column \"a\""),
  ) catch {
    e => Err(e)
  }
  match outcome {
    Ok(_) => fail("a negative spend answered")
    Err(error) =>
      @test.assert_eq(
        error.message(),
        "Parse error: lance: column \"a\": a frame of more than 4194304 cells, the reader's budget",
      )
  }
  budget.spend(4L, "column \"a\"")
  @test.assert_eq(budget.left, 6L)
}
