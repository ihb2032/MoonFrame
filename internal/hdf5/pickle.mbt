// A pickle stream read as the data it is — protocol 0, the text spelling:
// the opcodes a list, a tuple, a dict, a string, an integer, None, the
// memo and the marks need, and nothing else. No object is constructed and
// no callable is invoked. Any other opcode — a binary protocol's, a
// global, a reduce, a bytes string — is refused by name.

///|
/// What a pickle stream spells, as far as this reader reads it.
priv enum Pick {
  PNone
  PInt(Int64)
  PStr(String)
  PList(Array[Pick])
  PTuple(Array[Pick])
  PDict(Array[(Pick, Pick)])
}

///|
/// A pickle stream under a reading position: its bytes and the file byte
/// they start at, the stack its opcodes work on, the marks into it, the
/// memo — and `what`, which names the attribute in a refusal.
priv struct Unpickler {
  bytes : BytesView
  base : Int32
  mut at : Int32
  what : String
  stack : Array[Pick]
  marks : Array[Int32]
  memo : Array[Pick]
}

///|
/// The value if it is a list; `None` if it is anything else.
fn Pick::list(self : Pick) -> Array[Pick]? {
  match self {
    PList(items) => Some(items)
    _ => None
  }
}

///|
/// The value if it is a tuple; `None` if it is anything else.
fn Pick::tuple(self : Pick) -> Array[Pick]? {
  match self {
    PTuple(items) => Some(items)
    _ => None
  }
}

///|
/// The value if it is a string; `None` if it is anything else.
fn Pick::text(self : Pick) -> String? {
  match self {
    PStr(found) => Some(found)
    _ => None
  }
}

///|
/// The value if it is an integer; `None` if it is anything else.
fn Pick::number(self : Pick) -> Int64? {
  match self {
    PInt(found) => Some(found)
    _ => None
  }
}

///|
/// The value if it is a dict; `None` if it is anything else.
fn Pick::pairs(self : Pick) -> Array[(Pick, Pick)]? {
  match self {
    PDict(found) => Some(found)
    _ => None
  }
}

///|
/// Read the pickle stream `bytes`, which start at the file byte `base`:
/// one value, the stream's. `what` names the attribute the stream is the
/// value of.
///
/// Raises `Unsupported`, by the opcode's name, for any opcode outside
/// protocol 0's text spelling of a list, a tuple, a dict, a string, an
/// integer, None, a mark, the memo and the stop. Raises `ParseError`,
/// naming the byte, for a stream that ends inside an operand, that takes
/// a value off an empty stack or a mark that is not there, that spells a
/// string or an integer it cannot read, that refers to a memo entry it
/// never stored, or that leaves more than one value.
fn unpickle(
  bytes : BytesView,
  base : Int32,
  what : String,
) -> Pick raise @types.DataError {
  let u = Unpickler::{
    bytes,
    base,
    at: 0,
    what,
    stack: [],
    marks: [],
    memo: [],
  }
  let mut stopped = false
  while !stopped {
    let at = base + u.at
    let code = u.byte()
    if code == 0x28 {
      // MARK: the place in the stack a container is built from.
      u.marks.push(u.stack.length())
    } else if code == 0x2E {
      stopped = true
    } else if code == 0x30 {
      ignore(u.pop(at))
    } else if code == 0x32 {
      u.duplicate(at)
    } else if code == 0x4E {
      u.stack.push(PNone)
    } else if code == 0x49 || code == 0x4C {
      // INT, and LONG for a count past thirty-two bits: both a decimal line.
      u.stack.push(PInt(u.int(at)))
    } else if code == 0x56 {
      u.stack.push(PStr(u.unicode()))
    } else if code == 0x70 {
      u.put(at)
    } else if code == 0x67 {
      u.get(at)
    } else if code == 0x5D {
      u.stack.push(PList([]))
    } else if code == 0x29 {
      u.stack.push(PTuple([]))
    } else if code == 0x7D {
      u.stack.push(PDict([]))
    } else if code == 0x6C {
      u.stack.push(PList(u.to_mark(at)))
    } else if code == 0x74 {
      u.stack.push(PTuple(u.to_mark(at)))
    } else if code == 0x64 {
      u.dictionary(at)
    } else if code == 0x61 {
      u.append(at)
    } else if code == 0x65 {
      u.appends(at)
    } else if code == 0x73 {
      u.set_item(at)
    } else if code == 0x75 {
      u.set_items(at)
    } else {
      raise nope(
        "byte \{at}: \{what} is a pickle stream carrying the opcode \{opcode_name(code)}, which this reader does not read",
      )
    }
  }
  if u.at != u.bytes.length() {
    raise bad(
      "byte \{base + u.at}: \{what} is a pickle stream with \{u.bytes.length() - u.at} bytes after its stop",
    )
  }
  if u.stack.length() != 1 {
    raise bad(
      "byte \{base}: \{what} is a pickle stream that leaves \{u.stack.length()} values, not one",
    )
  }
  u.stack[0]
}

