/-!
# Float constants and small helpers, once

`pi`, the two infinities, floor into an `Int`, `x || 1`, `hypot` and the
median, with no imports so any module can open them.
-/

namespace Verified.FloatConst

def pi : Float := 3.141592653589793

/-- IEEE +∞ — `Infinity`; the `?? Infinity` of an absent distance, which loses
every comparison. -/
def posInf : Float := 1.0 / 0.0

/-- IEEE −∞. -/
def negInf : Float := (-1.0) / 0.0

/-- `n` copies of `x`, filled in place. `FloatArray.mk (Array.replicate n x)`
first builds an `n`-pointer `Array` and then copies it, twice the table's size
while it lives. -/
def floats (n : Nat) (x : Float) : FloatArray := Id.run do
  let mut a := FloatArray.emptyWithCapacity n
  for _ in [0:n] do a := a.push x
  return a

#guard (floats 3 1.5).data == #[1.5, 1.5, 1.5]
#guard (floats 0 1.5).size == 0

/-- Floor into an `Int`, the grid-cell index. -/
def floorInt (x : Float) : Int := (Float.floor x).toInt64.toInt

/-- `x || 1`: zero and NaN become 1. -/
def orOne (x : Float) : Float := if x == 0 || x.isNaN then 1 else x

/-- `n.toFloat` through the 64-bit cast when `n` fits: `Nat.toFloat` goes
through `Float.ofScientific` and GMP on every call. Below `2^63` the two agree;
it is `opaque`, so the guard sweep below pins that instead of a theorem. -/
def natToFloat (n : Nat) : Float :=
  let w := n.toUInt64
  if w.toNat == n then w.toFloat else n.toFloat

#guard ((List.range 70000).all fun n => natToFloat n == n.toFloat)
#guard ((List.range 64).all fun k =>
  [2 ^ k - 1, 2 ^ k, 2 ^ k + 1, 3 * 2 ^ k + 1].all fun n => natToFloat n == n.toFloat)
#guard ([2 ^ 53 + 1, 2 ^ 63 - 1, 2 ^ 63, 2 ^ 64 - 1, 2 ^ 64, 2 ^ 64 + 1, 2 ^ 70 + 12345,
  10 ^ 30].all fun n => natToFloat n == n.toFloat)

/-- `Math.hypot(x, y)` as `sqrt (x² + y²)` — within an ULP of the libm hypot
at these magnitudes; the modules that measured this say so in their headers. -/
def hyp (x y : Float) : Float := Float.sqrt (x * x + y * y)

/-- The median: ascending, the middle value or the mean of the middle pair.
`0` when empty. -/
def median (values : List Float) : Float :=
  if h0 : values.length = 0 then 0 else
  let sorted := (values.mergeSort (fun a b => decide (a ≤ b))).toArray
  have hs : sorted.size = values.length := by simp [sorted]
  let mid := sorted.size / 2
  have hmid : mid < sorted.size := by omega
  if h2 : sorted.size % 2 = 0 then
    have hm1 : mid - 1 < sorted.size := by omega
    (sorted[mid-1] + sorted[mid]) / 2
  else sorted[mid]

/-- Equal within `1e-9`, for a guard on a computed float. -/
def approx (a b : Float) : Bool := Float.abs (a - b) < 1e-9

#guard median [3, 1, 2] == 2 && median [4, 1, 3, 2] == 2.5 && median [] == 0
#guard pi == 3.14159265358979323846
#guard posInf > 1e308 && negInf < -1e308 && !(posInf == negInf)
#guard floorInt 2.7 == 2 && floorInt (-2.2) == -3
#guard orOne 0 == 1 && orOne (0.0 / 0.0) == 1 && orOne 3 == 3
#guard hyp 3 4 == 5

end Verified.FloatConst
