// The IEEE 754-2019 decimal128 value the Decimal dtype rides — a
// decimal *floating*-point number: a sign, a coefficient of up to 34
// decimal digits, and a per-value quantum exponent in
// [Etiny, Emax] = [-6176, 6144], plus the three exceptional shapes the
// format shares with the binary floats (±infinity, NaN, and signed
// zero). Every operation computes exactly and rounds once — to 34
// significant digits, ties to even, the standard's recommended default
// — then clamps into the format: a magnitude past 10^Emax is ±Inf, one
// below the smallest subnormal is (signed) zero. Exact results keep
// the operation's *preferred exponent* (the addends' finer one for
// add/sub, the sum for multiply, the difference for divide), so a
// cohort's trailing zeros survive arithmetic the way the standard's
// cohort rules say they do.
//
// The coefficient rides four base-10^9 limbs, little-endian — decimal
// shifts, digit counting, and rendering are all base-10 native then,
// and a schoolbook limb product stays far inside Int64 (each limb
// product is below 10^18, the four-term accumulations below 2^63).
// Intermediates borrow an eight-limb workspace: a full 34-by-34-digit
// product is 68 digits, and the adder's 35-digit alignment guard fits
// with it.

///|
/// One limb's radix — nine decimal digits per Int64.
const DEC_BASE : Int64 = 1_000_000_000L

///|
/// The workspace limb count — eight limbs hold 72 digits: the 68-digit
/// exact product, and the aligned addends, both with headroom.
const DEC_WORK_LIMBS : Int32 = 8

///|
/// The format's precision — significant decimal digits.
const DEC_PREC : Int32 = 34

///|
/// The format's exponent ceiling, and its subnormal floor —
/// Etiny = Emin − (p − 1).
const DEC_EMAX : Int32 = 6144

///|
const DEC_ETINY : Int32 = -6176

///|
/// The guard width the adder aligns at — 35 digits below the coarser
/// addend's exponent keeps every digit a 34-digit sum can read, with the
/// round-up carry to spare (69 of the workspace's 72 digits).
const DEC_ALIGN_GUARD : Int32 = 35

///|
/// The digit headroom the parser and the shifts keep — 70 of the
/// workspace's 72 digits, so a shift-and-add carry never leaves the
/// top limb.
const DEC_DIGIT_LIMIT : Int32 = 70

///|
/// An IEEE 754 decimal128 value. The fields are the representation,
/// not the API: build values with the constructors (`of_int64`,
/// `parse_opt`, …) and read them with the predicates and conversions.
/// The coefficient is four inline base-10^9 `Int32` limbs
/// (`l0` little-endian through `l3`), `flags` packs the sign bit and the
/// kind (0 finite, 1 infinity, 2 NaN), and `exp` is the quantum exponent
/// (the value is ±(Σ limb·BASE^i)·10^exp). The struct is a `#valtype`,
/// so a `Dec128` value lives inline in an array or tuple with no heap
/// array of its own.
#derive(Debug)
#valtype
pub struct Dec128 {
  priv l0 : Int32
  priv l1 : Int32
  priv l2 : Int32
  priv l3 : Int32
  priv exp : Int32
  priv flags : Int32
}

///|
/// The value kinds, spelled — `kind`'s three numbers, once.
const DEC_KIND_FINITE : Int32 = 0

///|
const DEC_KIND_INF : Int32 = 1

///|
const DEC_KIND_NAN : Int32 = 2

///|
/// The sign bit in `flags`; the kind rides bits 1..2.
const DEC_NEG_BIT : Int32 = 1

///|
fn dec_pack_flags(neg : Bool, kind : Int32) -> Int32 {
  (if neg { 1 } else { 0 }) | (kind << 1)
}

///|
fn dec_neg(d : Dec128) -> Bool {
  (d.flags & DEC_NEG_BIT) != 0
}

///|
fn dec_kind(d : Dec128) -> Int32 {
  (d.flags >> 1) & 3
}

// ── workspace mechanics ───────────────────────────────────────────────

///|
/// Reusable scratch workspaces for the single-threaded decimal
/// operations: `a`/`b` carry the aligned addends (or a loaded value),
/// `z` backs a zero result, and `q`/`r`/`p` are division's quotient,
/// remainder and product. Every operation clears or loads the slot it
/// uses before reading it; the slots are disjoint per live phase, so a
/// call never aliases a live teammate. The engine is single-threaded by
/// contract, which is what makes one module-level pool safe.
priv struct DecScratch {
  a : FixedArray[Int64]
  b : FixedArray[Int64]
  z : FixedArray[Int64]
  q : FixedArray[Int64]
  r : FixedArray[Int64]
  p : FixedArray[Int64]
}

///|
let dec_scratch : DecScratch = {
  a: FixedArray::make(DEC_WORK_LIMBS, 0L),
  b: FixedArray::make(DEC_WORK_LIMBS, 0L),
  z: FixedArray::make(DEC_WORK_LIMBS, 0L),
  q: FixedArray::make(DEC_WORK_LIMBS, 0L),
  r: FixedArray::make(DEC_WORK_LIMBS + 1, 0L),
  p: FixedArray::make(DEC_WORK_LIMBS + 1, 0L),
}

///|
/// Propagate every limb into range — carry from the little end. The
/// callers keep the value inside eight limbs by construction.
fn dec_carry(fa : FixedArray[Int64]) -> Unit {
  for i in 0..<(DEC_WORK_LIMBS - 1) {
    let v = fa[i]
    if v >= DEC_BASE {
      fa[i] = v % DEC_BASE
      fa[i + 1] = fa[i + 1] + v / DEC_BASE
    }
  }
}

///|
/// The significant limb count — the highest nonzero limb plus one, or
/// zero for an all-zero array. Reads the array's own length: all
/// workspaces here carry eight (or nine) limbs.
fn dec_sig_limbs(fa : FixedArray[Int64]) -> Int32 {
  let mut n = fa.length()
  while n > 0 && fa[n - 1] == 0L {
    n = n - 1
  }
  n
}

///|
/// The significant decimal digit count — nine per limb below the top,
/// the top limb's own count on top.
fn dec_sig_digits(fa : FixedArray[Int64]) -> Int32 {
  let n = dec_sig_limbs(fa)
  if n == 0 {
    return 0
  }
  let mut top = fa[n - 1]
  let mut d = 1
  while top >= 10L {
    top = top / 10L
    d = d + 1
  }
  (n - 1) * 9 + d
}

///|
/// One inline coefficient limb as `Int64` (`i` in 0..3).
fn dec_limb(d : Dec128, i : Int32) -> Int64 {
  match i {
    0 => d.l0.to_int64()
    1 => d.l1.to_int64()
    2 => d.l2.to_int64()
    _ => d.l3.to_int64()
  }
}

///|
/// The significant limb count of a stored value's inline coefficient.
fn dec_stored_sig_limbs(d : Dec128) -> Int32 {
  if d.l3 != 0 {
    4
  } else if d.l2 != 0 {
    3
  } else if d.l1 != 0 {
    2
  } else if d.l0 != 0 {
    1
  } else {
    0
  }
}

///|
/// The decimal digit at `pos` from the little end of the inline
/// coefficient (the stored counterpart of `dec_digit_at`).
fn dec_stored_digit_at(d : Dec128, pos : Int32) -> Int32 {
  let mut v = dec_limb(d, pos / 9)
  for _ in 0..<(pos % 9) {
    v = v / 10L
  }
  (v % 10L).to_int()
}

///|
/// The significant decimal digit count of a stored value's inline
/// coefficient — the workspace walk's twin without materialising one.
fn dec_stored_sig_digits(d : Dec128) -> Int32 {
  let n = dec_stored_sig_limbs(d)
  if n == 0 {
    return 0
  }
  let mut top = dec_limb(d, n - 1)
  let mut digits = 1
  while top >= 10L {
    top = top / 10L
    digits = digits + 1
  }
  (n - 1) * 9 + digits
}

///|
/// Any nonzero limb.
fn dec_nonzero(fa : FixedArray[Int64]) -> Bool {
  for v in fa {
    if v != 0L {
      return true
    }
  }
  false
}

///|
/// Zero every limb — the array's own length, like `dec_sig_limbs`.
fn dec_clear(fa : FixedArray[Int64]) -> Unit {
  for i in 0..<fa.length() {
    fa[i] = 0L
  }
}

