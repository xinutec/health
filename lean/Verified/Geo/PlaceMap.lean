import Verified.Hsmm.Duration
import Verified.Hsmm.FloatScore
import Verified.FloatConst
/-!
# Which of his stays are at one place

A place has a middle and a spread of its own, small for a café and large for a hospital, and he
goes back to it the likelier the more often he has been there. Stays are drawn together while
one place makes them likelier than two, the pair that gains the most first.

There is no radius: one of 150 m drew a shopping street into a single place, and the shops in it
lost their names. Two shops 30 m apart are two places once each has been seen at its own spot.

The search is free to choose badly and still loses no stay: what it finds is a list of joins, and
`drawn_perm` holds for any. UNPROVEN: that the numbers are his; the `#guard`s pin them.
-/

namespace Verified.Geo.PlaceMap

open Verified.Hsmm.FloatScore (haversineMeters)
open Verified.Hsmm.Duration (logGamma)
open Verified.FloatConst (natToFloat negInf)

/-! ## How likely some stays are one place -/

/-- How a place's spread is spread: the inverse gamma of its variance (m² per axis), and the log
    of how many new places he may begin in a square metre. Fitted by likelihood on 614 stays of
    nine months: of the 158 whose place he named, no two names share a place. -/
def SPREAD_SHAPE : Float := 0.5
def SPREAD_SCALE : Float := 3
def NEW_PLACE : Float := -12

/-- Some stays taken as one place: how many, their middle, and the sum of their squared
    distances from it (m²). -/
structure Group where
  n : Float
  lat : Float
  lon : Float
  ss : Float
  deriving Inhabited

private def ONE : Float := 1
private def TWO : Float := 2

/-- The log likelihood of a group: how often he goes where he has been, and its stays about a
    middle anywhere with a spread of its own, both integrated out. -/
def Group.own (g : Group) : Float :=
  let k := g.n - ONE
  logGamma g.n - Float.log g.n - k * Float.log (TWO * Verified.FloatConst.pi)
    + SPREAD_SHAPE * Float.log SPREAD_SCALE - logGamma SPREAD_SHAPE + logGamma (SPREAD_SHAPE + k)
    - (SPREAD_SHAPE + k) * Float.log (SPREAD_SCALE + g.ss / TWO)

def Group.join (a b : Group) : Group :=
  let n := a.n + b.n
  let d := haversineMeters a.lat a.lon b.lat b.lon
  { n, lat := (a.lat * a.n + b.lat * b.n) / n, lon := (a.lon * a.n + b.lon * b.n) / n
    ss := a.ss + b.ss + d * d * a.n * b.n / n }

/-- How much likelier two groups are as one place than as two. -/
def gain (a b : Group) : Float := (a.join b).own - a.own - b.own - NEW_PLACE

/-! ## The search -/

/-- The best partner of group `i`: what joining it gains, and its index. -/
private def partner (gs : Array (Option Group)) (i : Nat) : Float × Nat :=
  match gs.getD i none with
  | none => (negInf, i)
  | some g => gs.zipIdx.foldl (fun best (h, j) => match h with
      | some h => if j == i then best else let x := gain g h; if x > best.1 then (x, j) else best
      | none => best) (negInf, i)

/-- The joins that make the whole likelier, the best first: `(i, j)` takes group `j` into `i`. -/
def joins (gs : Array Group) : Array (Nat × Nat) := Id.run do
  let mut gs : Array (Option Group) := gs.map some
  let mut best := (Array.range gs.size).map (partner gs)
  let mut out := #[]
  for _ in [0:gs.size] do
    let (x, i) := best.zipIdx.foldl (fun (m : Float × Nat) (b, k) => if b.1 > m.1 then (b.1, k) else m) (0, gs.size)
    if x ≤ 0 then break
    let j := (best.getD i (negInf, i)).2
    match gs.getD i none, gs.getD j none with
    | some a, some b =>
      let g := a.join b
      gs := (gs.set! i (some g)).set! j none
      out := out.push (i, j)
      for k in [0:gs.size] do
        let was := best.getD k (negInf, k)
        if k == i || k == j || was.2 == i || was.2 == j then best := best.set! k (partner gs k)
        else match gs.getD k none with
          | some h => let y := gain h g; if y > was.1 then best := best.set! k (y, i)
          | none => pure ()
    | _, _ => break
  return out

/-! ## What is drawn -/

variable {α : Type}

/-- The stays at each place after some joins. A join of a place with itself or with none is
    nothing. -/
def takeIn (at_ : Array (List α)) (ij : Nat × Nat) : Array (List α) :=
  if h : ij.1 < at_.size ∧ ij.2 < at_.size ∧ ij.1 ≠ ij.2 then
    (at_.set ij.1 (at_[ij.1]'h.1 ++ at_[ij.2]'h.2.1) h.1).set ij.2 [] (by simpa using h.2.1)
  else at_

def drawn (stays : List α) (js : List (Nat × Nat)) : List (List α) :=
  (js.foldl takeIn (stays.map fun s => [s]).toArray).toList.filter (!·.isEmpty)

private theorem swap_front (a b c : List α) : (a ++ (b ++ c)).Perm (b ++ (a ++ c)) := by
  rw [← List.append_assoc, ← List.append_assoc]
  exact List.Perm.append_right _ List.perm_append_comm

