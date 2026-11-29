// Test support shared by the package's whitebox tests.

///|
/// Bytes from code units.
fn bytes_of(values : Array[Int32]) -> Bytes {
  Bytes::makei(values.length(), i => values[i].to_byte())
}
