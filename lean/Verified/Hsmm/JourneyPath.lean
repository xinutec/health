import Verified.Hsmm.Journey

/-!
# The decoded journey's legs

`Journey.best` gives the outer decoder each journey's score; this is the pass
that names its legs. It is written to be reasoned about rather than to be
fast — a few windows a day. A cell holds a choice and the score built from
that choice, so what a decoded journey is follows from the enumeration alone,
whatever the `Float` comparisons answer (`decodeRev_sound`):

* its legs tile the window exactly;
* each is a leg the tables admit where it lies — at least a minute, no longer
  than `maxJ`, a station leg beginning where the fixes reach its station;
* each follows only another leg that `mayFollow` admits — a wait continues
  only into a ride boarding at its station, and no ride runs straight into a
  ride in another kind of vehicle;
* the last is one a journey may end in, never a wait;
* the score it carries is its legs' own, term by term (`scoreRev`).

Not proved: that no other leg path scores higher. `Float` has no order laws
to prove it from; the outer decoder's optimum is proved on exact scores.

The fast table and this pass are two programs for one recurrence. A decoded
journey whose two scores differ is refused (`Expanded.disagree`), and
`tableFaults` holds every cell of a day's table against this pass.
-/

namespace Verified.Hsmm.Journey

open Verified.FloatConst (negInf)

/-- The first of `xs` whose candidate beats `−∞` and every one before it: what
    a left-to-right scan keeping a strict `>` returns. -/
@[specialize] def firstBest {α : Type} (xs : List α) (cand : α → Float) : Option α :=
  (xs.foldl (fun (st : Float × Option α) a =>
    if cand a > st.1 then (cand a, some a) else st) (negInf, none)).2

