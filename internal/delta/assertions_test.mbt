///|
/// Bring the test package's version of `assert_eq` into scope for every
/// blackbox test file in this package; `assert_true` and `assert_false`
/// are the prelude's own.
using @test {assert_eq}