///|
/// The name of an opcode this reader refuses; any other is named by its
/// number.
fn opcode_name(code : Int32) -> String {
  if code == 0x80 {
    "PROTO"
  } else if code == 0x63 {
    "GLOBAL"
  } else if code == 0x52 {
    "REDUCE"
  } else if code == 0x58 {
    "BINUNICODE"
  } else {
    "of number \{code}"
  }
}

///|
/// The byte at the reading position; a stream that ends inside an opcode
/// is refused.
fn Unpickler::byte(self : Unpickler) -> Int32 raise @types.DataError {
  if self.at >= self.bytes.length() {
    raise bad(
      "byte \{self.base + self.at}: \{self.what} is a pickle stream that ends inside an opcode",
    )
  }
  let code = self.bytes[self.at].to_int()
  self.at = self.at + 1
  code
}

///|
/// The signed decimal integer the stream's next line spells.
fn Unpickler::int(self : Unpickler, at : Int32) -> Int64 raise @types.DataError {
  let line = self.line()
  match decimal(line) {
    Some(found) => found
    None =>
      raise bad(
        "byte \{at}: \{self.what} is a pickle stream whose integer does not read",
      )
  }
}

///|
/// The index the stream's next line spells, within what the stream can
/// spell.
fn Unpickler::index(
  self : Unpickler,
  at : Int32,
) -> Int32 raise @types.DataError {
  let value = self.int(at)
  if value < 0L || value > self.bytes.length().to_int64() {
    raise bad(
      "byte \{at}: \{self.what} is a pickle stream with the memo index \{value}, past what its bytes can spell",
    )
  }
  value.to_int()
}

///|
/// The bytes of the stream's next line, up to its line feed; a line that
/// does not end is refused.
fn Unpickler::line(self : Unpickler) -> BytesView raise @types.DataError {
  let start = self.at
  while self.at < self.bytes.length() && self.bytes[self.at] != b'\n' {
    self.at = self.at + 1
  }
  if self.at == self.bytes.length() {
    raise bad(
      "byte \{self.base + start}: \{self.what} is a pickle stream whose operand does not end",
    )
  }
  self.at = self.at + 1
  self.bytes[start:self.at - 1]
}