/-- Whatever the scores, the choice is one of the candidates offered. -/
theorem firstBest_mem {α : Type} {xs : List α} {cand : α → Float} {a : α}
    (h : firstBest xs cand = some a) : a ∈ xs := by
  have key : ∀ (xs : List α) (st : Float × Option α),
      (xs.foldl (fun (st : Float × Option α) a =>
        if cand a > st.1 then (cand a, some a) else st) st).2 = some a →
      st.2 = some a ∨ a ∈ xs := by
    intro xs
    induction xs with
    | nil => intro st h; exact Or.inl h
    | cons x xs ih =>
      intro st h
      rw [List.foldl_cons] at h
      rcases ih _ h with h' | h'
      · by_cases hc : cand x > st.1
        · rw [if_pos hc] at h'
          exact Or.inr (by simp only [Option.some.injEq] at h'; simp [h'])
        · rw [if_neg hc] at h'; exact Or.inl h'
      · exact Or.inr (List.mem_cons_of_mem _ h')
  rcases key xs (negInf, none) h with h' | h'
  · exact absurd h' (by simp)
  · exact h'

/-- Whether leg `l` may come straight after leg `a` ending at minute `e`: the
    pair rule between the legs (`pairOk`: a wait continues only into a ride from
    its station), the rule between their bases (`baseOk`: no ride straight into
    a ride in another kind of vehicle), and the train (`meets`: straight after a
    ride, a ride or a wait begins where it ended and on another train). -/
def mayFollow (tb : Tables) (a l e : Nat) : Bool :=
  tb.pairOk[a * tb.legs.size + l]! &&
    tb.baseOk.getD (tb.baseOf[a]! * tb.nBase + tb.baseOf[l]!) true && tb.meets a l e

/-- Whether a leg `l` of `d` minutes ending at offset `i` of the window from
    `s0` is one the tables admit: at least a minute, no longer than `maxJ`,
    inside the window; a station leg beginning at one of its `reachStarts`. -/
def legOk (tb : Tables) (s0 i l d : Nat) : Bool :=
  d != 0 && decide (d ≤ tb.maxJ) && decide (d ≤ i + 1) &&
    (tb.free l || (tb.reachStarts[l]!).contains (s0 + i + 1 - d))

/-- The lengths a station leg `l` may have ending at offset `i`, by its starts
    ascending: the fast sweep's order. -/
def stationLengths (tb : Tables) (s0 i l : Nat) : List Nat :=
  ((tb.reachStarts[l]!).toList.filter fun s =>
      decide (s0 ≤ s) && decide (s ≤ s0 + i) && decide (s0 + i + 1 - s ≤ tb.maxJ)).map
    fun s => s0 + i + 1 - s

theorem stationLengths_legOk {tb : Tables} {s0 i l d : Nat} (h : d ∈ stationLengths tb s0 i l) :
    legOk tb s0 i l d = true := by
  simp only [stationLengths, List.mem_map, List.mem_filter, Array.mem_toList_iff,
    Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨s, ⟨hs, ⟨h0, h1⟩, h2⟩, rfl⟩ := h
  have hstart : s0 + i + 1 - (s0 + i + 1 - s) = s := by omega
  simp only [legOk, Bool.and_eq_true, bne_iff_ne, ne_eq, decide_eq_true_eq, Bool.or_eq_true,
    hstart, Array.contains_iff_mem]
  exact ⟨⟨⟨by omega, h2⟩, by omega⟩, Or.inr hs⟩

/-- The first of the lengths `d … d + fuel - 1` whose candidate beats `v` and
    every one before it; `best` when none does. `firstBest` over a range,
    without the list. -/
@[specialize] def bestLength (cand : Nat → Float) : Nat → Nat → Float → Option Nat → Option Nat
  | 0, _, _, best => best
  | fuel + 1, d, v, best =>
    let c := cand d
    if c > v then bestLength cand fuel (d + 1) c (some d) else bestLength cand fuel (d + 1) v best

theorem bestLength_range {cand : Nat → Float} {x : Nat} :
    ∀ {fuel d : Nat} {v : Float} {best : Option Nat}, bestLength cand fuel d v best = some x →
      best = some x ∨ (d ≤ x ∧ x < d + fuel)
  | 0, _, _, _, h => Or.inl h
  | fuel + 1, d, v, best, h => by
    simp only [bestLength] at h
    by_cases hc : cand d > v
    · rw [if_pos hc] at h
      rcases bestLength_range h with h' | h'
      · exact Or.inr ⟨by simp only [Option.some.injEq] at h'; omega, by simp only [Option.some.injEq] at h'; omega⟩
      · exact Or.inr ⟨by omega, by omega⟩
    · rw [if_neg hc] at h
      rcases bestLength_range h with h' | h'
      · exact Or.inl h'
      · exact Or.inr ⟨by omega, by omega⟩

/-- The best leg path over `[s0, s0 + i]` ending in a leg: its score, its last
    leg's length, and the leg before that (`none`: the last leg is the first). -/
structure Cell where
  val : Float
  d : Nat
  prev : Option Nat

/-- One offset of the pass: per leg its cell (`none`: no path ends there in
    it), and per leg `l` the best leg to come before `l` beginning at the next
    minute, with the score up to that transition. -/
structure Row where
  cells : Array (Option Cell)
  into : Array (Option (Nat × Float))

/-- The cell of leg `l` at offset `i`. -/
def cellOf (rows : Array Row) (i l : Nat) : Option Cell :=
  ((rows[i]?).bind (·.cells[l]?)).join

/-- The best leg before `l` where `l` begins at offset `k + 1`. -/
def intoOf (rows : Array Row) (k l : Nat) : Option (Nat × Float) :=
  ((rows[k]?).bind (·.into[l]?)).join

/-- What it costs to go on from leg `a`, ending at offset `k` of the window
    from `s0`, into leg `l`: the transition, and what a walk is given back. -/
def stepTo (tb : Tables) (s0 k l a : Nat) (v : Float) : Float :=
  v + tb.trans.get! (((s0 + k + 1) * tb.nBase + tb.baseOf[a]!) * tb.nBase + tb.baseOf[l]!)
    + gapBack tb a l (s0 + k)

/-- The score of the path ending in leg `a` at offset `k` (`c`, its cell)
    continued into leg `l` at the next minute. -/
def stepScore (tb : Tables) (s0 k l a : Nat) (c : Cell) : Float := stepTo tb s0 k l a c.val

/-- A row's legs that a path ends in, with their cells, ascending. -/
def alive (cells : Array (Option Cell)) : List (Nat × Cell) :=
  (List.range cells.size).filterMap fun a => ((cells[a]?).join).map fun c => (a, c)

/-- The best leg to come before `l`, among the other legs a path ends in at
    offset `k` (`live`) that `l` may follow. -/
def intoAt (tb : Tables) (live : List (Nat × Cell)) (s0 k l : Nat) : Option (Nat × Float) :=
  (firstBest (live.filter fun p => p.1 != l && mayFollow tb p.1 l (s0 + k))
    fun p => stepScore tb s0 k l p.1 p.2).map fun p => (p.1, stepScore tb s0 k l p.1 p.2)

/-- The score of a journey from `s0` whose first leg is `l` over `d` minutes. -/
def firstScore (tb : Tables) (s0 l d : Nat) : Float :=
  tb.first[l]! + tb.firstCtx.get! (l * tb.T + s0) + ownScore tb l d (s0 + d - 1)

/-- Leg `l`'s path ending at offset `i` with a last leg of `d` minutes: the
    whole window as the first leg, else after the best leg into it; `none`
    where no leg may come before. -/
def cellFor (tb : Tables) (rows : Array Row) (s0 i l d : Nat) : Option Cell :=
  if d = i + 1 then some ⟨firstScore tb s0 l d, d, none⟩
  else (intoOf rows (i - d) l).map fun p => ⟨p.2 + ownScore tb l d (s0 + i), d, some p.1⟩

/-- That path's score, `−∞` where there is none: what the lengths are
    compared on (`cellFor_val`). -/
def candVal (tb : Tables) (rows : Array Row) (s0 i l d : Nat) : Float :=
  if d = i + 1 then firstScore tb s0 l d
  else match intoOf rows (i - d) l with
    | some p => p.2 + ownScore tb l d (s0 + i)
    | none => negInf

theorem cellFor_val {tb : Tables} {rows : Array Row} {s0 i l d : Nat} {c : Cell}
    (h : cellFor tb rows s0 i l d = some c) : candVal tb rows s0 i l d = c.val := by
  unfold cellFor at h
  unfold candVal
  by_cases hd : d = i + 1
  · simp only [hd, if_true, Option.some.injEq] at h ⊢
    rw [← h]
  · simp only [hd, if_false, Option.map_eq_some_iff] at h ⊢
    obtain ⟨p, hp, rfl⟩ := h
    rw [hp]

/-- The length of leg `l`'s best path ending at offset `i`: the first best of
    the lengths it may have, a free leg's ascending (`1 … min maxJ (i + 1)`), a
    station leg's by its starts (`stationLengths`). -/
def lengthAt (tb : Tables) (rows : Array Row) (s0 i l : Nat) : Option Nat :=
  if tb.free l then
    bestLength (candVal tb rows s0 i l) (min tb.maxJ (i + 1)) 1 negInf none
  else firstBest (stationLengths tb s0 i l) (candVal tb rows s0 i l)

theorem lengthAt_legOk {tb : Tables} {rows : Array Row} {s0 i l d : Nat}
    (h : lengthAt tb rows s0 i l = some d) : legOk tb s0 i l d = true := by
  unfold lengthAt at h
  by_cases he : tb.free l = true
  · simp only [he, if_true] at h
    rcases bestLength_range h with h' | h'
    · exact absurd h' (by simp)
    · simp only [legOk, he, Bool.true_or, Bool.and_true, Bool.and_eq_true, bne_iff_ne, ne_eq,
        decide_eq_true_eq]
      omega
  · simp only [he, if_false, Bool.false_eq_true] at h
    exact stationLengths_legOk (firstBest_mem h)

/-- Offset `i`'s row, from the rows before it. -/
def rowAt (tb : Tables) (rows : Array Row) (s0 i : Nat) : Row :=
  let cells := (Array.range tb.legs.size).map fun l =>
    (lengthAt tb rows s0 i l).bind (cellFor tb rows s0 i l)
  let live := alive cells
  { cells, into := (Array.range tb.legs.size).map fun l => intoAt tb live s0 i l }

/-- The rows of offsets `0 … n - 1` of the window from `s0`. -/
def rowsUpTo (tb : Tables) (s0 : Nat) : Nat → Array Row
  | 0 => #[]
  | n + 1 => (rowsUpTo tb s0 n).push (rowAt tb (rowsUpTo tb s0 n) s0 n)

/-- The legs of the path ending in leg `l` at offset `i`, last first, as
    `(leg, length)`. `fuel` bounds the walk; `i + 1` is enough (`walk_sound`). -/
def walk (rows : Array Row) : Nat → Nat → Nat → List (Nat × Nat)
  | 0, _, _ => []
  | fuel + 1, i, l =>
    match cellOf rows i l with
    | none => []
    | some c => match c.prev with
      | none => [(l, c.d)]
      | some a => (l, c.d) :: walk rows fuel (i - c.d) a

/-- A path, last leg first and ending at offset `i`, in which every leg is
    another than the one before it in time and may follow it. -/
def pairsOk (tb : Tables) (s0 : Nat) : Nat → List (Nat × Nat) → Bool
  | i, (l, dl) :: (a, d) :: rest =>
    a != l && mayFollow tb a l (s0 + (i - dl)) && pairsOk tb s0 (i - dl) ((a, d) :: rest)
  | _, _ => true

/-- A path, last leg first and ending at offset `i`, whose every leg is
    `legOk` where it lies. -/
def legsOk (tb : Tables) (s0 : Nat) : Nat → List (Nat × Nat) → Bool
  | _, [] => true
  | i, (l, d) :: rest => legOk tb s0 i l d && legsOk tb s0 (i - d) rest

/-- What a leg path from `s0`, last leg first and ending at offset `i`, scores
    before the last-leg prior: the first leg its prior and context, every
    later one the transition at its first minute, each its own score. -/
def scoreRev (tb : Tables) (s0 : Nat) : Nat → List (Nat × Nat) → Float
  | _, [] => negInf
  | _, [(l, d)] => firstScore tb s0 l d
  | i, (l, d) :: (a, d') :: rest =>
    stepTo tb s0 (i - d) l a (scoreRev tb s0 (i - d) ((a, d') :: rest)) + ownScore tb l d (s0 + i)

/-- What the pass's rows state about themselves: every cell is a leg the
    tables admit; a first leg spans the window so far; any other follows a leg
    that may precede it and has a cell of its own, its score that cell's plus
    the transition and the leg's own. -/
structure Sound (tb : Tables) (s0 : Nat) (rows : Array Row) : Prop where
  ok : ∀ i l c, cellOf rows i l = some c → legOk tb s0 i l c.d = true
  first : ∀ i l c, cellOf rows i l = some c → c.prev = none →
    c.d = i + 1 ∧ c.val = firstScore tb s0 l c.d
  later : ∀ i l c a, cellOf rows i l = some c → c.prev = some a →
    c.d ≤ i ∧ ∃ x, intoOf rows (i - c.d) l = some (a, x) ∧ c.val = x + ownScore tb l c.d (s0 + i)
  into : ∀ k l a x, intoOf rows k l = some (a, x) →
    a ≠ l ∧ mayFollow tb a l (s0 + k) = true ∧ ∃ c, cellOf rows k a = some c ∧ x = stepScore tb s0 k l a c

theorem rowsUpTo_size (tb : Tables) (s0 : Nat) : ∀ n, (rowsUpTo tb s0 n).size = n
  | 0 => rfl
  | n + 1 => by simp [rowsUpTo, rowsUpTo_size tb s0 n]

theorem cellOf_lt {rows : Array Row} {i l : Nat} {c : Cell} (h : cellOf rows i l = some c) :
    i < rows.size := by
  by_cases hi : i < rows.size
  · exact hi
  · simp [cellOf, Array.getElem?_eq_none (Nat.le_of_not_lt hi)] at h

theorem intoOf_lt {rows : Array Row} {k l : Nat} {p : Nat × Float} (h : intoOf rows k l = some p) :
    k < rows.size := by
  by_cases hk : k < rows.size
  · exact hk
  · simp [intoOf, Array.getElem?_eq_none (Nat.le_of_not_lt hk)] at h

theorem cellOf_push_lt {rows : Array Row} {r : Row} {i l : Nat} (h : i < rows.size) :
    cellOf (rows.push r) i l = cellOf rows i l := by
  simp [cellOf, Array.getElem?_push, Nat.ne_of_lt h]

theorem intoOf_push_lt {rows : Array Row} {r : Row} {k l : Nat} (h : k < rows.size) :
    intoOf (rows.push r) k l = intoOf rows k l := by
  simp [intoOf, Array.getElem?_push, Nat.ne_of_lt h]

theorem cellOf_push_size {rows : Array Row} {r : Row} {l : Nat} :
    cellOf (rows.push r) rows.size l = (r.cells[l]?).join := by
  simp [cellOf]

theorem intoOf_push_size {rows : Array Row} {r : Row} {l : Nat} :
    intoOf (rows.push r) rows.size l = (r.into[l]?).join := by
  simp [intoOf]

/-- A new row's cell is the leg's path at its best length. -/
theorem rowAt_cell {tb : Tables} {rows : Array Row} {s0 i l : Nat} {c : Cell}
    (h : ((rowAt tb rows s0 i).cells[l]?).join = some c) :
    ∃ d, lengthAt tb rows s0 i l = some d ∧ cellFor tb rows s0 i l d = some c := by
  simp only [rowAt, Array.getElem?_map] at h
  by_cases hl : l < tb.legs.size
  · simp only [Array.getElem?_range, hl, if_true, Option.map_some, Option.join_some,
      Option.bind_eq_some_iff] at h
    exact h
  · simp [hl] at h

/-- A new row's best leg into `l` is another leg that may precede `l`, with a
    cell in that row, and the score that cell continues at. -/
theorem rowAt_into {tb : Tables} {rows : Array Row} {s0 i l a : Nat} {x : Float}
    (h : ((rowAt tb rows s0 i).into[l]?).join = some (a, x)) :
    a ≠ l ∧ mayFollow tb a l (s0 + i) = true ∧
    ∃ c, ((rowAt tb rows s0 i).cells[a]?).join = some c ∧ x = stepScore tb s0 i l a c := by
  simp only [rowAt, Array.getElem?_map] at h
  by_cases hl : l < tb.legs.size
  · simp only [Array.getElem?_range, hl, if_true, Option.map_some, Option.join_some, intoAt,
      Option.map_eq_some_iff] at h
    obtain ⟨p, hp, hpx⟩ := h
    have hm := firstBest_mem hp
    simp only [List.mem_filter, alive, List.mem_filterMap, Option.map_eq_some_iff,
      Bool.and_eq_true, bne_iff_ne, ne_eq] at hm
    obtain ⟨⟨a', _, c, hc, rfl⟩, hne, hfollow⟩ := hm
    simp only [Prod.mk.injEq] at hpx
    obtain ⟨rfl, rfl⟩ := hpx
    exact ⟨hne, hfollow, c, by simpa [rowAt] using hc, rfl⟩
  · simp [hl] at h

/-- One more row keeps the rows sound. -/
theorem Sound.push {tb : Tables} {s0 : Nat} {rows : Array Row} (h : Sound tb s0 rows) :
    Sound tb s0 (rows.push (rowAt tb rows s0 rows.size)) := by
  -- A cell of the longer array: an earlier row's, or the new row's.
  have cellCases : ∀ {i l c}, cellOf (rows.push (rowAt tb rows s0 rows.size)) i l = some c →
      (i < rows.size ∧ cellOf rows i l = some c) ∨
      (i = rows.size ∧ ∃ d, lengthAt tb rows s0 rows.size l = some d ∧
        cellFor tb rows s0 rows.size l d = some c) := by
    intro i l c hc
    have hlt := cellOf_lt hc
    rw [Array.size_push] at hlt
    by_cases hi : i < rows.size
    · exact Or.inl ⟨hi, by rw [cellOf_push_lt hi] at hc; exact hc⟩
    · have hi' : i = rows.size := by omega
      subst hi'
      rw [cellOf_push_size] at hc
      exact Or.inr ⟨rfl, rowAt_cell hc⟩
  have intoUp : ∀ {k l p}, intoOf rows k l = some p →
      intoOf (rows.push (rowAt tb rows s0 rows.size)) k l = some p := by
    intro k l p hp
    rw [intoOf_push_lt (intoOf_lt hp)]; exact hp
  have cellUp : ∀ {i l c}, cellOf rows i l = some c →
      cellOf (rows.push (rowAt tb rows s0 rows.size)) i l = some c := by
    intro i l c hc
    rw [cellOf_push_lt (cellOf_lt hc)]; exact hc
  -- What a candidate of the new row is.
  have cand : ∀ {l c}, (∃ d, lengthAt tb rows s0 rows.size l = some d ∧
        cellFor tb rows s0 rows.size l d = some c) →
      legOk tb s0 rows.size l c.d = true ∧
      ((c.d = rows.size + 1 ∧ c.prev = none ∧ c.val = firstScore tb s0 l c.d) ∨
       (c.d ≠ rows.size + 1 ∧ ∃ p, intoOf rows (rows.size - c.d) l = some p ∧
         c.prev = some p.1 ∧ c.val = p.2 + ownScore tb l c.d (s0 + rows.size))) := by
    intro l c ⟨d, hd, hc⟩
    have hok := lengthAt_legOk hd
    unfold cellFor at hc
    by_cases hfirst : d = rows.size + 1
    · simp only [hfirst, if_true, Option.some.injEq] at hc
      subst hc
      exact ⟨by simpa [hfirst] using hok, Or.inl ⟨rfl, rfl, rfl⟩⟩
    · simp only [hfirst, if_false, Option.map_eq_some_iff] at hc
      obtain ⟨p, hp, rfl⟩ := hc
      exact ⟨hok, Or.inr ⟨hfirst, p, hp, rfl, rfl⟩⟩
  refine ⟨?_, ?_, ?_, ?_⟩
  · intro i l c hc
    rcases cellCases hc with ⟨_, hc'⟩ | ⟨rfl, hc'⟩
    · exact h.ok i l c hc'
    · exact (cand hc').1
  · intro i l c hc hprev
    rcases cellCases hc with ⟨_, hc'⟩ | ⟨rfl, hc'⟩
    · exact h.first i l c hc' hprev
    · rcases (cand hc').2 with ⟨hd, _, hv⟩ | ⟨_, p, _, hp, _⟩
      · exact ⟨hd, hv⟩
      · rw [hprev] at hp; exact absurd hp (by simp)
  · intro i l c a hc hprev
    rcases cellCases hc with ⟨_, hc'⟩ | ⟨rfl, hc'⟩
    · obtain ⟨hle, x, hx, hv⟩ := h.later i l c a hc' hprev
      exact ⟨hle, x, intoUp hx, hv⟩
    · have hok := (cand hc').1
      rcases (cand hc').2 with ⟨_, hnone, _⟩ | ⟨hne, p, hp, hsome, hv⟩
      · rw [hprev] at hnone; exact absurd hnone (by simp)
      · have hle : c.d ≤ rows.size := by
          simp only [legOk, Bool.and_eq_true, decide_eq_true_eq] at hok
          omega
        have ha : p.1 = a := by rw [hprev] at hsome; exact (Option.some.inj hsome).symm
        refine ⟨hle, p.2, ?_, hv⟩
        rw [← ha]; exact intoUp hp
  · intro k l a x hx
    have hlt := intoOf_lt hx
    rw [Array.size_push] at hlt
    by_cases hk : k < rows.size
    · rw [intoOf_push_lt hk] at hx
      obtain ⟨hne, hf, c, hc, hv⟩ := h.into k l a x hx
      exact ⟨hne, hf, c, cellUp hc, hv⟩
    · have hk' : k = rows.size := by omega
      subst hk'
      rw [intoOf_push_size] at hx
      obtain ⟨hne, hf, c, hc, hv⟩ := rowAt_into hx
      exact ⟨hne, hf, c, by rw [cellOf_push_size]; exact hc, hv⟩

theorem rowsUpTo_sound (tb : Tables) (s0 : Nat) : ∀ n, Sound tb s0 (rowsUpTo tb s0 n)
  | 0 => by
    refine ⟨?_, ?_, ?_, ?_⟩ <;> intros <;> rename_i h <;>
      first
        | exact absurd (cellOf_lt (by assumption)) (by simp [rowsUpTo])
        | exact absurd (intoOf_lt (by assumption)) (by simp [rowsUpTo])
  | n + 1 => by
    have h := (rowsUpTo_sound tb s0 n).push
    rw [rowsUpTo_size] at h
    exact h

/-- **The walk back from a cell is that cell's path.** Its legs tile the window
    up to the cell exactly, each is `legOk` where it lies and follows only
    another leg it may follow, and their score, summed as `scoreRev` sums it,
    is the cell's. -/
theorem walk_sound {tb : Tables} {s0 : Nat} {rows : Array Row} (h : Sound tb s0 rows) :
    ∀ fuel i l c, i < fuel → cellOf rows i l = some c →
      (∃ rest, walk rows fuel i l = (l, c.d) :: rest) ∧
      ((walk rows fuel i l).map (·.2)).sum = i + 1 ∧
      legsOk tb s0 i (walk rows fuel i l) = true ∧
      pairsOk tb s0 i (walk rows fuel i l) = true ∧
      scoreRev tb s0 i (walk rows fuel i l) = c.val := by
  intro fuel
  induction fuel with
  | zero => intro i l c hi; exact absurd hi (Nat.not_lt_zero i)
  | succ fuel ih =>
    intro i l c hi hc
    have hok := h.ok i l c hc
    cases hprev : c.prev with
    | none =>
      obtain ⟨hd, hv⟩ := h.first i l c hc hprev
      have hw : walk rows (fuel + 1) i l = [(l, c.d)] := by simp only [walk, hc, hprev]
      rw [hw]
      refine ⟨⟨[], rfl⟩, by simp [hd], by simp [legsOk, hok], rfl, ?_⟩
      simp only [scoreRev]; exact hv.symm
    | some a =>
      obtain ⟨hle, x, hx, hv⟩ := h.later i l c a hc hprev
      obtain ⟨hne, hfollow, p, hp, hxv⟩ := h.into (i - c.d) l a x hx
      have hpos : c.d ≠ 0 := by
        simp only [legOk, Bool.and_eq_true, bne_iff_ne, ne_eq] at hok
        exact hok.1.1.1
      obtain ⟨⟨rest, hrest⟩, hsum, hlegs, hpairs, hscore⟩ := ih (i - c.d) a p (by omega) hp
      have hw : walk rows (fuel + 1) i l = (l, c.d) :: walk rows fuel (i - c.d) a := by
        simp only [walk, hc, hprev]
      rw [hw]
      refine ⟨⟨_, rfl⟩, ?_, ?_, ?_, ?_⟩
      · simp only [List.map_cons, List.sum_cons, hsum]; omega
      · simp only [legsOk, hok, hlegs, Bool.and_self]
      · rw [hrest] at hpairs ⊢
        simp only [pairsOk, hfollow, hpairs, Bool.and_true, bne_iff_ne, ne_eq]
        exact hne
      · rw [hrest] at hscore ⊢
        simp only [scoreRev, hscore]
        rw [hv, hxv]; rfl

/-- The leg a journey ending at offset `i` ends in, with its cell: the best,
    with the last-leg prior, among the legs a journey may end in (`mayEnd`). -/
def lastLeg (tb : Tables) (rows : Array Row) (s0 i : Nat) : Option (Nat × Cell) :=
  firstBest ((List.range tb.legs.size).filterMap fun l =>
      if tb.mayEnd.getD l true then (cellOf rows i l).map fun c => (l, c) else none)
    fun p => p.2.val + tb.lastAt p.1 (s0 + i)

/-- The decoded journey over `[s0, e]`: its legs, last first, as `(leg,
    length)`, and its score with the last-leg prior. The last leg is the best
    among those a journey may end in (`mayEnd`); `none` where no leg path
    fits the window. -/
def decodeRev (tb : Tables) (s0 e : Nat) : Option (List (Nat × Nat) × Float) :=
  let i := e - s0
  let rows := rowsUpTo tb s0 (i + 1)
  (lastLeg tb rows s0 i).map fun p => (walk rows (i + 1) i p.1, p.2.val + tb.lastAt p.1 (s0 + i))

/-- **Every decoded journey is a legal leg path, and its score is that path's
    own.** Whatever the scores compared as:

* its legs tile the window exactly;
* each follows only another leg that `mayFollow` admits (a wait is followed
  only by a ride boarding at its station; no ride runs straight into a ride
  in another kind of vehicle);
* each is at least a minute, no longer than `maxJ`, a station leg beginning
  where the fixes reach its station;
* the last is one a journey may end in — never a wait;
* the score is the legs' (`scoreRev`) plus the last-leg prior. -/
theorem decodeRev_sound {tb : Tables} {s0 e : Nat} {path : List (Nat × Nat)} {score : Float}
    (h : decodeRev tb s0 e = some (path, score)) :
    (path.map (·.2)).sum = e - s0 + 1 ∧
    pairsOk tb s0 (e - s0) path = true ∧
    legsOk tb s0 (e - s0) path = true ∧
    ∃ l d rest, path = (l, d) :: rest ∧ tb.mayEnd.getD l true = true ∧
      score = scoreRev tb s0 (e - s0) path + tb.lastAt l (s0 + (e - s0)) := by
  simp only [decodeRev, lastLeg, Option.map_eq_some_iff, Prod.mk.injEq] at h
  obtain ⟨p, hp, rfl, rfl⟩ := h
  have hm := firstBest_mem hp
  simp only [List.mem_filterMap, List.mem_range] at hm
  obtain ⟨l, _, hl⟩ := hm
  by_cases hend : tb.mayEnd.getD l true = true
  · simp only [hend, if_true, Option.map_eq_some_iff] at hl
    obtain ⟨c, hc, rfl⟩ := hl
    obtain ⟨⟨rest, hrest⟩, hsum, hlegs, hpairs, hscore⟩ :=
      walk_sound (rowsUpTo_sound tb s0 (e - s0 + 1)) (e - s0 + 1) (e - s0) l c (Nat.lt_succ_self _) hc
    exact ⟨hsum, hpairs, hlegs, l, c.d, rest, hrest, hend, by rw [hscore]⟩
  · simp [hend] at hl

/-- The decoded journey over `[s0, e]` as its legs, first to last: `(leg,
    length)`. Empty where no leg path fits. -/
def legsPath (tb : Tables) (s0 e : Nat) : Array (Nat × Nat) :=
  match decodeRev tb s0 e with
  | some (rev, _) => rev.reverse.toArray
  | none => #[]

/-- One leg's terms along a given leg path. -/
structure LegScore where
  leg : Nat
  start : Nat
  d : Nat
  /-- The first-leg prior with its context, or the transition from the leg before. -/
  prev : Float
  emit : Float
  entry : Float
  /-- Its two ends (`endsTerm`). -/
  board : Float
  cell : Float
  expectedMin : Float
  /-- The cell's parts: the duration term (the pair's density where the leg
      has a pair, else the slot's generic prior), the segment terms, and the
      calling evidence (`stopTerm`). -/
  cellDur : Float
  cellSeg : Float
  cellStop : Float
  /-- What a leg still under way takes back (`openTerm`). -/
  cellOpen : Float
  deriving Repr

/-- `legCell`'s parts, in its order: duration, segment terms, calling evidence,
    and what a leg still under way takes back. -/
def legCellParts (tb : Tables) (l d e : Nat) : Float × Float × Float × Float :=
  let slot := tb.legSlot[l]!
  let base := tb.legDur.get! ((slot * tb.maxJ + (d - 1)) * tb.T + e)
  let generic := (if tb.openAt e then tb.durOpenF else tb.durBaseF).get! (slot * tb.maxJ + (d - 1))
  let exp := tb.expectedMin.get! (l * tb.T + e)
  let dur := if exp == negInf || tb.openAt e then generic
    else pairLogPdf (Verified.FloatConst.natToFloat d) exp (tb.expectedVar.get! (l * tb.T + e))
  (dur, base - generic, stopTerm tb l d e, openTerm tb l d e)

/-- The legs of a path from `s0`, each with its terms, and the total with the
    last-leg prior: the debugger's view of a journey, decoded or forced. -/
def scoreLegs (tb : Tables) (s0 : Nat) (legs : Array (Nat × Nat)) : Array LegScore × Float := Id.run do
  let B := tb.nBase
  let T := tb.T
  let mut out : Array LegScore := #[]
  let mut total := HALF - HALF
  let mut start := s0
  let mut prevLeg : Option Nat := none
  for (l, d) in legs do
    let e := start + d - 1
    let prev := match prevLeg with
      | none => tb.first[l]! + tb.firstCtx.get! (l * T + s0)
      | some a => if a == l then negInf else
          tb.trans.get! ((start * B + tb.baseOf[a]!) * B + tb.baseOf[l]!) + gapBack tb a l (start - 1)
    let emit := emitOver tb l start e
    let entry := tb.entry.get! (tb.baseOf[l]! * T + start)
    let cell := legCell tb l d e
    let (cellDur, cellSeg, cellStop, cellOpen) := legCellParts tb l d e
    let board := endsTerm tb l d e
    out := out.push { leg := l, start, d, prev, emit, entry, board, cell, expectedMin := tb.expectedMin.get! (l * T + e),
                      cellDur, cellSeg, cellStop, cellOpen }
    total := total + prev + emit + entry + board + cell
    start := e + 1
    prevLeg := some l
  match prevLeg with
  | some l => total := total + tb.lastAt l (start - 1)
  | none => pure ()
  return (out, total)

/-- The maximal runs of one journey state in `path`, as `(first, last)`
    minutes; `isJ` names the journey states. -/
def journeyRuns (path : Array Nat) (isJ : Nat → Bool) : Array (Nat × Nat) := Id.run do
  let mut out := #[]
  let mut start : Option Nat := none
  for i in [0:path.size] do
    if let some s := start then
      if path[i]! != path[s]! then
        out := out.push (s, i - 1)
        start := none
    if start.isNone && isJ path[i]! then start := some i
  if let some s := start then out := out.push (s, path.size - 1)
  return out

/-- The outer path with its journeys given their legs. -/
structure Expanded where
  /-- The outer path, every journey minute its leg's outer state. -/
  path : Array Nat
  /-- The leg each journey minute came from; `none` outside a journey. -/
  legAt : Array (Option Nat)
  /-- The journeys no leg path fits, as `(first, last)` minutes. -/
  pathless : Array (Nat × Nat) := #[]
  /-- The journeys whose score in the fast table (`Tables.cell`, what the
      outer decoder chose them on) is not their legs': `(first, last, table,
      legs)`. -/
  disagree : Array (Nat × Nat × Float × Float) := #[]

/-- Every journey of the outer path decoded into its legs
    (`decodeRev_sound`: they tile its minutes), and its score held against
    the fast table's where the tables carry one. -/
def expand (tb : Tables) (path : Array Nat) (isJ : Nat → Bool := (· == tb.journey)) : Expanded := Id.run do
  let mut out : Expanded := { path, legAt := Array.replicate path.size none }
  for (i, j) in journeyRuns path isJ do
    match decodeRev tb i j with
    | none => out := { out with pathless := out.pathless.push (i, j) }
    | some (rev, score) =>
      if tb.cell.size != 0 then
        let table := tb.cell.get! ((j - i) * tb.T + j)
        if table != score then out := { out with disagree := out.disagree.push (i, j, table, score) }
      let mut k := i
      for (l, d) in rev.reverse do
        for _ in [0:d] do
          out := { out with path := out.path.set! k tb.legs[l]!, legAt := out.legAt.set! k (some l) }
          k := k + 1
  return out

/-- Every cell of the fast table (`Tables.cell`) held against this pass: the
    journeys whose two scores differ, as `(first, last, table, legs)`. A pass
    per start minute; the debugger's. -/
def tableFaults (tb : Tables) : Array (Nat × Nat × Float × Float) := Id.run do
  let mut out := #[]
  for s0 in [0:tb.T] do
    let w := min tb.maxJ (tb.T - s0)
    let rows := rowsUpTo tb s0 w
    for i in [0:w] do
      let legs := ((lastLeg tb rows s0 i).map fun p => p.2.val + tb.lastAt p.1 (s0 + i)).getD negInf
      let table := tb.cell.get! (i * tb.T + (s0 + i))
      if table != legs then out := out.push (s0, s0 + i, table, legs)
  return out

-- One leg state, three minutes, emissions 1 a minute, a flat cell of 0: the
-- journey of three minutes scores first + 3 + last, and its legs are the leg.
private def one : Tables :=
  { T := 3, maxJ := 3, journey := 9, legs := #[4], baseOf := #[0], nBase := 1, stationLeg := #[false]
    legSlot := #[0], nSlots := 1
    emitPre := FloatArray.mk #[0, 1, 2, 3]
    entry := FloatArray.mk #[0, 0, 0]
    legDur := Verified.FloatConst.floats 9 0
    trans := Verified.FloatConst.floats 3 negInf
    first := #[-1], last := #[-2], firstCtx := FloatArray.mk #[0, 0, 0]
    reachStarts := #[#[]], reachMask := Array.replicate 3 true
    expectedMin := Verified.FloatConst.floats 3 negInf
    expectedVar := Verified.FloatConst.floats 3 1
    durBaseF := Verified.FloatConst.floats 3 0
    pairOk := #[true] }
#guard (best one).get! (2 * 3 + 2) == 0
#guard legsPath one 0 2 == #[(0, 3)]
#guard (expand one #[9, 9, 9]).legAt == #[some 0, some 0, some 0]
#guard (expand one #[4, 9, 9] (· == 9)).legAt == #[none, some 0, some 0]
#guard (expand one #[9, 9, 9]).path == #[4, 4, 4]
#guard journeyRuns #[9, 9, 4, 9, 8, 8] (fun s => s == 9 || s == 8) == #[(0, 1), (3, 3), (4, 5)]
-- A paired leg on the same base, reachable only at minute 1: a journey over
-- all three minutes cannot use it; over minutes 1–2 it can, and its cell is
-- the pair's density at its expected time in place of the generic prior (−5).
private def paired : Tables :=
  { one with
    legs := #[4, 4]
    baseOf := #[0, 0]
    legSlot := #[0, 0]
    first := #[-1, -1]
    last := #[-2, -2]
    firstCtx := Verified.FloatConst.floats 6 0
    stationLeg := #[false, true]
    reachStarts := #[#[], #[1]]
    reachMask := #[true, true, true, false, true, false]
    expectedMin := FloatArray.mk #[negInf, negInf, negInf, negInf, negInf, 2]
    expectedVar := Verified.FloatConst.floats 6 1
    durBaseF := FloatArray.mk #[-5, -5, -5]
    pairOk := Array.replicate 4 true }
#guard legsPath paired 0 2 == #[(0, 3)]
#guard legsPath paired 1 2 == #[(1, 2)]
-- The two programs agree on every journey's score.
#guard (tableFaults { paired with cell := best paired }).isEmpty
#guard Float.abs ((best paired).get! (1 * 3 + 2) - (-1 + 2 - 2 + 5 + pairLogPdf 2 2 1)) < 1e-9
-- Straight after a ride on line 2 that ended at station 3: line 1 from there, across
-- the platform, but neither line 2, nor line 1 from station 4, nor a train of no
-- known line. After one whose end no fix shows, the same: at 4 line 1 stands alone.
private def changing : Tables :=
  { one with endKeys := #[(0, 0), (3, 2), (0, 2)], lines := 2, across := #[0, 0, 0, 0, 3, 3, 1, 0], boardOf := #[3, 3, 4, 0], lineOf := #[1, 2, 1, 0] }
#guard (List.range 4).map (changing.opens 1 ·) == [true, false, false, false]
#guard (List.range 4).map (changing.opens 2 ·) == [true, false, false, false]
#guard (List.range 4).all (changing.opens 0 ·)
-- A change across the platform wants a step or two dozen, one on foot two hundred, one
-- to a far platform five hundred. A minute nobody counted may hold the missing ones.
private def stepped (ns : Array Float) (uncounted : Float := 0) : Tables :=
  { one with steps := ⟨ns⟩, uncounted := ⟨#[0, 0, uncounted, uncounted]⟩ }
#guard (stepped #[0, 10, 10, 10]).changing ACROSS 0 2 > -1 && (stepped #[0, 10, 10, 10]).changing ACROSS 1 3 == ACROSS.least
#guard (stepped #[0, 10, 10, 10]).changing ON_FOOT 0 3 == ON_FOOT.least && one.changing ON_FOOT 0 3 == 0
#guard (stepped #[0, 90, 190, 190]).changing ON_FOOT 0 3 > -0.1 && (stepped #[0, 90, 190, 190]).changing ON_FOOT_FAR 0 3 == ON_FOOT_FAR.least
#guard (stepped #[0, 90, 550, 550]).changing ON_FOOT 0 3 == ON_FOOT.most && (stepped #[0, 90, 550, 550]).changing ON_FOOT_FAR 0 3 > -0.1
#guard (stepped #[0, 90, 90, 90] 1).changing ON_FOOT_FAR 0 3 == 0 && (stepped #[0, 90, 600, 600] 1).changing ON_FOOT 0 3 == ON_FOOT.most
-- One in seventy steps is the same line's, one in five hundred the far line's alone.
private def timed (ns : Array Float) (to : Leads) : Float :=
  { stepped ns with changeDur := Verified.FloatConst.floats 9 0 }.change to 1 0 3
#guard timed #[0, 70, 70, 70] .either > timed #[0, 70, 70, 70] .another && timed #[0, 70, 70, 70] .far == ON_FOOT_FAR.least
#guard timed #[0, 90, 550, 550] .far > -0.1 && timed #[0, 90, 550, 550] .either < -5
-- A leap in the last minute, to the station he changes at: given back to a walk that goes on
-- into it, and to none that begins with it or ends before.
#guard [(2, 2), (3, 2), (1, 2), (2, 1)].map (fun (d, e) => { one with lagged := #[⟨#[0, 0, 0, 5]⟩] }.seenLate 0 d e) == [5, 5, 0, 0]
-- A change from the far line follows that one, any other the rest.
private def leaving : Tables :=
  { one with endKeys := #[(0, 0), (3, 2), (3, 1)], boardOf := #[3, 3, 4], walk := #[.at, .at, .at], changeFrom := #[2, 5, 5] }
#guard (List.range 3).map (leaving.opens 1 ·) == [true, false, false] && (List.range 3).map (leaving.opens 2 ·) == [false, true, false]
-- A walk with a fix that leaves the station a ride ended at pays to lead to a known
-- line's train again, one that begins the journey does not.
private def again : Tables :=
  { one with endKeys := #[(0, 0), (3, 2), (0, 2)], walk := #[.lit, .left, .none, .none], lineOf := #[0, 0, 1, 0]
             leadBack := Verified.FloatConst.floats 9 0 }
#guard (List.range 3).map (again.opens · 0) == [true, false, true] && (List.range 3).map (again.opens · 1) == [false, true, false]
#guard [(0, 2), (1, 2), (0, 3), (1, 3)].map (fun (a, l) => gapBack again a l 0) == [0, AGAIN, 0, 0]
-- None leaves a station no fix shows: there he only changed trains.
#guard !{ again with endDark := #[false, true, false] }.opens 1 1
-- A walk's two legs: one holds a fix, the other none.
private def onFootTwice : Tables := { one with walk := #[.lit, .dark], nextLit := #[1, 1, 3] }
#guard isWalk onFootTwice 0 0 1 && !isWalk onFootTwice 1 0 1
#guard !isWalk onFootTwice 0 2 2 && isWalk onFootTwice 1 2 2


end Verified.Hsmm.Journey

/-- info: 'Verified.Hsmm.Journey.decodeRev_sound' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in #print axioms Verified.Hsmm.Journey.decodeRev_sound
