/-!
# How often each naming rule has been right

A stay's name is shown with "the certainty percentage from our own calculation"
(the user's call). What carries certainty is the rule that named it
(`Seg.placeSource`): a name from inside a building is almost always right. A
venue guessed among its neighbours is right about seven times in ten whichever
rule guessed it, and one key counts them all (`key`): once a stay inside a
footprint the geocode also names is counted as enclosed, the stay's evidence
share no longer orders the rest (an isotonic fit over them has one level).

The number shown is the rule's hit rate on confirmed days by the rule of
succession, `(right + 1) / (graded + 2)`; an ungraded rule reads 0.5.

⚠ `COUNTS` is a measurement: the truth gate recounts it every corpus run
against `tests/golden/name-confidence.jsonl`, and a Rust test holds this table
to that file. A naming change that moves a count needs
`NAME_CONFIDENCE_BLESS=1` and this table updated.
-/

namespace Verified.Geo.NameConfidence

/-- `(source, right, graded)` over the corpus's graded stay rows. -/
def COUNTS : List (String × Nat × Nat) :=
  [("home", 80, 80), ("sleep", 29, 29), ("enclosing", 32, 33), ("work", 24, 24),
   ("habit", 35, 46), ("guess", 11, 16),
   ("lodging", 25, 25), ("station", 33, 34),
   ("openSpace", 3, 3)]

/-- The chance a name from `source` is right: the rule of succession over its
    graded rows. -/
def confidence (source : String) : Float :=
  match COUNTS.find? (·.1 == source) with
  | some (_, r, n) => (r.toFloat + 1) / (n.toFloat + 2)
  | none => 0.5

/-- The rules that guess a venue among its neighbours. -/
def GUESS_RULES : List String := ["nearField", "geocodeVenue", "ranked"]

/-- The rules that name a stay after a venue it is near or an open space it is
in: no bed, so none of them names a night. -/
def NO_BED_RULES : List String := ["habit", "habitHere", "landmark", "openSpace"] ++ GUESS_RULES

/-- What a served name's certainty is counted under: a guessed venue under one
    key, any other rule itself. A street is not a venue claim and carries none.
    `share` is the stay's own evidence, which `shown` reads for a habit. -/
def key (source : String) (_share : Option Float) : Option String :=
  if source == "address" || source == "residential" then none
  else if GUESS_RULES.contains source then some "guess"
  else if source == "habitHere" then some "habit"
  else some source

/-- What a served name shows: a name from his habits its own posterior,
    calibrated held out (`SoftVenue`); any other the hit rate of its key. -/
def shown (k : String) (share : Option Float) : Float :=
  if k == "habit" then share.getD (confidence k) else confidence k

#guard shown "habit" (some 0.8) == 0.8
#guard shown "home" (some 0.8) == confidence "home"
#guard key "ranked" (some 0.05) == some "guess"
#guard key "nearField" (some 0.3) == some "guess"
#guard key "geocodeVenue" none == some "guess"
#guard key "home" (some 0.05) == some "home"
#guard key "habitHere" (some 0.9) == some "habit"
#guard key "address" none == none
#guard key "residential" none == none

#guard confidence "enclosing" == 33 / 35
#guard confidence "guess" == 12 / 18
#guard confidence "unmeasured" == 0.5

end Verified.Geo.NameConfidence