///|
/// Shift a workspace's value left by `k` decimal digits — the
/// coefficient times 10^k, the value scaled up. The callers bound k so
/// the result stays inside the workspace.
fn dec_shift_left(fa : FixedArray[Int64], k : Int32) -> Unit {
  if k <= 0 {
    return
  }
  let whole = k / 9
  if whole > 0 {
    for j = DEC_WORK_LIMBS - 1; j >= whole; j = j - 1 {
      fa[j] = fa[j - whole]
    }
    for j in 0..<whole {
      fa[j] = 0L
    }
  }
  let part = k % 9
  if part > 0 {
    let mut scale = 1L
    for _ in 0..<part {
      scale = scale * 10L
    }
    for j = DEC_WORK_LIMBS - 1; j >= 0; j = j - 1 {
      fa[j] = fa[j] * scale
    }
    dec_carry(fa)
  }
}

///|
/// Drop the low `k` decimal digits — the coefficient divided by 10^k —
/// answering the first dropped digit (the rounder's guard) and whether
/// any digit below it was nonzero (the sticky tail).
fn dec_drop_digits(fa : FixedArray[Int64], k : Int32) -> (Int32, Bool) {
  if k <= 0 {
    return (0, false)
  }
  // The first dropped digit is the one at position k−1 — readable only
  // while it sits inside the array (an alignment can drop thousands of
  // positions at once; every position past the array's own digits is a
  // zero by construction, so the guard reads 0 and the whole value is
  // the tail).
  let readable = fa.length() * 9
  let mut guard_digit = 0
  let mut tail = false
  if k >= readable {
    tail = dec_nonzero(fa)
    dec_clear(fa)
    return (0, tail)
  }
  for pos in 0..<k {
    let d = dec_digit_at(fa, pos)
    if pos == k - 1 {
      guard_digit = d
    } else if d != 0 {
      tail = true
    }
  }
  let whole = k / 9
  if whole > 0 {
    for j in 0..<(DEC_WORK_LIMBS - whole) {
      fa[j] = fa[j + whole]
    }
    for j in (DEC_WORK_LIMBS - whole)..<DEC_WORK_LIMBS {
      fa[j] = 0L
    }
  }
  let part = k % 9
  if part > 0 {
    let mut scale = 1L
    for _ in 0..<part {
      scale = scale * 10L
    }
    let mut rem = 0L
    for j = DEC_WORK_LIMBS - 1; j >= 0; j = j - 1 {
      let cur = fa[j] + rem * DEC_BASE
      fa[j] = cur / scale
      rem = cur % scale
    }
  }
  (guard_digit, tail)
}

///|
/// The decimal digit at position `pos` from the little end.
fn dec_digit_at(fa : FixedArray[Int64], pos : Int32) -> Int32 {
  let limb = fa[pos / 9]
  let mut v = limb
  for _ in 0..<(pos % 9) {
    v = v / 10L
  }
  (v % 10L).to_int()
}

///|
/// Add one at the coefficient's little end — the round-up step. The
/// carry may ripple into a fresh top digit (all nines), which the
/// finisher reads as its one-digit bump.
fn dec_add_one(fa : FixedArray[Int64]) -> Unit {
  fa[0] = fa[0] + 1L
  dec_carry(fa)
}

///|
/// Round half-to-even by a guard digit: past 5 rounds up, below 5
/// stays, and exactly 5 rounds up when the sticky tail was nonzero, the
/// dropped alignment remainder is positive, or (with both zero) the
/// kept last digit is odd. A negative alignment remainder is the one
/// case that rounds a tie *down*: the exact value sits below the tie
/// the truncated workspace spells, so half-even's "odd → up" must not
/// apply.
fn dec_round_guard(
  fa : FixedArray[Int64],
  guard_digit : Int32,
  sticky : Bool,
  residual~ : Int32 = 0,
) -> Unit {
  if guard_digit > 5 {
    // Even an all-zero coefficient takes the up-round — the one is the
    // carried digit itself (a value past half the target's unit).
    dec_add_one(fa)
  } else if guard_digit == 5 {
    // The kept last digit lives at the coefficient's little end —
    // limb 0's lowest digit, little-endian.
    if sticky || residual > 0 || (residual == 0 && fa[0] % 10L % 2L == 1L) {
      dec_add_one(fa)
    }
  }
}

// ── the finisher: round into the format ──────────────────────────────

///|
/// Round a finite intermediate into decimal128 — carry-normalized
/// workspace, its quantum exponent, and the sticky bit of digits
/// already dropped elsewhere. One rounding, at the coarser of the two
/// targets: 34 significant digits, or the subnormal floor when the
/// precision station would leave the quantum below it. `residual` is
/// the signed remainder of an alignment that dropped digits below the
/// workspace's own least digit: +1 when the exact magnitude is above
/// the workspace, −1 when below (subtraction's finer subtrahend), 0
/// when exact. A magnitude past 10^Emax is ±Inf; one that underflows
/// the floor whole is a signed zero. Answers the value and whether it
/// came through *representationally exact* — no digit dropped at the
/// reached station — the flag a cohort refinement may only run on (a
/// rounded value that gained trailing zeros would read exact).
fn dec_finish(
  neg : Bool,
  fa : FixedArray[Int64],
  exp : Int32,
  sticky : Bool,
  residual~ : Int32 = 0,
) -> (Dec128, Bool) {
  dec_carry(fa)
  let mut exp = exp
  let mut sticky = sticky
  let mut exact = !sticky && residual == 0
  let digits = dec_sig_digits(fa)
  let precision_drop = if digits > DEC_PREC { digits - DEC_PREC } else { 0 }
  // One rounding, not two. When the precision station would leave the
  // quantum below Etiny, the subnormal floor is the coarser target: drop
  // straight to it from the original coefficient. Rounding to 34 digits
  // first and then again at the floor can turn the first station's carry
  // into a false tie at the second (a subnormal result one ulp high).
  if dec_add_i32(exp, precision_drop) < DEC_ETINY {
    let (guard_digit, tail) = dec_drop_digits(fa, dec_sub_i32(DEC_ETINY, exp))
    sticky = sticky || tail
    if guard_digit != 0 || tail || residual != 0 {
      exact = false
    }
    exp = DEC_ETINY
    dec_round_guard(fa, guard_digit, sticky, residual~)
    // The kept digits plus the floor's guard fit the precision by
    // construction (`digits + exp < Etiny + 34`), so the round-up's
    // one extra digit is the only reach into the 34-digit width.
    return (dec_of_parts(neg, DEC_KIND_FINITE, fa, exp), exact)
  }
  // Precision: at most 34 significant digits.
  if precision_drop > 0 {
    let (guard_digit, tail) = dec_drop_digits(fa, precision_drop)
    sticky = sticky || tail
    // Exactness survives a drop of zeros only — a guard digit or a
    // nonzero tail is a digit the value lost.
    if guard_digit != 0 || tail || residual != 0 {
      exact = false
    }
    exp = dec_add_i32(exp, precision_drop)
    dec_round_guard(fa, guard_digit, sticky, residual~)
    // The round-up may carry a fresh top digit out (all nines): one
    // digit past the format, dropped exactly — the zero it leaves
    // cannot round again.
    let carried = dec_sig_digits(fa)
    if carried > DEC_PREC {
      let _ = dec_drop_digits(fa, carried - DEC_PREC)
      exp = dec_add_i32(exp, carried - DEC_PREC)
    }
  }
  // Range: the zero cohort stays inside the quantum range; a nonzero
  // magnitude past the ceiling is an infinity however many trailing
  // zeros its cohort carries (the adjusted exponent reads the leading
  // digit's place).
  if dec_sig_limbs(fa) == 0 {
    // The subnormal branch above already owns a zero below the floor;
    // only the ceiling can still clamp here.
    let e = if exp > DEC_EMAX { DEC_EMAX } else { exp }
    return (dec_of_parts(neg, DEC_KIND_FINITE, fa, e), exact)
  }
  if dec_add_i32(exp, dec_sig_digits(fa) - 1) > DEC_EMAX {
    return (Dec128::infinity(neg~), exact)
  }
  (dec_of_parts(neg, DEC_KIND_FINITE, fa, exp), exact)
}