///|
/// The string the stream spells next: its raw text up to the line feed,
/// every byte a character of Latin-1 and a `\uXXXX` or `\UXXXXXXXX` escape
/// the character it names.
fn Unpickler::unicode(self : Unpickler) -> String raise @types.DataError {
  let start = self.at
  ignore(self.line())
  let out = StringBuilder()
  let mut p = start
  let end = self.at - 1
  while p < end {
    let byte = self.bytes[p]
    if byte == b'\\' {
      let escape_at = self.base + p
      p = p + 2
      // The kind of the escape follows the backslash; `\u` names four
      // hexadecimal digits and `\U` eight.
      let width = if p <= end && self.bytes[p - 1] == b'u' {
        4
      } else if p <= end && self.bytes[p - 1] == b'U' {
        8
      } else {
        0
      }
      if width == 0 {
        raise bad(
          "byte \{escape_at}: \{self.what} is a pickle stream with a string escape that is not \\u or \\U",
        )
      }
      if width > end - p {
        raise bad(
          "byte \{escape_at}: \{self.what} is a pickle stream with a string escape that does not end",
        )
      }
      let mut point = 0L
      for k in 0..<width {
        let digit = hex(self.bytes[p + k])
        if digit < 0 {
          raise bad(
            "byte \{escape_at}: \{self.what} is a pickle stream with a string escape that is not hexadecimal",
          )
        }
        point = point * 16L + digit.to_int64()
      }
      p = p + width
      if point > 0x10FFFFL {
        raise bad(
          "byte \{escape_at}: \{self.what} is a pickle stream with a string escape past the last code point",
        )
      }
      if point >= 0xD800L && point <= 0xDFFFL {
        raise bad(
          "byte \{escape_at}: \{self.what} is a pickle stream with a string escape that names no character",
        )
      }
      out.write_char(point.to_int().unsafe_to_char())
    } else {
      out.write_char(byte.to_int().unsafe_to_char())
      p = p + 1
    }
  }
  out.to_string()
}

///|
/// The value of a hexadecimal digit, or -1.
fn hex(byte : Byte) -> Int32 {
  let code = byte.to_int()
  if code >= 48 && code <= 57 {
    code - 48
  } else if code >= 97 && code <= 102 {
    code - 87
  } else if code >= 65 && code <= 70 {
    code - 55
  } else {
    -1
  }
}

///|
/// The signed decimal integer the bytes spell — `01` and `00`, the old
/// spelling of the two booleans, read as one and zero; `None` for anything
/// else, a value past 64 bits included.
fn decimal(view : BytesView) -> Int64? {
  let negative = view.length() > 0 && view[0] == b'-'
  let start = if negative { 1 } else { 0 }
  if start == view.length() {
    return None
  }
  let mut value = 0UL
  for i in start..<view.length() {
    let digit = view[i].to_int() - 48
    if digit < 0 || digit > 9 {
      return None
    }
    let top = if negative {
      9223372036854775808UL
    } else {
      9223372036854775807UL
    }
    if value > (top - digit.to_uint64()) / 10UL {
      return None
    }
    value = value * 10UL + digit.to_uint64()
  }
  if negative {
    Some((0UL - value).reinterpret_as_int64())
  } else {
    Some(value.reinterpret_as_int64())
  }
}

///|
/// The value on top of the stack; an empty stack is refused.
fn Unpickler::pop(self : Unpickler, at : Int32) -> Pick raise @types.DataError {
  let last = self.stack.length() - 1
  if last < 0 {
    raise bad(
      "byte \{at}: \{self.what} is a pickle stream that takes a value off an empty stack",
    )
  }
  let value = self.stack[last]
  self.stack.truncate(last)
  value
}

///|
/// The values from the last mark up, removed with the mark; a missing
/// mark, or one past the stack, is refused.
fn Unpickler::to_mark(
  self : Unpickler,
  at : Int32,
) -> Array[Pick] raise @types.DataError {
  let mark = match self.marks.pop() {
    Some(found) => found
    None =>
      raise bad(
        "byte \{at}: \{self.what} is a pickle stream with no mark where one is needed",
      )
  }
  if mark > self.stack.length() {
    raise bad(
      "byte \{at}: \{self.what} is a pickle stream with a mark past its stack",
    )
  }
  let values = self.stack[mark:].to_owned()
  self.stack.truncate(mark)
  values
}

///|
/// The value on top of the stack, once more.
fn Unpickler::duplicate(
  self : Unpickler,
  at : Int32,
) -> Unit raise @types.DataError {
  let last = self.stack.length() - 1
  if last < 0 {
    raise bad(
      "byte \{at}: \{self.what} is a pickle stream that duplicates nothing",
    )
  }
  self.stack.push(self.stack[last])
}

