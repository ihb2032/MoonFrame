// Whitebox tests for the aggregate spellings: every variant has a bare
// spelling for the transform contexts whose schema op enum carries it.

///|
test "the exponential-b aggregate spells its bare form" {
  assert_eq(aggregate_string(Exponentialb(0.5)), "exponentialb")
}