///|
/// Int32 add that saturates rather than wraps — exponent arithmetic
/// over hostile inputs must fold to the range clamps, not wrap back
/// inside them.
fn dec_add_i32(a : Int32, b : Int32) -> Int32 {
  let sum = a.to_int64() + b.to_int64()
  if sum > 2_147_483_647L {
    2_147_483_647L.to_int()
  } else if sum < -2_147_483_648L {
    (-2_147_483_648L).to_int()
  } else {
    sum.to_int()
  }
}

///|
/// Int32 subtract that saturates — `dec_add_i32`'s twin. The difference
/// is computed in Int64 directly: negating `Int32::MIN` first would wrap
/// back to itself and leave the pair unclosed at that one input.
fn dec_sub_i32(a : Int32, b : Int32) -> Int32 {
  let diff = a.to_int64() - b.to_int64()
  if diff > 2_147_483_647L {
    2_147_483_647L.to_int()
  } else if diff < -2_147_483_648L {
    (-2_147_483_648L).to_int()
  } else {
    diff.to_int()
  }
}

///|
/// Wrap a workspace into a stored value — the caller has already
/// carried; the stored four limbs take the little end, the top
/// workspace limbs zero by the finisher's invariants.
fn dec_of_parts(
  neg : Bool,
  kind : Int32,
  fa : FixedArray[Int64],
  exp : Int32,
) -> Dec128 {
  {
    l0: fa[0].to_int(),
    l1: fa[1].to_int(),
    l2: fa[2].to_int(),
    l3: fa[3].to_int(),
    exp,
    flags: dec_pack_flags(neg, kind),
  }
}

// ── constructors ─────────────────────────────────────────────────────

///|
/// The NaN — one quiet NaN; the payload the format allows carries
/// nothing a value layer can read.
pub fn Dec128::nan() -> Dec128 {
  {
    l0: 0,
    l1: 0,
    l2: 0,
    l3: 0,
    exp: 0,
    flags: dec_pack_flags(false, DEC_KIND_NAN),
  }
}

///|
/// An infinity — `infinity(neg=true)` is −∞.
pub fn Dec128::infinity(neg~ : Bool = false) -> Dec128 {
  {
    l0: 0,
    l1: 0,
    l2: 0,
    l3: 0,
    exp: 0,
    flags: dec_pack_flags(neg, DEC_KIND_INF),
  }
}

///|
/// The zeroes — `zero()` is +0, `zero(neg=true)` the negative zero the
/// format keeps a sign for.
pub fn Dec128::zero(neg~ : Bool = false) -> Dec128 {
  {
    l0: 0,
    l1: 0,
    l2: 0,
    l3: 0,
    exp: 0,
    flags: dec_pack_flags(neg, DEC_KIND_FINITE),
  }
}

///|
/// The magnitude of an Int64 as workspace limbs (the unsigned domain —
/// `Int64::MIN`'s own magnitude is not a positive Int64), with its
/// sign, written into the reusable `a` scratch slot.
fn dec_load_i64(v : Int64) -> (Bool, FixedArray[Int64]) {
  let neg = v < 0L
  let bits = v.reinterpret_as_uint64()
  let mag = if neg { 0UL - bits } else { bits }
  let fa = dec_scratch.a
  dec_clear(fa)
  let mut rest = mag
  let mut i = 0
  let base = DEC_BASE.reinterpret_as_uint64()
  while rest > 0UL && i < DEC_WORK_LIMBS {
    fa[i] = (rest % base).reinterpret_as_int64()
    rest = rest / base
    i = i + 1
  }
  (neg, fa)
}

///|
/// An integer as a decimal — exact, at exponent zero.
pub fn Dec128::of_int64(v : Int64) -> Dec128 {
  let (neg, fa) = dec_load_i64(v)
  dec_finish(neg, fa, 0, false).0
}

///|
/// `v × 10^-scale` as a decimal — the fixed-point spellings' lift (a
/// parquet DECIMAL cell, an unscaled magnitude under a scale). The
/// value rounds into the format like every finite one.
pub fn Dec128::of_int64_scale(v : Int64, scale~ : Int32) -> Dec128 {
  let (neg, fa) = dec_load_i64(v)
  // `-scale` must saturate: negating `Int32::MIN` wraps back to itself,
  // which would read as the subnormal floor instead of the ceiling the
  // caller named.
  dec_finish(neg, fa, dec_sub_i32(0, scale), false).0
}

///|
/// A Double as a decimal — the double's shortest round-trip spelling,
/// read back exactly and rounded once into 34 digits; the exceptional
/// doubles map to the exceptional decimals.
pub fn Dec128::from_double(d : Double) -> Dec128 {
  if d.is_nan() {
    return Dec128::nan()
  }
  if d == @double.infinity || d == @double.neg_infinity {
    return Dec128::infinity(neg=d < 0.0)
  }
  // The signed zero's sign rides the bit pattern — the shortest
  // round-trip spelling may not carry it (the literal printer's own
  // precedent reads the reinterpreted bits).
  if d == 0.0 {
    return Dec128::zero(neg=d.reinterpret_as_int64() != 0L)
  }
  Dec128::parse_opt(d.to_string()).unwrap_or(Dec128::zero())
}

// ── predicates and reads ─────────────────────────────────────────────

///|
/// NaN — the value that equals nothing, itself included.
pub fn Dec128::is_nan(self : Dec128) -> Bool {
  dec_kind(self) == DEC_KIND_NAN
}

///|
/// ±∞.
pub fn Dec128::is_infinite(self : Dec128) -> Bool {
  dec_kind(self) == DEC_KIND_INF
}

///|
/// A finite value — the zeroes and the subnormals among them.
pub fn Dec128::is_finite(self : Dec128) -> Bool {
  dec_kind(self) == DEC_KIND_FINITE
}

///|
/// The sign bit — negative for the negative finite values, −0, and −∞;
/// false on NaN (its sign carries nothing).
pub fn Dec128::is_negative(self : Dec128) -> Bool {
  if dec_kind(self) == DEC_KIND_NAN {
    false
  } else {
    dec_neg(self)
  }
}

///|
/// A zero coefficient — +0 or −0 (never true on the exceptionals).
pub fn Dec128::is_zero(self : Dec128) -> Bool {
  dec_kind(self) == DEC_KIND_FINITE && dec_stored_sig_limbs(self) == 0
}

///|
/// The quantum exponent — the power of ten the coefficient scales by;
/// `None` on the exceptionals (their exponent is not part of the
/// value). A cohort's members differ in exactly this and the
/// coefficient's trailing zeros.
pub fn Dec128::exponent(self : Dec128) -> Int32? {
  if dec_kind(self) == DEC_KIND_FINITE {
    Some(self.exp)
  } else {
    None
  }
}

///|
/// The adjusted exponent — exponent + significant digits − 1, the
/// power of ten the leading digit sits at (the ordering magnitude); a
/// zero has no leading digit and answers one below its quantum, and the
/// exceptionals answer `None`.
pub fn Dec128::adjusted_exponent(self : Dec128) -> Int32? {
  if dec_kind(self) == DEC_KIND_FINITE {
    Some(dec_add_i32(self.exp, dec_stored_sig_digits(self) - 1))
  } else {
    None
  }
}

///|
/// The coefficient's decimal digits, most significant first, trailing
/// zeros kept — the cohort's own spelling ("150" at exponent −2 is
/// 1.50, not 1.5). Empty for a zero; `None` on the exceptionals.
pub fn Dec128::coefficient_digits(self : Dec128) -> Array[Int32]? {
  if dec_kind(self) != DEC_KIND_FINITE {
    return None
  }
  let out : Array[Int32] = []
  let n = dec_stored_sig_limbs(self)
  if n == 0 {
    return Some(out)
  }
  // The top limb unpadded, every limb below it to nine digits.
  let top = dec_limb(self, n - 1).to_string()
  for ch in top {
    out.push(ch.to_int() - 48)
  }
  for j = n - 2; j >= 0; j = j - 1 {
    let mut limb = dec_limb(self, j)
    let rev : Array[Int32] = []
    for _ in 0..<9 {
      rev.push((limb % 10L).to_int())
      limb = limb / 10L
    }
    for k = 8; k >= 0; k = k - 1 {
      out.push(rev[k])
    }
  }
  Some(out)
}

// ── comparison ───────────────────────────────────────────────────────

