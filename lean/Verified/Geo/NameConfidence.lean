import Verified.PlaceSource
/-!
# How often each naming rule has been right

A stay's name is shown with "the certainty percentage from our own calculation"
(the user's call). What carries certainty is the rule that named it
(`Seg.placeSource`): a name from inside a building is almost always right. The
number shown is the rule's hit rate on confirmed days by the rule of succession,
`(right + 1) / (graded + 2)`; an ungraded rule reads 0.5. A venue by his habits
shows its own probability instead.

⚠ `COUNTS` is a measurement: the truth gate recounts it every corpus run
against `tests/golden/name-confidence.jsonl`, and a Rust test holds this table
to that file. A naming change that moves a count needs
`NAME_CONFIDENCE_BLESS=1` and this table updated.
-/

namespace Verified.Geo.NameConfidence

/-- `(source, right, graded)` over the corpus's graded stay rows. -/
def COUNTS : List (String × Nat × Nat) :=
  [("home", 80, 80), ("sleep", 30, 30), ("enclosing", 32, 33), ("work", 24, 24),
   ("habit", 39, 44), ("lodging", 26, 26), ("station", 32, 33), ("openSpace", 7, 7)]

/-- The chance a name from `source` is right: the rule of succession over its
    graded rows. -/
def confidence (source : String) : Float :=
  match COUNTS.find? (·.1 == source) with
  | some (_, r, n) => (r.toFloat + 1) / (n.toFloat + 2)
  | none => 0.5

/-- The rules that name a stay after a venue it is near or an open space it is
in: no bed, so none of them names a night. -/
def NO_BED_RULES : List String := ["habit", "habitHere", "openSpace"]

/-- What a served name's certainty is counted under: the rule that named it. A
    street is not a venue claim and carries none. -/
def key (source : String) : Option String :=
  if Verified.STREET_RULES.contains source then none
  else if source == "habitHere" then some "habit"
  else some source

/-- What a served name shows: a name from his habits its own posterior,
    calibrated held out (`SoftVenue`); any other the hit rate of its key. -/
def shown (k : String) (share : Option Float) : Float :=
  if k == "habit" then share.getD (confidence k) else confidence k

#guard shown "habit" (some 0.8) == 0.8
#guard shown "home" (some 0.8) == confidence "home"
#guard key "home" == some "home"
#guard key "habitHere" == some "habit"
#guard key "address" == none
#guard key "residential" == none

#guard confidence "enclosing" == 33 / 35
#guard confidence "unmeasured" == 0.5

end Verified.Geo.NameConfidence
