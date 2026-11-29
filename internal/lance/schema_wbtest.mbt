// Whitebox tests over the logical types: the shapes the reader refuses by
// name and the decimals at the edges of the scale it carries.

///|
/// The reason `type_of` refuses `logical`.
fn refusal_reason(logical : String) -> String raise {
  match type_of(logical) {
    LRefused(reason) => reason
    _ => fail("\{logical} reads as a type other than a refusal")
  }
}

///|
test "a dictionary whose index is no integer width is refused" {
  @test.assert_eq(
    refusal_reason("dict:int32:int40:false"),
    "the type \"dict:int32:int40:false\", which this reader does not carry",
  )
  @test.assert_eq(
    refusal_reason("dict:list:int8:false"),
    "the type \"dict:list:int8:false\", which this reader does not carry",
  )
}

///|
test "a blob column is refused by name" {
  @test.assert_eq(refusal_reason("blob"), "a blob column")
}

///|
test "a duration of a unit the format does not spell is refused" {
  @test.assert_eq(
    refusal_reason("duration:fortnight"),
    "the type \"duration:fortnight\", which this reader does not carry",
  )
  @test.assert_eq(
    refusal_reason("timestamp:minute"),
    "the type \"timestamp:minute\", which this reader does not carry",
  )
}

///|
test "a decimal outside the scale a decimal here reaches is refused" {
  @test.assert_eq(
    refusal_reason("decimal:128:77:0"),
    "a decimal of precision 77 and scale 0, outside the range a decimal here is scaled by",
  )
  @test.assert_eq(
    refusal_reason("decimal:128:0:0"),
    "a decimal of precision 0 and scale 0, outside the range a decimal here is scaled by",
  )
  @test.assert_eq(
    refusal_reason("decimal:128:10:39"),
    "a decimal of precision 10 and scale 39, outside the range a decimal here is scaled by",
  )
  @test.assert_eq(
    refusal_reason("decimal:128:10:-39"),
    "a decimal of precision 10 and scale -39, outside the range a decimal here is scaled by",
  )
}

///|
test "a decimal at the edge of the scale is carried" {
  match type_of("decimal:128:38:-38") {
    LDecimal(bytes, scale) => {
      @test.assert_eq(bytes, 16)
      @test.assert_eq(scale, -38)
    }
    _ => fail("decimal:128:38:-38 reads as a type other than a decimal")
  }
  match type_of("decimal:256:76:38") {
    LDecimal(bytes, scale) => {
      @test.assert_eq(bytes, 32)
      @test.assert_eq(scale, 38)
    }
    _ => fail("decimal:256:76:38 reads as a type other than a decimal")
  }
}

///|
test "a decimal with no digits or too many is refused" {
  @test.assert_eq(
    refusal_reason("decimal:128:x:0"),
    "the type \"decimal:128:x:0\", which this reader does not carry",
  )
  @test.assert_eq(
    refusal_reason("decimal:128:1234567890:0"),
    "the type \"decimal:128:1234567890:0\", which this reader does not carry",
  )
}

///|
test "a fixed-size list of no width, no digits or a container is refused" {
  @test.assert_eq(
    refusal_reason("fixed_size_list:0:int32"),
    "the type \"fixed_size_list:0:int32\", which this reader does not carry",
  )
  @test.assert_eq(
    refusal_reason("fixed_size_list:abc:int32"),
    "the type \"fixed_size_list:abc:int32\", which this reader does not carry",
  )
  @test.assert_eq(
    refusal_reason("fixed_size_list:2:list"),
    "the type \"fixed_size_list:2:list\", which this reader does not carry",
  )
}

///|
test "a fixed-size binary of no width or too many digits is refused" {
  @test.assert_eq(
    refusal_reason("fixed_size_binary:abc"),
    "the type \"fixed_size_binary:abc\", which this reader does not carry",
  )
  @test.assert_eq(
    refusal_reason("fixed_size_binary:1234567890"),
    "the type \"fixed_size_binary:1234567890\", which this reader does not carry",
  )
  match type_of("fixed_size_binary:12") {
    LBytes(width) => @test.assert_eq(width, 12)
    _ => fail("fixed_size_binary:12 reads as a type other than fixed bytes")
  }
}

///|
test "a field type the format does not define is refused by its text" {
  @test.assert_eq(
    refusal_reason("hyperloglog"),
    "the type \"hyperloglog\", which this reader does not carry",
  )
}