///|
/// The magnitudes' order: −1, 0, or 1 by numeric magnitude, cohorts
/// compared by value — equal adjusted exponents compare digit strings
/// with implicit trailing zeros (1.0 against 1.00 reads equal). Both
/// finite and nonzero (the callers screen zero and the exceptionals).
fn dec_cmp_magnitude(a : Dec128, b : Dec128) -> Int32 {
  let aa = dec_add_i32(a.exp, dec_stored_sig_digits(a) - 1)
  let ab = dec_add_i32(b.exp, dec_stored_sig_digits(b) - 1)
  if aa != ab {
    return if aa < ab { -1 } else { 1 }
  }
  let da = a.coefficient_digits().unwrap_or([])
  let db = b.coefficient_digits().unwrap_or([])
  let len = if da.length() > db.length() { da.length() } else { db.length() }
  for i in 0..<len {
    let va = if i < da.length() { da[i] } else { 0 }
    let vb = if i < db.length() { db[i] } else { 0 }
    if va != vb {
      return if va < vb { -1 } else { 1 }
    }
  }
  0
}

///|
/// The total order the sort and order-statistics read — the decimal
/// twin of the Float stack's: NaN past everything (one NaN bucket),
/// −∞ < finite < +∞, −0 and +0 equal (they are value-equal, and a
/// stable sort keeps their input order), magnitudes ascending.
pub fn Dec128::cmp_total(self : Dec128, other : Dec128) -> Int32 {
  let rank = (d : Dec128) => {
    if dec_kind(d) == DEC_KIND_NAN {
      3
    } else if dec_kind(d) == DEC_KIND_INF {
      2
    } else {
      1
    }
  }
  let ra = rank(self)
  let rb = rank(other)
  if ra != rb {
    // NaN past everything, either side. An infinity against a finite
    // value reads the infinity's own sign: −∞ sits below every finite,
    // +∞ above — whichever side of the pair carries it.
    if ra == 3 || rb == 3 {
      return if ra == 3 { 1 } else { -1 }
    }
    if ra == 2 {
      return if dec_neg(self) { -1 } else { 1 }
    }
    return if dec_neg(other) { 1 } else { -1 }
  }
  if ra == 3 {
    return 0 // one NaN bucket in the total order
  }
  if ra == 2 {
    return if dec_neg(self) == dec_neg(other) {
      0
    } else if dec_neg(self) {
      -1
    } else {
      1
    }
  }
  let za = dec_stored_sig_limbs(self) == 0
  let zb = dec_stored_sig_limbs(other) == 0
  if za || zb {
    if za && zb {
      return 0 // −0 and +0 equal
    }
    // A zero against a nonzero finite: the zero sits before every
    // positive and after every negative, its own sign unobservable
    // here (−0 equals +0 in the total order's zero bucket). The
    // returned sign follows which side is zero — reading only the
    // nonzero side's sign would reverse every `nonzero`-vs-zero pair.
    if za {
      return if dec_neg(other) { 1 } else { -1 }
    }
    return if dec_neg(self) { -1 } else { 1 }
  }
  if dec_neg(self) != dec_neg(other) {
    return if dec_neg(self) { -1 } else { 1 }
  }
  let m = dec_cmp_magnitude(self, other)
  if dec_neg(self) {
    -m
  } else {
    m
  }
}

///|
pub extend Dec128 with @shrink.Shrink::{shrink}

///|
/// The quickcheck shrink: the exceptional values are atoms (their
/// shapes have no smaller spelling), a finite value shrinks to its
/// integer part then to the signed zero — the chain the differential
/// fuzzers walk down, on the lazy iterator constructor the core's own
/// integer shrinks use — no array is built to name two candidates.
pub impl @shrink.Shrink for Dec128 with fn shrink(self : Dec128) -> Iter[Dec128] {
  guard dec_kind(self) == DEC_KIND_FINITE else { return Iter::empty() }
  let trunc = self.trunc()
  let zero = Dec128::zero(neg=dec_neg(self))
  let mut stage = if trunc.equal(self) || trunc.is_zero() { 0 } else { 1 }
  Iter(() => {
    if stage == 0 {
      if self.equal(zero) {
        return None
      }
      stage = 2
      return Some(zero)
    }
    if stage == 1 {
      stage = 0
      return Some(trunc)
    }
    return None
  })
}

///|
pub extend Dec128 with Eq::{equal, not_equal}

///|
pub extend Dec128 with Debug::{to_repr}

///|
/// Value equality — the cohort's whole set is one value (1.0 equals
/// 1.00), ±0 equals ∓0, and NaN equals nothing, itself included (the
/// Double Eq precedent; a hash carrier must canonicalize first).
pub impl Eq for Dec128 with fn equal(self : Dec128, other : Dec128) -> Bool {
  if dec_kind(self) == DEC_KIND_NAN || dec_kind(other) == DEC_KIND_NAN {
    return false
  }
  if dec_kind(self) != dec_kind(other) {
    return false
  }
  if dec_kind(self) != DEC_KIND_FINITE {
    return dec_neg(self) == dec_neg(other)
  }
  let za = dec_stored_sig_limbs(self) == 0
  let zb = dec_stored_sig_limbs(other) == 0
  if za || zb {
    return za && zb
  }
  dec_neg(self) == dec_neg(other) && dec_cmp_magnitude(self, other) == 0
}

///|
/// IEEE less-than — `false` whenever either side is NaN.
pub fn Dec128::lt(self : Dec128, other : Dec128) -> Bool {
  if dec_kind(self) == DEC_KIND_NAN || dec_kind(other) == DEC_KIND_NAN {
    false
  } else {
    self.cmp_total(other) < 0
  }
}

///|
/// IEEE less-or-equal — `false` whenever either side is NaN.
pub fn Dec128::le(self : Dec128, other : Dec128) -> Bool {
  if dec_kind(self) == DEC_KIND_NAN || dec_kind(other) == DEC_KIND_NAN {
    false
  } else {
    self.cmp_total(other) <= 0
  }
}

///|
/// IEEE greater-than — `false` whenever either side is NaN.
pub fn Dec128::gt(self : Dec128, other : Dec128) -> Bool {
  other.lt(self)
}

///|
/// IEEE greater-or-equal — `false` whenever either side is NaN.
pub fn Dec128::ge(self : Dec128, other : Dec128) -> Bool {
  other.le(self)
}

///|
/// Truncate toward zero — the integer part with the fraction dropped,
/// the magnitude's own digits kept (no rounding); NaN and ±∞ pass
/// through, and a value in (−1, 0) keeps its sign on the zero (IEEE
/// trunc's own −0). The `Decimal → Int` cast reads this before its range
/// check, the decimal twin of the double's truncating conversion.
pub fn Dec128::trunc(self : Dec128) -> Dec128 {
  if dec_kind(self) != DEC_KIND_FINITE || self.exp >= 0 {
    return self
  }
  let fa = dec_scratch.a
  dec_load_into(self, fa)
  let _ = dec_drop_digits(fa, -self.exp)
  dec_of_parts(dec_neg(self), DEC_KIND_FINITE, fa, 0)
}

///|
/// The cohort's canonical member — trailing zeros stripped (a zero
/// keeps an empty coefficient and its sign), so value-equal decimals
/// hash and key alike. The exceptionals are their own canonical shapes.
pub fn Dec128::canonical(self : Dec128) -> Dec128 {
  if dec_kind(self) != DEC_KIND_FINITE {
    return self
  }
  let fa = dec_scratch.a
  dec_load_into(self, fa)
  let mut exp = self.exp
  if dec_sig_limbs(fa) == 0 {
    return dec_of_parts(dec_neg(self), DEC_KIND_FINITE, fa, 0)
  }
  while dec_sig_digits(fa) > 1 && dec_digit_at(fa, 0) == 0 {
    let _ = dec_drop_digits(fa, 1)
    exp = dec_add_i32(exp, 1)
  }
  dec_of_parts(dec_neg(self), DEC_KIND_FINITE, fa, exp)
}

