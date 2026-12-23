import Verified.Geo.Metric
/-!
# `Retrace` — a path that never runs back over itself

A train between two stations does not turn round. A noisy fix some way behind
the last one still has a matched path run back to it and out again, so the line
covers the same rails three times. `unwind` takes the out-and-back out, as a
thread is pulled tight: a move that runs back over the edge before it shortens
the path instead of lengthening it.

`unwind_forward`: no move of the result runs back over the one before it.
`unwind_mem`: every point of the result is a point of the path.
-/

namespace Verified.Geo

/-- Does the move `p → q` run back over the edge `r → p` before it? Either `q`
lies on that edge or the edge's start lies on the move, to the half metre within
which the matcher holds two points to be one (`qNear`). -/
def retraces (r p q : QPt) : Bool :=
  qChordDist q r p < 500000 || qChordDist r p q < 500000

/-- Move on to `q`, the path newest first: while the move runs back over the
last edge, that edge comes off. -/
def windOn : List QPt → QPt → List QPt
  | [], q => [q]
  | [p], q => if qNear p q then [p] else [q, p]
  | p :: r :: rest, q =>
    if retraces r p q then windOn (r :: rest) q else q :: p :: r :: rest

/-- The path with every out-and-back taken out. -/
def unwind (path : List QPt) : List QPt := (path.foldl windOn []).reverse

/-- No move runs back over the one before it; the path newest first. -/
def Forward : List QPt → Prop
  | q :: p :: r :: rest => retraces r p q = false ∧ Forward (p :: r :: rest)
  | _ => True

theorem Forward.tail {p : QPt} {st : List QPt} (h : Forward (p :: st)) : Forward st := by
  match st, h with
  | [], _ => trivial
  | [_], _ => trivial
  | _ :: _ :: _, h => exact h.2

theorem windOn_forward (st : List QPt) (q : QPt) (h : Forward st) : Forward (windOn st q) := by
  fun_induction windOn st q with
  | case1 => trivial
  | case2 => trivial
  | case3 => trivial
  | case4 _ _ _ _ _ ih => exact ih h.tail
  | case5 _ _ _ _ hr => exact ⟨by simpa using hr, h⟩

theorem windOn_mem (st : List QPt) (q x : QPt) (h : x ∈ windOn st q) : x = q ∨ x ∈ st := by
  fun_induction windOn st q with
  | case1 => simpa using h
  | case2 => exact .inr h
  | case3 => simpa using h
  | case4 _ _ _ _ _ ih =>
    rcases ih h with h | h
    · exact .inl h
    · exact .inr (List.mem_cons_of_mem _ h)
  | case5 => simpa using h

private theorem foldl_windOn_forward (path st : List QPt) (h : Forward st) :
    Forward (path.foldl windOn st) := by
  induction path generalizing st with
  | nil => exact h
  | cons q path ih => exact ih _ (windOn_forward st q h)

private theorem foldl_windOn_mem (path st : List QPt) (x : QPt)
    (h : x ∈ path.foldl windOn st) : x ∈ path ∨ x ∈ st := by
  induction path generalizing st with
  | nil => exact .inr h
  | cons q path ih =>
    rcases ih _ h with h | h
    · exact .inl (List.mem_cons_of_mem _ h)
    · rcases windOn_mem st q x h with h | h
      · exact .inl (h ▸ List.mem_cons_self)
      · exact .inr h

/-- No move of an unwound path runs back over the one before it. -/
theorem unwind_forward (path : List QPt) : Forward (unwind path).reverse := by
  rw [unwind, List.reverse_reverse]
  exact foldl_windOn_forward path [] trivial

/-- An unwound path invents no point. -/
theorem unwind_mem (path : List QPt) (x : QPt) (h : x ∈ unwind path) : x ∈ path := by
  rw [unwind, List.mem_reverse] at h
  rcases foldl_windOn_mem path [] x h with h | h
  · exact h
  · cases h

/-! ## Specs -/

/-- A point `n` metres or so up a north–south line, `e` to its east. -/
private def up (n : Int) (e : Int := 0) : QPt := { la := 515000000 + n * 90, lo := -1000000 + e * 144, ts := 0 }
private def at' (l : List QPt) : List (Int × Int) := l.map fun p => (p.la, p.lo)

-- Forward only: nothing to take out.
#guard at' (unwind [up 0, up 100, up 200]) == at' [up 0, up 100, up 200]
-- Out to 250 m, back to 120 m (over the vertex at 200) and on: the line once.
#guard at' (unwind [up 0, up 100, up 200, up 250, up 200, up 120, up 200, up 300])
  == at' [up 0, up 100, up 120, up 200, up 300]
-- The same between two vertices, where no vertex is passed twice.
#guard at' (unwind [up 0, up 160, up 140, up 400]) == at' [up 0, up 140, up 400]
-- Back past the start and on: the line starts where the ride did.
#guard at' (unwind [up 50, up 0, up 100]) == at' [up 50, up 100]
-- Out along a branch and back to the junction: the branch comes off.
#guard at' (unwind [up 0, up 100, up 150 60, up 100, up 200]) == at' [up 0, up 100, up 200]
-- A bend is not a turn back.
#guard at' (unwind [up 0, up 100, up 100 100]) == at' [up 0, up 100, up 100 100]

end Verified.Geo