///|
/// Store the value on top of the stack in the memo at the index the next
/// line spells.
fn Unpickler::put(self : Unpickler, at : Int32) -> Unit raise @types.DataError {
  let index = self.index(at)
  if self.stack.is_empty() {
    raise bad(
      "byte \{at}: \{self.what} is a pickle stream that stores nothing in its memo",
    )
  }
  while self.memo.length() <= index {
    self.memo.push(PNone)
  }
  self.memo[index] = self.stack[self.stack.length() - 1]
}

///|
/// Push the value the memo holds at the index the next line spells; an
/// index never stored is refused. `None` is never stored, so it marks an
/// index the stream has not filled.
fn Unpickler::get(self : Unpickler, at : Int32) -> Unit raise @types.DataError {
  let index = self.index(at)
  if index >= self.memo.length() || self.memo[index] is PNone {
    raise bad(
      "byte \{at}: \{self.what} is a pickle stream that refers to the memo index \{index}, which it never stored",
    )
  }
  self.stack.push(self.memo[index])
}

///|
/// The dictionary from the values since the last mark, each key before
/// its value.
fn Unpickler::dictionary(
  self : Unpickler,
  at : Int32,
) -> Unit raise @types.DataError {
  let values = self.to_mark(at)
  if values.length() % 2 != 0 {
    raise bad(
      "byte \{at}: \{self.what} is a pickle stream that builds a dict from an odd number of values",
    )
  }
  let pairs : Array[(Pick, Pick)] = []
  let mut i = 0
  while i < values.length() {
    pairs.push((values[i], values[i + 1]))
    i = i + 2
  }
  self.stack.push(PDict(pairs))
}

///|
/// The list the stack holds under its top value, with that value
/// appended.
fn Unpickler::append(
  self : Unpickler,
  at : Int32,
) -> Unit raise @types.DataError {
  let item = self.pop(at)
  match self.pop(at) {
    PList(items) => {
      items.push(item)
      self.stack.push(PList(items))
    }
    _ =>
      raise bad(
        "byte \{at}: \{self.what} is a pickle stream that appends to a value that is not a list",
      )
  }
}

///|
/// The list the stack holds under the values since the last mark, with
/// those values appended.
fn Unpickler::appends(
  self : Unpickler,
  at : Int32,
) -> Unit raise @types.DataError {
  let values = self.to_mark(at)
  match self.pop(at) {
    PList(items) => {
      for value in values {
        items.push(value)
      }
      self.stack.push(PList(items))
    }
    _ =>
      raise bad(
        "byte \{at}: \{self.what} is a pickle stream that appends to a value that is not a list",
      )
  }
}

///|
/// The dict the stack holds under the top two values, with the lower as a
/// key of the upper.
fn Unpickler::set_item(
  self : Unpickler,
  at : Int32,
) -> Unit raise @types.DataError {
  let value = self.pop(at)
  let key = self.pop(at)
  match self.pop(at) {
    PDict(pairs) => {
      pairs.push((key, value))
      self.stack.push(PDict(pairs))
    }
    _ =>
      raise bad(
        "byte \{at}: \{self.what} is a pickle stream that sets an item of a value that is not a dict",
      )
  }
}

///|
/// The dict the stack holds under the values since the last mark — each
/// key before its value — with those pairs added.
fn Unpickler::set_items(
  self : Unpickler,
  at : Int32,
) -> Unit raise @types.DataError {
  let values = self.to_mark(at)
  if values.length() % 2 != 0 {
    raise bad(
      "byte \{at}: \{self.what} is a pickle stream that fills a dict from an odd number of values",
    )
  }
  match self.pop(at) {
    PDict(pairs) => {
      let mut i = 0
      while i < values.length() {
        pairs.push((values[i], values[i + 1]))
        i = i + 2
      }
      self.stack.push(PDict(pairs))
    }
    _ =>
      raise bad(
        "byte \{at}: \{self.what} is a pickle stream that fills a value that is not a dict",
      )
  }
}