///|
/// Canonical key parts for columnar row hashing and equality:
/// `(kind_sign, exp, l0, l1, l2, l3)`. NaN collapses to one shape
/// (`5, 0, 0, 0, 0, 0`) regardless of sign, ±0 to the zero shape
/// (`0, 0, 0, 0, 0, 0`), infinities to `3`/`4`, and finite non-zero values
/// to their canonical cohort member's sign (`1`/`2`), exponent and limbs.
/// Two decimals are one key exactly when these tuples are equal, so key
/// hashing and equality stay in step without a per-cell string.
#doc(hidden)
#internal(engine, "MoonFrame execution engine API")
pub fn Dec128::key_parts(
  self : Dec128,
) -> (Int32, Int32, Int32, Int32, Int32, Int32) {
  if dec_kind(self) == DEC_KIND_NAN {
    (5, 0, 0, 0, 0, 0)
  } else if self.is_zero() {
    (0, 0, 0, 0, 0, 0)
  } else if dec_kind(self) == DEC_KIND_INF {
    (if dec_neg(self) { 4 } else { 3 }, 0, 0, 0, 0, 0)
  } else {
    let canonical = self.canonical()
    (
      if dec_neg(canonical) {
        2
      } else {
        1
      },
      canonical.exp,
      canonical.l0,
      canonical.l1,
      canonical.l2,
      canonical.l3,
    )
  }
}

// ── arithmetic ───────────────────────────────────────────────────────

///|
/// Negation — the sign flipped on the finite values and the zeroes
/// (−0 stays a value); NaN unchanged (its sign carries nothing).
pub fn Dec128::neg(self : Dec128) -> Dec128 {
  if dec_kind(self) == DEC_KIND_NAN {
    return self
  }
  { ..self, flags: dec_pack_flags(!dec_neg(self), dec_kind(self)), }
}

///|
/// Absolute value — the sign cleared; NaN unchanged.
pub fn Dec128::abs(self : Dec128) -> Dec128 {
  if dec_kind(self) == DEC_KIND_NAN {
    return self
  }
  { ..self, flags: dec_pack_flags(false, dec_kind(self)), }
}

///|
/// Load the stored inline limbs into a cleared workspace `fa`.
fn dec_load_into(d : Dec128, fa : FixedArray[Int64]) -> Unit {
  dec_clear(fa)
  fa[0] = d.l0.to_int64()
  fa[1] = d.l1.to_int64()
  fa[2] = d.l2.to_int64()
  fa[3] = d.l3.to_int64()
}

///|
/// Addition. NaN dominates; a like-signed infinity absorbs (opposing
/// ones make the NaN); a zero operand keeps the addends' finer
/// exponent (the preferred exponent) and the round-to-nearest zero
/// sign. Finite pairs align at 35 digits below the coarser exponent —
/// `DEC_ALIGN_GUARD` digits below the coarser exponent, with fallen digits
/// tracked as a signed residual (`+1`, `-1`, or `0`) rather than folded into
/// the sticky bit. An exact sum refines to the addends' finer exponent while
/// the format's 34 digits hold.
pub fn Dec128::add(self : Dec128, other : Dec128) -> Dec128 {
  dec_add_sub(self, other, false)
}

///|
/// Subtraction — the subtrahend negated, cohort and sign carried.
pub fn Dec128::sub(self : Dec128, other : Dec128) -> Dec128 {
  dec_add_sub(self, other, true)
}

///|
/// A zero at `preferred` — the additive result's cohort, clamped into
/// the quantum range by the finisher. The sign is the IEEE round-to-
/// nearest rule's: a sum of two zeroes is negative only when both
/// addends are (after the subtrahend's sign flip).
fn dec_zero_at(preferred : Int32, neg : Bool) -> Dec128 {
  let fa = dec_scratch.z
  dec_clear(fa)
  dec_finish(neg, fa, preferred, false).0
}

///|
/// The exact sum of a nonzero value and a zero at the finer exponent
/// `preferred`: append the zeros the finer quantum names, then let the
/// finisher drop what a 34-digit coefficient cannot hold. The appended
/// digits are zeros, so a drop is exact; the finisher still clamps a
/// quantum below the subnormal floor.
fn dec_refine_to_exp(v : Dec128, preferred : Int32) -> Dec128 {
  let digits = dec_stored_sig_digits(v)
  let needed = dec_add_i32(digits, dec_sub_i32(v.exp, preferred))
  let keep = if needed > DEC_PREC { DEC_PREC } else { needed }
  let shift = dec_sub_i32(keep, digits)
  let new_exp = dec_add_i32(preferred, dec_sub_i32(needed, keep))
  let fa = dec_scratch.a
  dec_load_into(v, fa)
  if shift > 0 {
    dec_shift_left(fa, shift)
  }
  dec_finish(dec_neg(v), fa, new_exp, false).0
}

///|
/// The adder behind `add` / `sub`.
fn dec_add_sub(a : Dec128, b : Dec128, sub : Bool) -> Dec128 {
  if dec_kind(a) == DEC_KIND_NAN || dec_kind(b) == DEC_KIND_NAN {
    return Dec128::nan()
  }
  let bn = if sub { b.neg() } else { b }
  if dec_kind(a) == DEC_KIND_INF || dec_kind(bn) == DEC_KIND_INF {
    if dec_kind(a) == DEC_KIND_INF && dec_kind(bn) == DEC_KIND_INF {
      if dec_neg(a) == dec_neg(bn) {
        return a
      }
      return Dec128::nan() // ∞ + (−∞): the invalid shape
    }
    return if dec_kind(a) == DEC_KIND_INF { a } else { bn }
  }
  // The preferred exponent is the finer of the two even when one
  // addend is zero: `1.5 + 0.00` is `1.50`, and two zeroes keep the
  // finer quantum (their sign is the round-to-nearest rule's).
  let preferred = if a.exp < bn.exp { a.exp } else { bn.exp }
  let a_zero = dec_stored_sig_limbs(a) == 0
  let b_zero = dec_stored_sig_limbs(bn) == 0
  if a_zero || b_zero {
    if a_zero && b_zero {
      return dec_zero_at(preferred, dec_neg(a) && dec_neg(bn))
    }
    return if a_zero {
      dec_refine_to_exp(bn, preferred)
    } else {
      dec_refine_to_exp(a, preferred)
    }
  }
  // The alignment: the addends' finer exponent, unless the exponents
  // sit more than the guard width apart — then the finer addend's
  // digits all fall below the coarser one's 35-digit guard window, and
  // the alignment works at the window's foot instead. The fallen
  // digits are not merely a sticky bit: their sign relative to the
  // truncated workspace decides which way a tie rounds, so
  // `dec_align_to` reports whether anything nonzero fell and the adder
  // turns that into a signed residual. The guard (35) plus a 34-digit
  // addend is 69 digits, inside the workspace's 70 with the carry to
  // spare.
  let e_fine = if a.exp < bn.exp { a.exp } else { bn.exp }
  let e_coarse = if a.exp >= bn.exp { a.exp } else { bn.exp }
  let window_foot = dec_add_i32(e_coarse, -DEC_ALIGN_GUARD)
  let e_work = if window_foot > e_fine { window_foot } else { e_fine }
  let wa = dec_scratch.a
  dec_load_into(a, wa)
  let wb = dec_scratch.b
  dec_load_into(bn, wb)
  let ra = dec_align_to(wa, a.exp, e_work)
  let rb = dec_align_to(wb, bn.exp, e_work)
  if dec_neg(a) == dec_neg(bn) {
    dec_add_work(wa, wb)
    // Same sign: either fallen remainder raises the exact magnitude
    // above the truncated sum.
    let residual = if ra != 0 || rb != 0 { 1 } else { 0 }
    dec_finish(dec_neg(a), wa, e_work, false, residual~).0
  } else {
    let m = dec_cmp_work(wa, wb)
    if m == 0 {
      // x + (−x): the positive zero at the addends' finer quantum.
      dec_zero_at(preferred, false)
    } else if m > 0 {
      dec_sub_work(wa, wb)
      // |a| > |b|: a fallen digit in `a` leaves the exact difference
      // above the truncated one; one in `b` leaves it below.
      let residual = if ra != 0 { 1 } else if rb != 0 { -1 } else { 0 }
      dec_finish(dec_neg(a), wa, e_work, false, residual~).0
    } else {
      dec_sub_work(wb, wa)
      // |b| > |a|, the mirror.
      let residual = if rb != 0 { 1 } else if ra != 0 { -1 } else { 0 }
      dec_finish(dec_neg(bn), wb, e_work, false, residual~).0
    }
  }
}

