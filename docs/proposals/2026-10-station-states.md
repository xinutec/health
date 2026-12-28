---
created: 2026-10-10
status: SHIPPED at the flip (2026-10-22) — the decoder heads the served fold on every decoded day, with the journey state on the shipped record; on every station of the map since `CLASSIFIER_VERSION` 21
references:
  - decoder-roadmap.md
  - 2026-10-shared-levels.md
  - 2026-07-continuity-c4.md
  - ../design/probabilistic-principles.md
---

# Stations as decoder states

The decoder roadmap's step 2: the platform wait, the board station and the
line are one state, not three fixes. Built inside the journey state
(`2026-10-shared-levels.md`, "The journey state"), behind the record's
`segEmission.journey` key, and served since the flip of 2026-10-22: the
decoder's segments head the fold on every day with a stored decode, Lean runs
the naming tail over them, and a day without one (today; a day the re-decode
has not reached) is still the cascade's (`fold_payload.rs`,
`DayEntry.decoderHead`). The history of how it got here is in git and the
task; this file is the design as built, the rule it is judged by, the numbers,
and what is open.

## The design as built

Inside a journey (an outer `.unknown` state whose cell is an inner sweep over
legs sharing the base states' emissions, `Verified/Hsmm/Journey.lean`):

- **S2, a ride that knows where it boarded.** A `train L@σ` leg per named line
  L and station σ he came near (`JourneyStations`), on the graph with every
  station of the map. A station is a place, every node of the track that bears its
  name there and every point of the map that does (where a line's trains stand, the
  station's own): the nodes alone lie 100 to 160 m off at the largest stations. A
  line has its own node on its own track, and of two names for one stop of it
  (Liverpool Street, London Liverpool Street) its own. Its duration is the pair's
  ride time instead of the train's prior (`StationChain.rideLaw`): the along-line
  path, or the way from stop to stop where the track has a gap, the served calls
  between, one law for the deep lines and one for the others; one ride in ten is held
  up on the way, none is hurried (`pairLogPdf`). Without a path nothing was held to a
  time, and a Circle line train made half its round in seven minutes. A named ride
  that begins or ends at no station pays 6 nats: with every station on the map, a
  ride from nowhere is a wrong reading more often than a lost fix. It begins at none
  only where no station of its line is near, and one that ends where it began is none:
  a long stay beside the rails read as a train, standing. So a named ride touches a
  station of its line at one end at least, the map having them all. Nor does a train
  turn back: each minute that shows him farther along than the ride's end is a stray
  fix (`beyond`).
- **A train from one minute to the next** (`trainPairs`, the known lines): it stands or
  crawls four times in ten after a minute it did, once in nine after one it ran, else
  it runs at 57 ± 23 km/h. One normal beside a dead stop charged a train held at a
  station for each of its minutes anew.
- **Near** is 400 m of a fix, and in the dark as much further as the steps since
  the last fix, or to the next, carry him: 0.60 ± 0.13 m a step as the crow
  flies, 0.82 m at most in 95 of 100 (over 5,000 stretches of 3 to 15 minutes on
  foot). Of several stations of a line the one that suits the steps best is the
  ride's end (`offBy`).
- **Where he walked to the platform from** (`cameTo`). The last fix before a ride or a
  wait lies 35 m from its station, seven in a hundred anywhere within reach, however
  coarse the phone calls it. The walk pays for it, once: a ride after its wait, or
  after another ride, begins at a station already given. Out of reach of his last fix
  no walk ends.
- **A ride must make its way** (`rideWay`): from the board station to its first
  fix, and from its last fix to the alight, in no less than the lines' trains
  need (90 km/h, 1.1 m/s²). It costs nothing until a train would have to beat
  itself: of 246 such ways 95 in 100 are under 80 km/h. A fix held underground
  counts from when it was new; one still at the board station says nothing.
- **S1, the platform wait.** A leg per station and line: a wait at σ for L is
  followed by L boarding at σ and by nothing else, and never ends a journey; a
  train of no known line is waited for where no known one calls. It may begin in
  the dark before the fix that shows him there. Its duration is
  `durationFits.wait`, by `fit_emissions` on the narrated waits before a ride on a
  named line (28, mean 4.3 minutes), the shortest as its floor; its minutes are its
  own too ("A platform wait's own minutes" below). A decoded wait leaves the
  assembler with its station (`boardStation`) and the fold serves it as a stay there.
- **A change of trains** (`Tables.opens`). Straight after a ride comes only a train
  across the platform, or a wait for one: the map puts the two trains within 20 m
  (`across`), on a line the first cannot go on as. That one is the first train,
  standing at the platform; to any other platform he walks. A change takes steps
  (`Change`): across the platform a couple of dozen, on foot 210 to another line and
  160 to another train of the same one, worth 29 nats on 116 changes, held out by
  day. The latter only where such a train can stand waiting, where some of the line
  end or have a second platform a direction (`Served.changesWithin`): elsewhere a
  short stop with a few steps aboard read as a change. Without steps to take, a
  train that stands four minutes at a station read as a change there. To or from the
  Elizabeth line, whose platforms lie far from the others', it is five hundred: a
  leg of its own (`Way`), worth 46 nats more, and what tells that line from another
  between two stations both serve. Lines on one track read alike to the last nat,
  and the first known one is taken.
- **A change no fix shows** (`DarkChange`). Underground the phone may stay silent from
  the station he boarded at to the one he came up at, and where he changed trains then
  is no station he came near. Where a line that calls by the last fix calls nowhere by
  the next, a ride of it may end in the dark where that line meets one that does; of
  several such stations, the one the minutes suit best: enough of them for the ride
  there, and the change and the ride on by their own laws. It leads to the next train and
  nothing else, and a ride or a wait may begin there in the dark minutes after it.
  Without it such a stretch read as a car, or as one ride and a long walk.
- **No train goes from one branch of a line to another** (`Served.apart`). A line that
  calls at two stations, and none of whose services calls at both, has no ride between
  them: from Angel nobody comes to Warren Street without a change.
- **A walk is a leg for each thing its ends say** (`Walk`). A dark minute pays its
  share of the way between the fixes either side of its gap; across a gap that
  holds a ride that way is the train's, and a walk beside it was charged a
  train's distance. So a walk with a fix pays, in its dark ends, the way on foot
  from the station the ride before ended at and to the one it leads to; one
  without a fix is at the station a ride ended at until the next leaves, and has
  no way to pay; or leads from where he was last seen to a station; or, between
  neither, pays its share. After a ride whose end is known a walk in the dark leads to
  no other train, and one with a fix (`left`) seldom to a known line's: 5 of 350 did,
  so it pays three nats (`AGAIN`). The change of trains is a leg of its own, held to
  its steps and minutes; as such a walk it had slipped both.
- **The walker makes the way** (`Assemble.stayGapAt`, `besideDark`). A stay that shows a
  fix was at its place then, so it owes nothing for the dark before its first one or after
  its last: who comes or goes there makes that way. A walk with a fix pays for all of it
  in its own minutes, any other leg for the stay's part. No walk pays more than the stay
  would for all of it: the jump is explained once, by the walker or by the phone, and a
  stop without a fix has a walk either side. A walk that spends more minutes than the way
  asks for pays too (`tooLong`): m minutes from a stay it is 51 (m − 1.3) metres off,
  spread by 17.5 a minute, and after ten only two in a hundred are still within 60 m.
  Without that a quarter of an hour about the desk counted as setting off.
- **Steps aboard** (`trainSteps`). A train's step prior was a walk's reverse: a
  hundred steps in one minute cost 46 nats, and cut rides in two. Carried through
  a minute, by the speed into it and out of it, his steps are a passenger's (none
  in 74 of 100 minutes, else exponential, mean 14). In the dark that holds as far
  as a train at its mean speed leaves no minute of the gap to spare: steps in the
  dark are a change of trains wherever there was time for one.
- **How a ride begins and ends** ("A ride's edges" below): the one-minute step
  across its edges as a train makes it (`ridePair`), the steps of the minute he
  boards in (`aboard.boarding`), and the station he must be at (`edgeTable`).
- **A train sets out from a station** (`besideStay`). A ride straight after a stay,
  or straight into one, pays for the way between the stay's fix and its station,
  since nobody walked it; one of no known line, to the nearest. The steps inside the
  stay had counted as that way, so a stay at home could hold the walk to the station,
  and two minutes of a nameless train could part a stay far from any.
- **A change of trains has its own length** (`journey.change`, a gamma on 17 narrated
  walks from one line to another, mean 3.6 minutes; two within a line, six to or from
  the Elizabeth line), lit or dark; a walk's went from
  a minute to an hour.
- **What follows what** (`journey.next`): the narrated counts, a ride or a wait
  after a walk, a walk, a wait or the next train after a ride.
- **A minute the smoother left empty is read as reported.** The Kalman filter
  drops a fix it cannot follow, up to three in a row, and those are the first out
  of a tunnel, the ones that say where the train surfaced: twelve minutes on a
  day of rides. They have passed the quality filter and the outlier filter.
- **Under the decoder head the tail names and does not re-draw.** The head's
  tail (`DECODER_TAIL`) has no `finalMerge`, and `boardingStayLabels` names the
  waits after their station without folding the walk between two of them.
- **The record.** The journey state's additions beside a fitter record are in
  golden `fits/journey-record-2026-10-19.json` (the `unknown` level, the journey
  params, `durationFits.unknown`). The shipped record is golden
  `fits/decoder-params.json`: the in-sample fit with those additions laid over
  it, the Secret's one line; the wait's duration, the steps aboard
  (`segEmission.aboard`) and `journey.next` are the fitter's own.
- **The gate folds what production folds.** A day fixture's own `hsmmDecode`
  is a replaced decoder's row; the corpus gate folds each day on its frozen
  decode twin's blessed rows (`decode_fixture::stored_decode`, the row
  `decoded_days` holds after the re-decode) and refuses a day without a twin.
  `FOLD_DECODER_HEAD=<dump>` puts an arm's decode in the stored one's place.