private theorem taken_out : ∀ (l : List (List α)) (j : Nat) (h : j < l.length),
    (l[j] ++ (l.set j []).flatten).Perm l.flatten
  | b :: l, 0, _ => by simp
  | b :: l, j + 1, h => by
    have h' : j < l.length := by simpa using h
    simp only [List.getElem_cons_succ, List.set_cons_succ, List.flatten_cons]
    exact (swap_front _ _ _).trans (List.Perm.append_left b (taken_out l j h'))

private theorem put_in (a : List α) : ∀ (l : List (List α)) (i : Nat) (h : i < l.length),
    (l.set i (l[i] ++ a)).flatten.Perm (a ++ l.flatten)
  | b :: l, 0, _ => by
    simp only [List.getElem_cons_zero, List.set_cons_zero, List.flatten_cons, List.append_assoc]
    exact swap_front _ _ _
  | b :: l, i + 1, h => by
    have h' : i < l.length := by simpa using h
    simp only [List.getElem_cons_succ, List.set_cons_succ, List.flatten_cons]
    exact (List.Perm.append_left b (put_in a l i h')).trans (swap_front _ _ _)

/-- One list taking in another, which is left empty, keeps what they hold. -/
private theorem flatten_take_in : ∀ (l : List (List α)) (i j : Nat) (hi : i < l.length)
    (hj : j < l.length), i ≠ j → ((l.set i (l[i] ++ l[j])).set j []).flatten.Perm l.flatten
  | a :: l, 0, j + 1, _, hj, _ => by
    have hj' : j < l.length := by simpa using hj
    simp only [List.getElem_cons_zero, List.getElem_cons_succ, List.set_cons_zero, List.set_cons_succ,
      List.flatten_cons, List.append_assoc]
    exact List.Perm.append_left a (taken_out l j hj')
  | a :: l, i + 1, 0, hi, _, _ => by
    have hi' : i < l.length := by simpa using hi
    simp only [List.getElem_cons_zero, List.getElem_cons_succ, List.set_cons_zero, List.set_cons_succ,
      List.flatten_cons, List.nil_append]
    exact put_in a l i hi'
  | a :: l, i + 1, j + 1, hi, hj, hij => by
    have hi' : i < l.length := by simpa using hi
    have hj' : j < l.length := by simpa using hj
    simp only [List.getElem_cons_succ, List.set_cons_succ, List.flatten_cons]
    exact List.Perm.append_left a (flatten_take_in l i j hi' hj' (by omega))

private theorem takeIn_perm (at_ : Array (List α)) (ij : Nat × Nat) :
    (takeIn at_ ij).toList.flatten.Perm at_.toList.flatten := by
  unfold takeIn
  split
  · rename_i h
    simpa using flatten_take_in at_.toList ij.1 ij.2 (by simpa using h.1) (by simpa using h.2.1) h.2.2
  · exact List.Perm.refl _

private theorem flatten_filter : ∀ l : List (List α), (l.filter (!·.isEmpty)).flatten = l.flatten
  | [] => rfl
  | [] :: l => by simpa using flatten_filter l
  | (a :: as) :: l => by simp [flatten_filter l]

/-- Whatever is joined, each stay is at one place: none is lost and none is counted twice. -/
theorem drawn_perm (stays : List α) (js : List (Nat × Nat)) : (drawn stays js).flatten.Perm stays := by
  unfold drawn
  rw [flatten_filter]
  suffices h : ∀ (js : List (Nat × Nat)) (at_ : Array (List α)),
      (js.foldl takeIn at_).toList.flatten.Perm at_.toList.flatten by
    refine (h js _).trans ?_
    have : (stays.map fun s => [s]).flatten = stays := by
      induction stays with
      | nil => rfl
      | cons s l ih => simpa using ih
    simp [this]
  intro js
  induction js with
  | nil => intro at_; exact List.Perm.refl _
  | cons ij js ih => intro at_; exact (ih (takeIn at_ ij)).trans (takeIn_perm at_ ij)

/-- No place is without a stay. -/
theorem drawn_ne_nil (stays : List α) (js : List (Nat × Nat)) : ∀ p ∈ drawn stays js, p ≠ [] := by
  intro p hp h
  subst h
  simp [drawn] at hp

/-- His stays, each list those at one place; `at_` is where a stay was. -/
def places (at_ : α → Float × Float) (stays : List α) : List (List α) :=
  let alone := stays.map fun s => let (lat, lon) := at_ s; ({ n := 1, lat, lon, ss := 0 } : Group)
  drawn stays (joins alone.toArray).toList

/-! ## Guards -/

private def LAT : Float := 51.5
/-- `m` metres north of the anchor. -/
private def north (m : Float) : Float × Float := (LAT + m / 111194.9, 0)
private def sizes (ms : List Float) : List Nat := (places north ms).map (·.length)

-- Two stays alone: one place up to 40 m apart, two from 50 m on.
#guard sizes [0, 40] == [2]
#guard sizes [0, 50] == [1, 1]
-- Two shops 32 m apart, three times each: two places. Once each, nothing tells them apart.
#guard sizes [0, 32, 2, 30, 1, 33] == [3, 3]
#guard sizes [0, 32] == [2]
-- A place whose stays lie about it: a hospital's wings.
#guard sizes [0, 14, 25, 9, 31, 20, 4] == [7]
-- No chain: shops along a street, each within reach of the next.
#guard sizes [0, 1, 60, 61, 120, 121, 180, 181] == [2, 2, 2, 2]
#guard sizes [] == [] && sizes [5] == [1]
-- Which order they come in does not matter.
#guard sizes [33, 0, 1, 30, 32, 2] == [3, 3]

end Verified.Geo.PlaceMap