///|
/// Refine an exact result toward a coarser (larger) preferred
/// exponent: trailing zeros stripped from the coefficient, never past
/// the preferred. Division's refinement — the exact quotient's guard
/// scaling shifts back out.
fn dec_refine_up(out : Dec128, preferred : Int32) -> Dec128 {
  if dec_kind(out) != DEC_KIND_FINITE || dec_stored_sig_limbs(out) == 0 {
    return out
  }
  if out.exp >= preferred {
    return out
  }
  let fa = dec_scratch.a
  dec_load_into(out, fa)
  let mut exp = out.exp
  while exp < preferred && dec_sig_digits(fa) > 1 && dec_digit_at(fa, 0) == 0 {
    let _ = dec_drop_digits(fa, 1)
    exp = dec_add_i32(exp, 1)
  }
  dec_of_parts(dec_neg(out), DEC_KIND_FINITE, fa, exp)
}

///|
/// Move a workspace from exponent `from` to the alignment `to`,
/// answering whether any nonzero digit fell below the workspace. A
/// finer target shifts left (trailing zeros appended — exact, bounded
/// by the adder's guard); a coarser one drops digits. The first
/// dropped digit counts: it is the first digit of a remainder smaller
/// than the workspace's least unit, and the adder needs its sign, not
/// only the tail behind it.
fn dec_align_to(fa : FixedArray[Int64], from : Int32, to : Int32) -> Int32 {
  if to == from {
    return 0
  }
  if to < from {
    dec_shift_left(fa, dec_sub_i32(from, to))
    return 0
  }
  let (guard_digit, tail) = dec_drop_digits(fa, dec_sub_i32(to, from))
  if guard_digit != 0 || tail {
    1
  } else {
    0
  }
}

///|
/// Workspace add — little-endian limb sums, carries after.
fn dec_add_work(a : FixedArray[Int64], b : FixedArray[Int64]) -> Unit {
  for i in 0..<DEC_WORK_LIMBS {
    a[i] = a[i] + b[i]
  }
  dec_carry(a)
}

///|
/// Workspace subtract — `a − b`, magnitudes, a ≥ b by the callers.
fn dec_sub_work(a : FixedArray[Int64], b : FixedArray[Int64]) -> Unit {
  let mut borrow = 0L
  for i in 0..<DEC_WORK_LIMBS {
    let cur = a[i] - b[i] + borrow
    if cur < 0L {
      a[i] = cur + DEC_BASE
      borrow = -1L
    } else {
      a[i] = cur
      borrow = 0L
    }
  }
}

///|
/// Workspace magnitude compare — little-endian from the top.
fn dec_cmp_work(a : FixedArray[Int64], b : FixedArray[Int64]) -> Int32 {
  for i = DEC_WORK_LIMBS - 1; i >= 0; i = i - 1 {
    if a[i] != b[i] {
      return if a[i] < b[i] { -1 } else { 1 }
    }
  }
  0
}

///|
/// Multiplication. NaN dominates, an infinity times a zero is the
/// NaN, an infinity times anything else the signed infinity. The
/// finite product is exact in the workspace (68 digits), rounded once,
/// an exact one keeping the operands' exponents' sum — the preferred
/// exponent, cohort trailing zeros and all.
pub fn Dec128::mul(self : Dec128, other : Dec128) -> Dec128 {
  if dec_kind(self) == DEC_KIND_NAN || dec_kind(other) == DEC_KIND_NAN {
    return Dec128::nan()
  }
  if dec_kind(self) == DEC_KIND_INF || dec_kind(other) == DEC_KIND_INF {
    // ∞ × 0 is the NaN — and the zero test reads the *finite* side's
    // coefficient: an infinity's own limbs are zero by construction.
    let self_zero = dec_kind(self) == DEC_KIND_FINITE &&
      dec_stored_sig_limbs(self) == 0
    let other_zero = dec_kind(other) == DEC_KIND_FINITE &&
      dec_stored_sig_limbs(other) == 0
    if self_zero || other_zero {
      return Dec128::nan()
    }
    return Dec128::infinity(neg=dec_neg(self) != dec_neg(other))
  }
  if dec_stored_sig_limbs(self) == 0 || dec_stored_sig_limbs(other) == 0 {
    // A zero product keeps the preferred exponent, the operands'
    // exponents' sum, clamped into the quantum range.
    return dec_zero_at(
      dec_add_i32(self.exp, other.exp),
      dec_neg(self) != dec_neg(other),
    )
  }
  let out = dec_scratch.a
  dec_clear(out)
  let na = dec_stored_sig_limbs(self)
  let nb = dec_stored_sig_limbs(other)
  for i in 0..<na {
    for j in 0..<nb {
      out[i + j] = out[i + j] + dec_limb(self, i) * dec_limb(other, j)
      dec_carry(out)
    }
  }
  dec_finish(
    dec_neg(self) != dec_neg(other),
    out,
    dec_add_i32(self.exp, other.exp),
    false,
  ).0
}

///|
/// Division. 0/0 and ∞/∞ are the NaN; a nonzero over a zero the
/// signed infinity; a zero over a nonzero the signed zero; an infinity
/// over a finite (or the mirror) the fitting extreme. The finite
/// quotient carries 35 digits before its one rounding (the 35th is
/// the guard a tie reads), and an exact quotient's guard scaling
/// shifts back out toward the preferred exponent — dividend exponent
/// minus divisor exponent.
pub fn Dec128::div(self : Dec128, other : Dec128) -> Dec128 {
  if dec_kind(self) == DEC_KIND_NAN || dec_kind(other) == DEC_KIND_NAN {
    return Dec128::nan()
  }
  if dec_kind(self) == DEC_KIND_INF {
    if dec_kind(other) == DEC_KIND_INF {
      return Dec128::nan()
    }
    return Dec128::infinity(neg=dec_neg(self) != dec_neg(other))
  }
  if dec_kind(other) == DEC_KIND_INF {
    // A finite over an infinity is the zero at the subnormal floor (the
    // infinity names no quantum; the standard's division rule clamps).
    return dec_zero_at(DEC_ETINY, dec_neg(self) != dec_neg(other))
  }
  let a_zero = dec_stored_sig_limbs(self) == 0
  let b_zero = dec_stored_sig_limbs(other) == 0
  if a_zero && b_zero {
    return Dec128::nan()
  }
  if b_zero {
    return Dec128::infinity(neg=dec_neg(self) != dec_neg(other))
  }
  if a_zero {
    // A zero over a finite keeps the preferred exponent, the operands'
    // exponents' difference.
    return dec_zero_at(
      dec_sub_i32(self.exp, other.exp),
      dec_neg(self) != dec_neg(other),
    )
  }
  // Scale the dividend so the quotient shows at least 35 digits — the
  // stored operands hold at most 34 digits each, so the width is never
  // negative (the clamp a 35-plus-digit dividend would need cannot
  // arise inside the format).
  let da = dec_stored_sig_digits(self)
  let db = dec_stored_sig_digits(other)
  let s = DEC_PREC + 1 + db - da
  let numer = dec_scratch.a
  dec_load_into(self, numer)
  dec_shift_left(numer, s)
  let divisor = dec_scratch.b
  dec_load_into(other, divisor)
  let (quot, rem_exact) = dec_div_work(numer, divisor)
  let exp = dec_add_i32(dec_sub_i32(self.exp, other.exp), -s)
  let (out, fin_exact) = dec_finish(
    dec_neg(self) != dec_neg(other),
    quot,
    exp,
    !rem_exact,
  )
  if !rem_exact || !fin_exact {
    return out
  }
  dec_refine_up(out, dec_sub_i32(self.exp, other.exp))
}