## The journey rule (the referee, both sides)

A journey is bounded by a stay the day walks or drives away from, by a sleep,
or by unaudited time the day walks away from; a stay — or unaudited time — the
day boards a ride from is the wait for it, a pause however long and whatever it
is called; unaudited time straight after a ride is the platform it alights
onto. The only number is the rows' own minute, inside which a gap is rounding.
No place name is read. The same rule in `Journeys.lean` (the narrative side),
`DecoderScore.lean` (the decoder side) and `JourneyShape.lean` (the drawn
timeline). His direction, 2026-10-20: a stay before a train is the journey's
however long it is; a hard-coded five minutes is a rigid number to remove.

Two forms refuted the same day, both measured on the frozen scoreboard and the
served floors: a placed stay bounds and a placeless one pauses (the decoder
leaves visits unnamed where the narrator names them — 04-29, 06-15, 10-08 lost
every match — and Baker Street's one-minute change is placed); a stay pauses if
a ride follows before the next stay (a visit, the walk to the station and the
train is how most trips begin; 05-15 3 → 1 journeys expected). The rule's blind
spot, one key: a wait on Victoria's forecourt, the walk down to the platform,
the train (06-12), which no rule without geometry tells from Home.

Of the corpus's fifteen placed stays written directly before a ride, fourteen
are stations. The two visits that had their walk to the train folded in
(10-08's café, 07-16's hospital) were re-windowed from the signal; his words on
07-16 stand verbatim beside it.

## Measured

All on one set of fresh fitter records (`fit_wf`, held out), the referee above,
the narratives of 2026-10-20. Scoreboard = journeys/legMode/lines/stations/
phantoms over 43 days; rows = narrated rows the head loses / gains against the
served day (`flipcheck.sh`).

| arm | scoreboard | rows lost / gained |
|---|---|---|
| base decoder at the head of the fold | 129/313/63/69/5 | 18 / 21 |
| journey state: S2 legs, S1 wait, the tail above | 129/316/62/67/6 | 22 / 27 |

The flip itself (2026-10-22), on the in-sample record refitted on the
2026-10-20 narratives, frozen scoreboard and the same instrument: with the
journey state 129/315/61/65/4 and 21 lost / 28 gained; the same record without
it 129/313/63/69/4 (the old record's counts to the number) and 18 / 22. The
journey state ships. Against the served day's floors: 18 truth rows cut and 22
newly held (527 → 531), three journeys cut (05-25 11:30Z, 07-07 15:48Z,
10-07 10:39Z) and six gained (131 → 134); the impossible legs on 06-18 and the
teleport on 10-02 gone, a kinematic leg each on 07-02 and 08-10 under the
sharded gate (ceilings set by hand). The days losing a whole leg kind stay
07-06 (the hop) and 06-09 (the bus).

Journey state against the base head: +6 gained (05-18's hop, the platform
waits 06-15, 06-17, 06-18, 09-15, 07-02's and 10-08's walks, 07-16's re-timed
walk), −2 gains (05-22 19:38Z, 06-23 07:42Z), +4 lost (05-22's Finchley Road
wait, 06-16's cadence minute, 07-02's fused ride, 07-06's hop walked through);
three leg modes ahead, a line and two stations behind, a phantom more.

Steps on the way, each measured on the rows (the scoreboard cannot see a
boundary or a label):

| step | effect |
|---|---|
| S2's board-station legs (the 2026-10-19 slice) | the three Baker Street hops decode; lines and stations down: the Victoria's Euston ties the Met's Euston Square at the same fixes, a two-nat tie the pair term decides |
| S1's wait leg, pair rule, fitter's duration | both narrated waits found; a mid-walk pause decoded as walk + wait until the wait could only be followed by its ride |
| the footprint station test | the Baker Street splits heal (06-29, 07-06, 07-07); five real platform waits appear that the narratives folded into walks (zero steps, resting heart rate, then the first fast minute) — now rows |
| the alight by station, not node | phantoms 11 → 7: a Met ride from King's Cross to another of its own nodes expected 0.8 minutes |
| the decoded wait served at its station | Work no longer swallows the walk to the station (09-15); 07-07's wait at Warren Street shown as the decoder's, no longer named after the hospital |
| the tail names, does not re-draw | 10-08's walk to the platform at Hendaye and 07-16's morning back: the base head net positive |

## Refuted — do not rebuild without a new form

- **A platform state beside the others (2026-10-10, three arms):** 114/279/52/
  48/7, 113/280/54/50/8, 115/274/52/46/7 against 117/280/53/45/6. Without its
  own entry rate and wait length it displaces the stay beside the station;
  what it bought was stations (+5 with the wait folded), evidence for the
  anchor side, not for the state.
- **#366's `train|head`** (twice, 2026-09-29/30): the head could become any
  line at one price and the cheapest won — the line must be decided where the
  head is, by the platform's lines.
- **S2's end anchors** (the chain's position density on a leg's last minute):
  118/311/57/55/5, rows 48/20; relative to the best station of any line
  120/311/57/58/6, 46/20. Ride-end fixes are where he walked to, not where he
  alighted.
- **Legs without an entry prior** lose lines; **the covered-train floor
  relaxed inside legs** gives twenty one-minute phantoms; **a prefix sum over
  −∞ emissions** poisons every later minute (floor each minute).
- **The two-minute hop by term** (07-02, `path_debug`): walk + hop + walk
  against one walk loses 12 nats — the pair across each new boundary −15.5,
  the short segments' displacement −8.6, duration priors −6.6, the extra
  segments' heart-rate and fix-share levels −5.6, transitions −3.7 against the
  hop's own +25. The boundary span per mode pair (arm-boundaryclass) is
  neutral; the ride duration is near-exponential (shape 1.09) so a short ride
  is already cheap. The structure that names it is the pair's ride time (S2).
- **The two referee forms above.**

## The calling evidence (S2's stops)

A train that calls at a station stands there half a minute; one that runs through
does not. Only the fixes as reported show it (`StationStops`): the smoother drops the
ones a stop puts out of line, and a minute's mean turned four stops of the Jubilee
into 50 km/h. A station is passed where the way from one fix to the next comes within
100 m of a place of it, and a pass shows the slowest such stretch. Over a stretch
longer than a minute a stand does not show: where there was time to call, the pass is
held against no line for running through (`mayCall`); where there was none, the train
ran through.

The law (`StopCalls`) is one mixture, standing or running, with a share of stands for
the stations a line calls at (96 in 100) and one for those it runs through (2 in 100,
nearly all at one station where the Metropolitan is held at a signal), by likelihood
on 844 passes of the narrated rides. A line pays where it runs through a stop of its
own, three nats, and where it stands at a station it has no stop at, four; stations at
one spot show one stand (`oneStand`). A train of no known line pays for not saying
which. Nothing is earned: whoever waits on the platform stands there too, and a stand
that paid made a ride through a station better than a change there. A leg is scored
on the passes that begin after its first minute and are over before its last
(`stopTerm`), a pass placed at the whole minutes nearest it, as a ride's ends are.

The evidence between two lines at a station one of them calls at: +3.7 and −4.0 nats,
the wrong sign at 14 of 748, against +1.5 and −1.5, 127 of 1,084, by minutes.

Open, from the history sweep: 06-12's change is drawn by the form that scored
every pass touching a leg and lost by this one (the generator's entry prior
holds the single Jubilee ride: +3 for its line, −8 for any other, hand-set, and
the generator vouches whole station-to-station rides, so never a ride that ends
in a change); the Euston Square–King's Cross hop ties a Victoria hop from Euston
on three days within half a nat, a leg too short to have an inside;
09-10's evening ride ends at Great Portland Street, not Baker Street; 08-28's
wait at Willesden Green's bus stop is drawn as a walk.

The train generator's entry prior (+3 for a vouched line on a covered minute,
−8 for any other), measured 2026-10-25 against the shipped record, in-sample
and held out alike — REFUTED in both forms, so it stays: removed, journeys
−1, leg modes −3, lines −3, stations −7, rows 3 lost / 1 gained, a kinematic
leg on 05-18, and 06-15 and 09-14's Finchley Road changes undone (it carries
the whole station-to-station ride); fitted as two log-likelihood ratios at
the narrated rides' first covered minute (true line vouched 0.971 of 68,
another 0.095 of 680: +2.32 / −3.46), lines −1, stations −2, rows 1 / 1,
09-14 lost. The narrated ride starts are not the entry term's cases — it
decides at every leg start the decoder weighs, waits and changes among them —
so a fit needs the decoder's own candidate starts.