///|
/// Long division of workspaces: `numer / divisor`, the dividend
/// already scaled so the quotient's digits fit — schoolbook in base
/// 10^9, one quotient limb per step. The digit is the largest `q` whose
/// product with the divisor stays under the running remainder, found by
/// a bounded binary search over the base's own range: an estimate off
/// the top limbs is not an upper bound once the divisor's top limb is
/// small, and walking an overshoot down one at a time can take a
/// hundred million steps on an ordinary 19-digit divisor. Answers the
/// quotient workspace and whether the remainder came out exactly zero.
fn dec_div_work(
  numer : FixedArray[Int64],
  divisor : FixedArray[Int64],
) -> (FixedArray[Int64], Bool) {
  let quot = dec_scratch.q
  dec_clear(quot)
  // The running remainder, one limb longer than the divisor's count.
  let rem = dec_scratch.r
  dec_clear(rem)
  for i = DEC_WORK_LIMBS - 1; i >= 0; i = i - 1 {
    // rem = rem · BASE + numer[i].
    let mut carry = numer[i]
    for j = 0; j <= DEC_WORK_LIMBS; j = j + 1 {
      let cur = rem[j] * DEC_BASE + carry
      rem[j] = cur % DEC_BASE
      carry = cur / DEC_BASE
    }
    if carry != 0L || !dec_rem_zero(rem) {
      // The quotient digit lies in [0, BASE): the divisor has `nb`
      // limbs, so its leading limb bounds `rem / divisor` below BASE.
      // Binary-search the largest feasible digit — at most 30 compares,
      // independent of how the divisor's limbs are shaped.
      let mut lo = 0L
      let mut hi = DEC_BASE - 1L
      while lo < hi {
        let mid = lo + (hi - lo + 1L) / 2L
        if dec_rem_lt_mul(rem, divisor, mid) {
          hi = mid - 1L
        } else {
          lo = mid
        }
      }
      dec_rem_sub_mul(rem, divisor, lo)
      quot[i] = lo
    }
  }
  (quot, dec_rem_zero(rem))
}

///|
/// The remainder workspace's all-zero-ness.
fn dec_rem_zero(rem : FixedArray[Int64]) -> Bool {
  for v in rem {
    if v != 0L {
      return false
    }
  }
  true
}

///|
/// Whether `rem < q · divisor` — the quotient estimate's overshoot
/// test, on the product accumulated limb-wise into a scratch.
fn dec_rem_lt_mul(
  rem : FixedArray[Int64],
  divisor : FixedArray[Int64],
  q : Int64,
) -> Bool {
  let prod = dec_scratch.p
  let mut carry = 0L
  for i in 0..<(DEC_WORK_LIMBS + 1) {
    let d = if i < DEC_WORK_LIMBS { divisor[i] } else { 0L }
    let cur = q * d + carry
    prod[i] = cur % DEC_BASE
    carry = cur / DEC_BASE
  }
  // rem < prod, little-endian from the top (carry-out past prod means
  // the product left the window — rem is certainly below it).
  for i = DEC_WORK_LIMBS; i >= 0; i = i - 1 {
    if rem[i] != prod[i] {
      return rem[i] < prod[i]
    }
  }
  false
}

///|
/// `rem −= q · divisor` in place — magnitudes, the callers having
/// proven the product fits under the remainder.
fn dec_rem_sub_mul(
  rem : FixedArray[Int64],
  divisor : FixedArray[Int64],
  q : Int64,
) -> Unit {
  let mut borrow = 0L
  for i in 0..<(DEC_WORK_LIMBS + 1) {
    let d = if i < DEC_WORK_LIMBS { divisor[i] } else { 0L }
    let sub = q * d + borrow
    borrow = sub / DEC_BASE
    let mut cur = rem[i] - sub % DEC_BASE
    while cur < 0L {
      cur = cur + DEC_BASE
      borrow = borrow + 1L
    }
    rem[i] = cur
  }
}

// ── quantize, conversions ────────────────────────────────────────────

///|
/// Round to `places` decimal places — the `round` verb's quantum
/// arithmetic: the result's exponent is exactly −places, the value
/// rounded half-to-even into it (NaN and ±∞ pass through). A finite
/// value whose coefficient cannot hold that exponent (past 34 digits
/// there) is the quantize-invalid shape, a NaN — except a zero
/// coefficient, which has no significant digit to overflow and is the
/// zero at any quantum (`quantize(0, 1E-35)` is `0E-35`).
pub fn Dec128::quantize(self : Dec128, places~ : Int32) -> Dec128 {
  if dec_kind(self) != DEC_KIND_FINITE {
    return self
  }
  // `-places` must saturate: negating `Int32::MIN` wraps back to
  // itself, which would read as an exponent far below the format
  // instead of the far-above one the caller named.
  let target = dec_sub_i32(0, places)
  // The impossible targets: an exponent outside the format's own
  // quantum range, a value whose digits past the target run beyond the
  // format's 34, and a target that rounds up past `Emax` even though
  // its quantum is nominal. Each is the quantize-invalid shape, a NaN.
  if target < DEC_ETINY || target > DEC_EMAX {
    return Dec128::nan()
  }
  let fa = dec_scratch.a
  dec_load_into(self, fa)
  // The width test reads the coefficient's significant digits, which a
  // zero does not have: a zero coefficient fits every quantum inside the
  // format's range (the zero is `0E<target>` there), so it is exempt
  // from the 34-digit bound. The shift / round steps below are no-ops on
  // a zero, and the `Emax` re-check already skips one.
  if dec_sig_limbs(fa) != 0 {
    let adj = dec_add_i32(self.exp, dec_sig_digits(fa) - 1)
    if dec_sub_i32(adj, target) + 1 > DEC_PREC {
      return Dec128::nan()
    }
  }
  let mut sticky = false
  let mut guard_digit = 0
  if target > self.exp {
    // Coarser (fewer places): the digits past the target drop off and
    // the guard rounds them.
    let (g, tail) = dec_drop_digits(fa, dec_sub_i32(target, self.exp))
    guard_digit = g
    sticky = tail
  } else if target < self.exp {
    // Finer (more places): trailing zeros appended, exact — the width
    // the earlier check refuses is exactly the width this shift cannot
    // hold, so no second refusal exists here.
    dec_shift_left(fa, dec_sub_i32(self.exp, target))
  }
  dec_round_guard(fa, guard_digit, sticky)
  // A value at the ceiling may round past `Emax`, which has no
  // representation at the target quantum. (The coefficient itself stays
  // within 34 digits: a rounding carry needs a kept width of 34, and a
  // nonzero guard means at most 33 digits were kept.)
  if dec_sig_limbs(fa) != 0 &&
    dec_add_i32(target, dec_sig_digits(fa) - 1) > DEC_EMAX {
    return Dec128::nan()
  }
  dec_of_parts(dec_neg(self), DEC_KIND_FINITE, fa, target)
}

///|
/// The value as an Int64 — exact when every digit is an integer digit,
/// `None` otherwise (a fraction, a magnitude past Int64, or an
/// exceptional).
pub fn Dec128::to_int64(self : Dec128) -> Int64? {
  if dec_kind(self) != DEC_KIND_FINITE {
    return None
  }
  let fa = dec_scratch.a
  dec_load_into(self, fa)
  if dec_sig_limbs(fa) == 0 {
    // A zero is the integer zero at any quantum — the shift-width guard
    // below reads the coefficient's digits, which a zero does not have.
    return Some(0L)
  }
  if self.exp < 0 {
    // Integral only when every dropped digit is zero — the guard digit
    // included (2.50 is 2.5, not 2).
    let (guard_digit, tail) = dec_drop_digits(fa, -self.exp)
    if guard_digit != 0 || tail {
      return None
    }
  } else if self.exp > 0 {
    let digits = dec_sig_digits(fa)
    if digits + self.exp > DEC_WORK_LIMBS * 9 {
      return None
    }
    dec_shift_left(fa, self.exp)
  }
  dec_work_to_int64(dec_neg(self), fa)
}

///|
/// The workspace's limbs as a signed Int64 — `None` past the range.
fn dec_work_to_int64(neg : Bool, fa : FixedArray[Int64]) -> Int64? {
  // A magnitude past 19 digits cannot fit either Int64 limit, and the
  // UInt64 accumulator below would wrap on it — refuse before
  // accumulating, never reading a wrapped value as the answer.
  if dec_sig_digits(fa) > 19 {
    return None
  }
  let mut mag = 0UL
  for i = DEC_WORK_LIMBS - 1; i >= 0; i = i - 1 {
    mag = mag * DEC_BASE.reinterpret_as_uint64() + fa[i].reinterpret_as_uint64()
  }
  let limit = if neg {
    9_223_372_036_854_775_808UL // |MIN| reads back exactly
  } else {
    9_223_372_036_854_775_807UL
  }
  if mag > limit {
    return None
  }
  let v = mag.reinterpret_as_int64()
  Some(if neg { -v } else { v })
}

///|
/// The render's own spelling read by the double parser. The spelling is
/// always syntactically valid, so the only failure is a magnitude past
/// the double range: the rounding maps that to the matching infinity,
/// never to a NaN (a finite decimal and a NaN are different values).
fn dec_parse_double_rounded(s : String, neg : Bool) -> Double {
  @string.parse_double(s.clamped_view()) catch {
    _ => if neg { @double.neg_infinity } else { @double.infinity }
  }
}

///|
/// The value as a Double — the decimal spelling read by the double
/// parser (a correctly-rounded conversion), the exceptionals mapped
/// across, an overflowing finite magnitude to ±∞.
pub fn Dec128::to_double(self : Dec128) -> Double {
  if dec_kind(self) == DEC_KIND_NAN {
    return @double.not_a_number
  }
  if dec_kind(self) == DEC_KIND_INF {
    return if dec_neg(self) { @double.neg_infinity } else { @double.infinity }
  }
  dec_parse_double_rounded(self.to_string_value(), dec_neg(self))
}

// ── parse and render ─────────────────────────────────────────────────

///|
/// Parse a decimal spelling — the render's own forms read back
/// exactly: an optional sign, digits with an optional point (`.5`
/// among them), an optional decimal exponent `[eE][+-]?digits`, and
/// the exceptional spellings `inf` / `+inf` / `-inf` / `NaN`. The
/// significant digits accumulate into the workspace and round once (a
/// hundred-digit literal is a value past 34 significant digits, not a
/// refusal); `None` for any other shape.
pub fn Dec128::parse_opt(s : String) -> Dec128? {
  let n = s.length()
  if n == 0 {
    return None
  }
  let mut i = 0
  let neg = if s[i] == '+' {
    i = 1
    false
  } else if s[i] == '-' {
    i = 1
    true
  } else {
    false
  }
  if i >= n {
    return None
  }
  let is_digit = (u : Int32) => u >= 48 && u <= 57
  // The exceptional spellings, sign already read.
  if n - i == 3 {
    if s[i].to_int() == 105 &&
      s[i + 1].to_int() == 110 &&
      s[i + 2].to_int() == 102 {
      return Some(Dec128::infinity(neg~))
    }
    if !neg &&
      s[i].to_int() == 78 &&
      s[i + 1].to_int() == 97 &&
      s[i + 2].to_int() == 78 {
      return Some(Dec128::nan())
    }
  }
  // Digits: the integer part, an optional point, the fraction. Leading
  // zeros carry no magnitude — skipped before the workspace; past 70
  // significant digits the tail drops into the sticky bit.
  let fa = dec_scratch.a
  dec_clear(fa)
  let mut seen_any_digit = false
  let mut seen_significant = false
  let mut sig_collected = 0
  let mut tail_nonzero = false
  let mut frac_digits = 0
  let mut int_overflow_digits = 0
  // One digit in: `true` when the workspace was already full — an
  // integer-part digit then scales the value (×10 each), a fraction
  // digit only folds its nonzero-ness into the sticky tail.
  fn take_digit(unit : Int32, is_int : Bool) -> Bool {
    let d = unit - 48
    seen_any_digit = true
    if d == 0 && !seen_significant {
      return false // a leading zero scales nothing
    }
    seen_significant = true
    if sig_collected < DEC_DIGIT_LIMIT {
      // fa = fa·10 + d, little-endian.
      let mut carry = d.to_int64()
      for k in 0..<DEC_WORK_LIMBS {
        let cur = fa[k] * 10L + carry
        fa[k] = cur % DEC_BASE
        carry = cur / DEC_BASE
      }
      sig_collected = sig_collected + 1
      return false
    }
    if d != 0 {
      tail_nonzero = true
    }
    is_int
  }
  while i < n && is_digit(s[i].to_int()) {
    if take_digit(s[i].to_int(), true) {
      int_overflow_digits = int_overflow_digits + 1
    }
    i = i + 1
  }
  if i < n && s[i] == '.' {
    i = i + 1
    while i < n && is_digit(s[i].to_int()) {
      // Only a fraction digit the workspace still holds moves the
      // value's exponent. Digits past the 70-digit workspace join the
      // sticky tail; counting them here would shrink the value by a
      // power of ten (they are below the retained coefficient, not
      // additional places it names).
      let was_full = sig_collected >= DEC_DIGIT_LIMIT
      let _ = take_digit(s[i].to_int(), false)
      if !was_full {
        frac_digits = frac_digits + 1
      }
      i = i + 1
    }
  }
  if !seen_any_digit {
    return None
  }
  // The exponent tail.
  let mut exp10 = 0
  if i < n && (s[i] == 'e' || s[i] == 'E') {
    i = i + 1
    let eneg = if i < n && s[i] == '+' {
      i = i + 1
      false
    } else if i < n && s[i] == '-' {
      i = i + 1
      true
    } else {
      false
    }
    if i >= n || !is_digit(s[i].to_int()) {
      return None
    }
    let mut ev = 0L
    while i < n && is_digit(s[i].to_int()) {
      if ev < 9_000_000_000L {
        ev = ev * 10L + (s[i].to_int() - 48).to_int64()
      }
      i = i + 1
    }
    // Saturate into the finisher's clamps rather than wrap.
    if ev > 2_000_000_000L {
      ev = 2_000_000_000L
    }
    exp10 = if eneg { -ev.to_int() } else { ev.to_int() }
  }
  if i != n {
    return None
  }
  let exp = dec_add_i32(dec_add_i32(exp10, int_overflow_digits), -frac_digits)
  Some(dec_finish(neg, fa, exp, tail_nonzero).0)
}

///|
pub extend Dec128 with Show::{to_string, output}

///|
/// `Show` renders the value form (`1.50`, `NaN`, `-inf`) — the same
/// spelling every cell form shares.
pub impl Show for Dec128 with fn output(self : Dec128, logger) -> Unit {
  logger.write_string(self.to_string_value())
}

///|
/// The value's own spelling — the exact stored value, cohort kept, so
/// `parse_opt` reads every spelling back to the same exponent and sign.
/// Positional when the leading digit sits from 10^-6 through 10^39 and
/// the quantum is not positive; scientific beyond, and for a positive
/// quantum whose trailing zeros would otherwise read back as a coarser
/// position. The zeroes carry their own quantum (`0`, `0.00`, `0E+2`),
/// and the exceptionals spell `inf` / `-inf` / `NaN`.
fn Dec128::to_string_value(self : Dec128) -> String {
  if dec_kind(self) == DEC_KIND_NAN {
    return "NaN"
  }
  if dec_kind(self) == DEC_KIND_INF {
    return if dec_neg(self) { "-inf" } else { "inf" }
  }
  let sign = if dec_neg(self) { "-" } else { "" }
  let digits = self.coefficient_digits().unwrap_or([])
  if digits.length() == 0 {
    if self.exp == 0 {
      return sign + "0"
    }
    if self.exp < 0 {
      let places = -self.exp
      if places <= 6 {
        let mut out = sign + "0."
        for _ in 0..<places {
          out = out + "0"
        }
        return out
      }
      return sign + "0E\{self.exp}"
    }
    return sign + "0E+\{self.exp}"
  }
  let adj = dec_add_i32(self.exp, digits.length() - 1)
  // A positive quantum has trailing integer zeros that a positional
  // spelling would absorb into the coefficient; scientific keeps them in
  // the exponent, where the cohort lives.
  if adj >= 40 || adj <= -7 || self.exp > 0 {
    let mut out = sign + "\{digits[0]}"
    if digits.length() > 1 {
      out = out + "."
      for k in 1..<digits.length() {
        out = out + "\{digits[k]}"
      }
    }
    out + "E\{adj}"
  } else if adj >= 0 {
    // Positional with an integer part. At exponent zero the coefficient
    // is the whole integer, so no point (and no trailing zero) is added —
    // `76` round-trips as exponent zero, not as `76.0`.
    let int_len = adj + 1
    let mut out = sign
    for k in 0..<int_len {
      out = out + "\{digits[k]}"
    }
    if int_len < digits.length() {
      out = out + "."
      for k in int_len..<digits.length() {
        out = out + "\{digits[k]}"
      }
    }
    out
  } else {
    // A pure fraction.
    let zeros = -adj - 1
    let mut out = sign + "0."
    for _ in 0..<zeros {
      out = out + "0"
    }
    for d in digits {
      out = out + "\{d}"
    }
    out
  }
}