⚠ Those two measurements, and the evening's first arms, ran on `fit_emissions
--loo` records, which carry no journey block: they decoded WITHOUT the journey
state, control included. On held-out records built as the shipped record plus
the arm's key, the control reproduces the blessed scoreboard exactly.

Measured so (2026-10-25), the term as what it is — the generator's knowledge of
a ride, used once per leg: a transition into a train gives the even split over
train states back, and the entry is (a) the line choice, the vouched lines
sharing 0.9714 (67 of 68 narrated covered starts vouch the ride's own line)
and the rest the remainder, and (b) the coverage as evidence of the mode at
the leg's first minute, `log P(covered | a train leg starts) − log P(covered |
another leg starts)` = +1.20 / −1.53 (87 of 103 train starts covered, 110 of
439 others). Coverage scored per MINUTE instead floods the walks beside stations
with phantoms (5 → 26), and the line choice alone loses five counts. With the
vouched lines SPLITTING their share, in-sample lost 07-02's three-minute Baker
Street → Euston Square leg after the Jubilee by 0.02 nats: three lines serve that
pair on one track, and a best path sees one line, so the split charged it log 3.
A vouched line therefore scores `log q` each — the decode tells them apart by
their own evidence and the chain names the line. The generator matches stations, not
nodes (`partsOf`): a large station has several, and by the nearest alone a line that
serves both ends went unvouched, for six nats.

SHIPPED 2026-10-25 (record `segEmission.trainLine`, CLASSIFIER_VERSION 13), the
hand-set +3 / −8 deleted with `Verified.Hsmm.TrainGenerator`: held out and
in-sample alike journeys, leg modes, lines and stations equal, phantoms 4 → 2,
narrated rows 530 = 530; five frozen decodes lose a phantom train (07-14's and
09-14's in the night, two `unknown_rail` rides in Nijmegen on 04-30, 05-25's and
08-10's single minutes).

## Open

- **S2's remaining losses:** 06-16 is the train-cadence class (116 steps at
  11:05Z inside a train at 37 km/h cost the narrated Met leg 69 nats; refuted
  twice, `2026-10-segment-emissions.md`); 07-02's one ride without a station
  prices under the split (18 minutes on the base duration −67 against the
  Jubilee pair's −60 and the Met pair after it); 07-14's hop takes a three-
  minute wait and rides Victoria (the tie).
- **A pause's own duration:** a two-minute placed stop the decoder draws inside
  a walk (10-07) is a stay the day walks away from; the narrated stops between
  walks (5, 7, 7, 8, 16, 18 minutes) are the population for its fit.
- **The decoded wait where no wait is decoded** (07-01's four minutes sit on the
  floor): the stay's end under the decoder is #1947's next slice.
- **S3, confidence as a posterior:** measured 2026-10-18 and refuted as a
  replacement for the gates (`2026-10-posterior-confidence.md`, phase C): the
  chain's posterior is calibrated but no level beats `MARGIN_NATS` /
  `ABS_ANCHOR_FLOOR`, which emit 150 sides with none wrong.

## What retires

- The cascade — CUT 2026-10-25, with `absorbIntraPlaceWalk`'s twelve minutes and
  `consolidateJitterStays`' 75 m among its 36 passes: every served day folds from
  its stored decode (decoded on read by the decode worker, a day never decoded
  answers that it is being decoded), so the split, enrichment and pre-fold
  stages and every pass outside the naming tail went, with the modules only
  they used.
- What the cut left unreachable — CUT 2026-10-25 by `lake exe deadcode`
  (`lean/Deadcode.lean`): every declaration `verified_cli` cannot reach, and
  the guards and theorems about only that code, went from the shared modules,
  with six modules that emptied. The Lean check now fails on any.
- With S1 and S2 on the shipped record: `boardAtWait` and `boardingStayLabel`'s
  fold — CUT 2026-10-22, neither ran under the head and the 200-day sweep read
  the same (`histfold-headed.sh`, headed against headed on one decode dump);
  `interchangeStayLabel` — CUT 2026-10-23, into its mirror: `alightStayLabel`
  names the first stay after a ride, across walks, for the station the ride's
  own label alighted at when the stay is in range of it, and only where the
  picker's name came by rank alone or there was none
  (`TransitPlace.stationsAfterAlighting`; the measured basis is in its doc).
  The old pass's adjacency and bracketing rules and its dwell bound went:
  under the head a walk up from the platform parts nearly every ride from the
  stay after it (05-22's nineteen minutes at Finchley Road, named for the shop
  beside it, now the station: truth 531 → 532; 06-15's bus-stop wait at Green
  Park, "Pret A Manger" before, named for the station and still outside his
  row's wording). Measured on the 200 days against run_flip0: 9 days move a
  stay's name. Without the source rule 16 did, four of them against his rows
  (a Pret 69 m from Euston's node, a coffee 145 m from Wembley Park's, John
  Lewis above Canary Wharf, a 143-minute dinner 96 m from Liverpool Street:
  every wrong rename replaced a `nearField` name, every right one a `ranked`
  name or none; 15–46 m from a node of the station against 69–145 m). The
  dinner is named by rank and is still renamed: the alight side has no fitted
  duration, which the decoder's own wait state would bring. (2026-12-27: it is
  not. After a walk longer than one inside the station, five minutes, he has
  left it, and after a shorter one the stay must be no longer than a wait there:
  a café eight minutes away had read as the station too. A street yields now,
  which does not explain the stop.) The boarding
  labeller runs first, so a change of trains keeps the name of the train it
  waits for (10-08's Hendaye). An alight-side wait STATE waits on a
  population: the narrated stays at the alight station are seven changes
  before another ride, which S1 covers, and one terminal wait (05-22). The
  chain's post-hoc line pick where the leg names
  its station — NOT YET (measured 2026-10-22, the S2 leg's own line kept where
  it named its board station): the frozen scoreboard is unmoved on the 43
  narrated days, and 9 of the 200 history days move 10 legs, every one a
  Wembley Park ↔ Finchley Road / Baker Street ride swapping Metropolitan and
  Jubilee on their shared track, both ways. JUDGED 2026-10-24, and the cut is
  refuted: between Wembley Park and Finchley Road the Jubilee calls at five
  surface stations the Metropolitan runs through, and the narrated rides
  separate on that alone (`fits/instruments/metjub.py`: both Jubilee rides
  dwell about half a minute at four or five of them, none of the six Met rides
  at any, 06-23's nineteen-minute Met included). Every one of the eight legs
  whose served line moves is a Met ride by that test (no dwell, 60–100 km/h
  through each platform): the chain's pick is right on six, the leg's own line
  on two (07-29, 08-24). Neither picker read the stops; the decoder's legs do
  since the calling evidence (below, "The calling evidence"), and the pick is
  to be re-measured against them. The train generator's entry prior (+3, −8,
  hand-set) is the next to measure out: it vouches whole rides, and held
  06-12's change on one.
- After S3: the station chain's anchor, transfer and margin constants
  (`StationChain.lean`, "Scoring terms").
- Not by this: buses (no bus state).

## Naming a ride: every station, and the track under it

Shipped as `CLASSIFIER_VERSION` 19. The chain could overrule a decoder that had
the ride right: its graph lacked the station, so only another line's pair fitted.

- **The chain's graph has every station.** The wire graph's nodes are the ends
  of OSM ways, and one in seven of London's stations has no way ending within
  150 m (Leicester Square, Covent Garden, Dollis Hill; Bond Street on the
  Jubilee). `RouteGraph.atStations` cuts the edges where they run through a
  station; the request carries the station points (`stops`).
  The rails come from one box round the day's track, or, where that holds more
  than a read returns, from the boxes of its halves (`ways_along`): cut off at
  12,000 ways, a day across two countries kept an arbitrary part of each, and
  its tube rides had no line to be on.
- **The track under the ride** (`StationChain.trackPenalty`), which no term
  asked: how far the ride's fixes, as reported, lie off the line's rails. The
  smoothed point does not say: where a tunnel leaves a fix a minute it lay 330 m
  off both lines, the fixes 1 and 9 m from the right one. The error is
  exponential, 2 m and 0.12 of the reported accuracy, three fixes in a hundred
  stray; `n` minutes weigh `n / (1 + (n - 1) / 4)`, as they share their error
  (Rule 7's correlation model, where a scale would have stood). Fit on 2,579
  fixes of the 71 narrated rides with a confirmed line; at 98% stated odds or
  more it names the line right on 57 of 57.
- **`ANCHOR_CLAMP` is retired as a number**: a boundary fix kilometres from the
  station costs what a stray fix does by the same law (8.5 nats; by hand it was
  6, and a station 3 km from where he stood came within a nat of the right one).
- **A station is a place, not a line's point in it** (`stationPlaces`). Each line
  has its own node there; whether he stood at the station, and how far off the
  next fix lies, is asked of all that bear its name. By the line's own node one
  fix was 264 m from the Piccadilly's King's Cross and 368 m from the
  Metropolitan's, so he had waited on the one line and ridden through on the
  other.
- **The slack of a ride's end follows the segments in it** (`reachOver`): a walk
  carries him a walker's pace, a wait nowhere. Counted at a train's speed, twelve
  minutes of walking put him 7.7 km from the next fix.
- **The decoder's line has its measured weight** (`DECODED_LINE_NATS`): it is
  right on 69 of the 71 narrated rides with a confirmed line, 3.1 nats by the rule
  of succession where a margin of 1 stood. Every ride of a chain that leaves it
  pays, timing alone no longer moves a line, and the rails do. The other line
  must beat every third one by the margin too, and needs no station of its own: a
  ride 21 m off the Metropolitan's rails and 167 m off the Jubilee's had stayed
  Jubilee because its stations tied. Where no pair holds the decoder's line it is
  weighed all the same (`placeless`). A hop of two minutes is weighed like any
  ride: under 4.6 minutes a ride had kept its line whatever the rails said, and
  three from Baker Street to Bond Street read as lines that do not run there.
- **Where he stood is asked of the fixes as reported** (`stoodAt`), one position
  a minute: in the dark after a station the smoothed point goes back to it, and
  the ride seemed to dwell there.
- **A second name for the same place is no rival** (`standsAgainst`): the
  railway's London St Pancras beside the Metropolitan's King's Cross St Pancras.
- **A pair no service of the line runs is no ride**, and **a station the line
  does not call at is not named**: a ride cut short by a dark stretch ends
  beside whatever it was passing.

Measured on the 89 narrated rides the chain names: lines right 69 → 70 and wrong
2 → 1; stations right 168 as before, wrong 4 → 2, unnamed 6 → 8. The scoreboard is
level (131/330/67/75/2). Over 275 frozen days no segment moves and 52 of 468 rides
change their name: 20 the line, 12 gain a station, 13 lose one, 7 another. Two of
them can be checked by the train's own stops (`metjub.py`): from Baker Street
towards Wembley Park it ran through every station only the Jubilee calls at, and
both went from Jubilee to Metropolitan.

Refuted on the way:

- **The track term in the decoder's minutes**: level on the narrated days, and
  on the smoothed points worse (lines 67 → 66, stations 75 → 73).
- **The fixes against the stretch between the pair**, not the line: at the
  ride's ends he stands on a platform or walks out, and a scale meant for rails
  took the right station from rides whose fixes lay 2 to 34 m from it.
- **A ride whose fixes lie on no rails names nothing**: three doubtful names fewer,
  and four likely right ones lost (two-minute hops on the Elizabeth line, seen
  only at the far entrance of a long station).
- **Every reported fix for the wait at a station**: a train pulling out leaves two
  within its 300 m, and a hundred departures moved by seconds.

## The decoder on every station

`CLASSIFIER_VERSION` 21. The legs had stations only where a way ends beside one, so
a change at Bond Street or Finchley Road was two rides without a station, or one.
Against version 20, on the 74 frozen days: stations 75 → 78 of 97, missing 18 → 13,
journeys, leg modes, lines and phantoms equal; confirmed rows 636 → 639 (a
two-minute wait lost; a Jubilee ride, a change at Finchley Road and both hops of
11-08 gained). Of 209 further days 97 move, 64 of them by more than a minute or in a
name. Every ride that appears, vanishes or changes its name since June was read
against the raw minutes: twelve one-stop hops found, five rides no longer cut in two
by steps aboard, the waits before five rides seen, two invented rides gone; worse
are an arrival two minutes late (08-10) and a ride ten minutes late (07-22). Before
June, on a fix a quarter hour, it is better more often than not. A decode costs a
fifth more.

Refuted on the way:

- **The wait's own steps** (none in 62 of 100 minutes, against a stay's 99): waits
  took over every stay with some moving about in it, each followed by a minute's
  train, phantoms 2 → 47. It needs the stay's steps refitted with it.
- **Two widths for the ride time**, late against early: 31 nats better over 630
  decoded rides, from the shift of the mode alone, which is not the short rides':
  two one-stop hops went to the longer line.
- **The train's gap likelihood for a ride's ways**: it charges a typical way 0.7
  nats, and real hops hang on less.
- **The walked reach with walks that know no station**: after a ride a second one
  began kilometres from where the first had ended.

### A ride's edges

A walk and a stay meet at rest; a train does not. Three observations the narrated
rides give, each in place of a term made for something else:

- **The step across an edge** (`SegmentEmission.RidePair`). The pair of minutes
  either side of a boundary had one law, 2 km/h and an outlier share, so an
  arrival by train paid 7.7 nats as an outlier. Out of a ride the step is 29 km/h
  on average (61 narrated); from a walk into one the train mostly stands a while,
  and in 38 of 100 leaves at once (49).
- **The minute he boards in** (`Aboard.boarding`): when the train carried him into
  a ride's first minute, its steps are those before the doors closed (none in 84
  of 100, else 12 on average, 32 minutes), not a passenger's impossible ones.
- **He is at the station** (`JourneyStations.edgeTable`). Reach alone, 400 m, let a
  ride end where two sharp fixes lay 290 m from its station. Of the new fixes in
  the minutes either side of an edge one is there, within 15 m and its own
  accuracy; the ride pays by how much less likely that makes them than a train
  anywhere within reach. Of 674 such edges of decoded rides 98 in 100 have a fix
  within 48 m, and the four beyond 100 m were all wrong readings.

Against the same version without them, on the 74 frozen days: stations 80 → 83 of
98, lines 69 → 70 of 73, journeys, leg modes and phantoms equal; three confirmed
rows gained, none lost, one kinematic violation fewer. Of 209 further days 42 move,
34 of them by a minute at one edge.

Refuted on the way: **a match as evidence for the ride** (a train that runs
through is at the station too, so through rides changed trains on the way); **an
arriving minute's steps by their own law** (every ride a minute longer, a real
change gone).

### A platform wait's own minutes

A wait was scored as a stay, whose numbers are a home's. What sets it apart
(`SegmentEmission.Platform`, `journey.platform`, on the 28 narrated waits):

- **Its first minute** (`arrival`) holds the last steps of the walk there: none in 46
  of 100, else 23 on average, where a stay's are none in 99. The minutes after keep
  the stay's law (see the refuted "wait's own steps" above).
- **Its fixes** (`chain`): a stay loses its fix in one lit minute of a hundred and has
  hardly one beside a railway; a wait loses it in eight. Four narrated minutes follow
  a dark one, so the prior is the modes' own chains, as wide as they differ: without
  it a wait in the dark was over in two minutes.
- **Its end** (`leaving`): the step across it is the train's leaving in 80 of 100
  (20), by the two laws of a step into a ride. As an outlier of a stay's it cost 7.7
  nats.
- **It lies at its station** (`Journey.Standing`). A stay's centre is held to the
  fixes either side of it, which for a wait are the walk's last and the ride's first.
  Its own fixes centre within 23 m of the station's point, or, one wait in 28,
  anywhere within reach: the platforms of a large station can be 200 m from it. It
  pays for being less likely there than anywhere within reach, and for the way across
  a gap inside it, or a wait ran on past the fix that shows the next station.

**When a ride left and arrived, to the second** (`RideEdges`, in the decode as
`leftTs` and `arrivedTs`). Each pair of fixes speaks for being aboard or on foot under
the decoder's own pair laws; a ride is the run of pairs that speaks most for being
aboard, both ends chosen at once. An end stays within a minute of the decoder's,
since underground the phone repeats a position and that reads as standing. He left
after the last fix on the platform, which the next can follow by minutes, and in time
for a train to reach that one; between them the decoder's minute stands. He arrived by
the fix that shows him there. A ride shorter than any train makes its way was read off a
repeated position: he left as long before he arrived as the line usually takes. Of 535
rides 37 were, at the median 70 s off the published timetable and so 17. The fold's split into a faster and a slower side ended a
ride at a stop before its last hop, and 600 m of train were drawn as a walk. Of 506
rides those with over 100 m covered by a vehicle outside them fall from 27 to 14, the
rest misread by the decoder or jitter. A learned spread about the decoder's minute in
place of the window puts some starts right to the second and others minutes off.

**Steps in a car** (`aboard.driving`): a minute carried through in a car or a bus holds
none in 90 of 100, else 11 on average (229 narrated ones). The hand prior, none in 99
and else 5 ± 10, made a drive with 40 steps a minute in it a walk at 30 km/h.

The fixes themselves judge the start: where he is at rest for 45 s and more than
60 m on within the next 75 s, the train has left in between. Of 69 such departures
the decoded start is within 30 s of 26, where it had been of 6, and within a minute
of 51 (39). On the 74 frozen days the scoreboard is level (131/331/70/83/2) and the
confirmed rows go from 642 to 650. Without the station's part three invented rides
come back, without the first minute's sixteen waits go, without the end's 5 of 12
departures; without a wait's own fixes four waits lie worse and two better.

Refuted on the way: **the walk's, the stay's and the train's steps by their own
measured laws**, together or alone (walks stretch over stays, changes merge into
rides); **steps in runs**, a chain over none, some and a walk's (the same, and one
change in three swallowed); **the way a walk's steps carry him** (level); **the
minutes of a wait by their own steps** again, with all the rest in place (phantoms 2
→ 17: it is the stay's law that is too strict).

Open: a change at a station no fix saw reads as one ride; a stay's dark minutes
after a ride still pay the train's distance; both only where fixes are rare. Speeds
above 250 km/h are dropped as outliers and the train's prior has never seen one, so
a TGV is dark.

### A change of trains is at its station

A walk between a ride that ends at a station and one that starts at it was named
after the streets above it. `changesOfTrains` (`TransitPlace`, a pass after the
last that names a ride or a wait) gives it the station as its `place` and takes
the streets away; the app says "changing at …". Only walks and waits of that
station may lie between the two rides, each within the bounds the waits already
have. Where the middle of its sharp fixes is out of the station's range he went
outside, and it keeps its streets. 38 of the golden days' 461 walks are such, 35
of them had borne a street; no other state moves but the city of the waits beside
them. The drawn line stays the matcher's: the reconstruction often collapses
where the fixes jitter between two platforms.

A stop between two trains at one station that only a street would name is at that
station however long the second train stands there (`changeWait`): he boards from
where he stands, a platform's walk from the first. A venue that explains the stop
keeps it.

### A line is named where it can be known

Several lines run on one track and call at the same stations, the Metropolitan, the
Circle and the Hammersmith & City from Baker Street to Liverpool Street: neither the
fixes nor the time tells which train it was. A ride another line makes call for call
(`LineStoppingPattern.sharedRide`) shows its stations and no line. The map keeps the
line the decoder took: the track is the same.

Open: a ride's boundary fixes count once (`boardAnchorAt`), where the minutes
after it say as much; Leicester Square and Covent Garden, 260 m apart, tie. Where
the phone sent a fix each quarter hour, the wait on the platform goes unseen and
counts as riding, so the ride reads a station or two too long.

## Instruments

`journeyDebug: {alt: [{startTs, endTs, leg}]}` on an `assemblesegments`
request (`dump_decode_request <date>-<user>` with `DECODER_PARAMS` set, then
`verified_cli serve`): a decoded journey's legs with cell, emission, entry,
transition and expected ride time, against a forced alternative; legs are named
`train|Metropolitan Line@Euston Square`, `stationary|none|wait@Euston`.
`arms8.sh <tag>` for the held-out scoreboard, `flipcheck.sh <tag> <dump>` for
the rows (one corpus gate at a time: the flip check rewrites and restores the
name-confidence ledger), `rowaudit.py` for a lost row beside the head and the
signal; `truthcut.py` and `journeyfloor.py` apply a gate log's cuts and gains
to the two floors by hand.
