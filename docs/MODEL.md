# MODEL.md — Telomere dynamics model (v0.1.0)

This document specifies the exact equations, parameters, ranges and
assumptions of the MVP simulator (`src/telomere_lab/simulator/`). It is the
authoritative description referred to by SDD §9.

The model is a **lightweight, abstract population model**, not a
mechanistic reconstruction of human telomere biology. See
`SCIENTIFIC_SCOPE.md` for what it does and does not claim.

---

## 1. State

* A culture is a set of cells. Each cell carries `telomeres_per_cell`
  telomere lengths `L_ij` in base pairs (bp).
  * Human diploid cells have 92 telomere ends; the MVP default is 32 to
    keep evolution runs interactive. The Simulate page (`/simulate`)
    allows up to 92.
* Each cell has a boolean state: **proliferative** or **senescent**.
* Time advances in discrete **cell cycles** (one division of every
  proliferative cell per cycle). No wall-clock mapping is assumed except the
  optional organ-on-chip helper (§6).

Initial lengths: `L_ij(0) ~ Normal(initial_length, initial_length_sd)`,
clipped at 200 bp.

## 2. Per-cycle update

For each cycle `t → t+1`:

1. **Division.** Every proliferative cell produces one daughter with an
   identical copy of its telomere array. Senescent cells do not divide.
2. **Telomere change** on both copies of every dividing cell:

   ```
   L_ij ← max( 0,
              L_ij
              − shortening_rate                                        (end-replication loss)
              − stress_level · stress_sensitivity · (1 − repair_rate)  (stress-induced loss)
              − ε_ij,   ε_ij ~ Normal(0, noise_sd)                    (stochastic variation)
              + maintenance_rate · maintenance_max_gain · w_ij )       (telomerase-like gain)
   ```

   with the maintenance weight

   ```
   w_ij = exp( −(L_ij − min_j L_ij) / τ ) · clip( (L_sat − L_ij) / (L_sat − L₀), 0, 1 ),
   τ = 1000 bp,   L₀ = initial_length,   L_sat = 2 · L₀
   ```

   * The first factor gives the cell's **shortest telomere weight 1** and
     longer telomeres exponentially less. This encodes the observation that
     telomerase preferentially extends the shortest telomeres.
   * The second factor is 1 for any telomere at or below the initial
     length and ramps linearly to 0 at twice the initial length, so
     maintenance is fully effective in the physiological range but cannot
     drive unbounded growth. (An earlier form, `1 − L/L_sat`, already
     removed ~45 % of the gain at 7 kb and forced the optimiser into the
     `maintenance = 1` corner; see EXPERIMENT_PROTOCOL.md.)
3. **Senescence.** A cell becomes senescent (irreversibly) once
   `min_j L_ij < senescence_threshold`. The *shortest* telomere is the
   trigger, consistent with the literature that the shortest telomere, not
   the average, limits replicative capacity.
4. **Death.** Each senescent cell is removed with probability
   `senescent_death_rate` per cycle. Proliferative cells do not die in v0.1.
5. **Passaging.** If the number of living cells exceeds
   `carrying_capacity`, cells are randomly sub-sampled back to capacity,
   independent of state, mimicking in-vitro dilution.
6. **Recording.** Summary statistics (§4) are stored for the cycle.

All random draws come from one `numpy.random.Generator` seeded with
`seed`; the same `(config, seed)` gives bit-identical output on the same platform. Across operating systems the last
binary digit of a floating-point result may differ (seen between Windows and Linux with the same numpy and scipy).

### 2.1 Time-varying intervention protocols (schedules)

By default `stress_level`, `maintenance_rate` and `repair_rate` are constant
for the whole run. A `ModelConfig` may optionally carry a **schedule**
(`ModelConfig.schedule`, an `InterventionSchedule`) that makes any subset of
these three — and only these three (`SCHEDULABLE_PARAMETERS`) — **piecewise
constant** in time:

* The run's `cycles` division steps are split into `K` consecutive,
  as-equal-as-possible **phases**, `1 ≤ K ≤ MAX_PHASES = 8`.
* Each scheduled parameter has exactly `K` values, one per phase, each
  within the parameter's normal `PARAMETER_BOUNDS`; validation rejects a
  wrong length, an out-of-range value or a non-schedulable key
  (`ConfigError`), through the same `ModelConfig.validate()` gate every
  other config passes.
* The division step `t → t+1` (0-based `t = 0 … cycles−1`) uses phase

  ```
  phase(t) = min( K − 1, ⌊ t · K / cycles ⌋ )
  ```

  so for `cycles = 120, K = 6` the phases are cycles 0–19, 20–39, …,
  100–119. When `cycles` is not divisible by `K` the first phases are one
  step longer (10 cycles, K = 3 → blocks of 4, 3, 3). `t = cycles` (one past
  the last step) is clamped onto the final phase so a step line drawn
  against the `cycles + 1` time axis ends flat.
* The parameter update of §2 is unchanged; it simply reads the scheduled
  value for the current step. Parameters absent from the schedule keep
  their scalar value. When a parameter *is* scheduled, its scalar field
  (`config.stress_level` etc.) only documents the phase-0 / fallback value.
  Lookups: `ModelConfig.value_at(name, t)`, `per_cycle_values(name)`,
  `mean_value(name)`.
* `SimulationResult.applied_schedule[name]` records the per-step value
  actually applied for every scheduled parameter on the same `(T+1,)` axis
  as `time` (empty when unscheduled), and is exported in `to_json_dict()`.

**Backward compatibility.** `schedule=None` and a `K = 1` schedule run the
identical arithmetic and are bit-identical to the pre-schedule model
(`tests/test_schedule.py` checks this against golden output recorded from
the code before schedules existed); a config dict without a `schedule` key
loads with `schedule=None`; `config_hash` includes the schedule when one is
set and is unchanged for unscheduled configs.

**Cost of a protocol (see §5).** The intervention-cost term is charged on
the **time-averaged** maintenance and repair, `½(m̄² + r̄²)` with
`m̄ = mean_value("maintenance_rate")`, `r̄ = mean_value("repair_rate")`
(the mean over the `cycles` steps, so uneven phase lengths are weighted
correctly). For an unscheduled config `m̄, r̄` are the scalars and the cost
is exactly the original one. For a protocol this means intervening only
part of the time is cheaper than the same intensity held constant — and,
because the cost is convex, the cost *of the mean dose* is never more than
the mean of the per-phase costs (Jensen), so the objective deliberately
favours intermittent dosing at equal total dose. That is an experimenter
choice about what "intervention cost" means (total dose delivered), not a
biological statement; the alternative (mean of per-phase costs) would be
neutral to timing.

**Protocol search.** The optimizers (`EvolutionConfig`,
`MultiObjectiveConfig`, `ActiveLearningConfig`) take `schedule_phases`
(default 1). With `schedule_phases = K > 1` every *free* gene in
`SCHEDULABLE_PARAMETERS` is expanded into `K` genes named
`<parameter>@<phase>` with the parameter's bounds; other free genes stay
scalar; decoding builds the `InterventionSchedule` on the candidate config
(`evolution/genome.py`). `schedule_phases = 1` produces exactly the classic
genome and results. One-at-a-time sensitivity analysis stays a scalar
analysis: a scheduled baseline passes through unchanged, and perturbing a
parameter that happens to be scheduled shifts every phase by the same
amount. An optimised protocol is a model result under the stated objective,
not a dosing regimen (`SCIENTIFIC_SCOPE.md`).

### 2.2 Sub-clone competition

By default a simulation is one homogeneous population. A `ModelConfig` may
optionally carry **sub-clones** (`ModelConfig.subclones`, a tuple of
`SubcloneSpec`) that split the founding population into named, genetically
distinct groups competing for the same `carrying_capacity` slots — an inner
evolutionary layer distinct from the outer GA/NSGA-II/active-learning
parameter search, which never touches this field (ROADMAP.md candidate
feature #4).

* Each `SubcloneSpec` has a `name`, an `initial_fraction` and an `overrides`
  mapping. There must be `>= 2` clones (a single clone is meaningless — omit
  the field instead), names must be unique, and every clone's
  `initial_fraction` must be finite and in `(0, 1]`; the fractions across all
  clones must sum to `1.0` within `SUBCLONE_FRACTION_TOLERANCE = 1e-6`.
* `overrides` may set any subset of `SUBCLONE_OVERRIDABLE_PARAMETERS =
  (shortening_rate, maintenance_rate, repair_rate, stress_sensitivity,
  replication_error_rate, oxidative_mutation_sensitivity, checkpoint_strength,
  mutation_threshold)` — the four per-cell-arithmetic "biology knobs" of §2
  plus, since 2026-09-14, the four genome-stability parameters of §2.3 (see
  "Composition with genome stability" below). Each override is
  bounds-checked against the same `PARAMETER_BOUNDS` every other value in
  this model uses. A clone may **not** override `senescence_threshold`,
  `carrying_capacity`, `stress_level`, or any structural/initial-condition
  field: a clone is a genetic variant of the *same* culture, not a different
  experiment.
* **Founding allocation.** The `population_size` founding cells are split
  across clones by the **largest-remainder method** on `initial_fraction`
  (not per-cell coin flips), so the cell count per clone is a deterministic
  function of `(population_size, fractions)` and spends no RNG draw — the
  rest of the RNG stream (initial lengths, division noise, death, passaging)
  is completely unaffected by whether `subclones` is set. A daughter cell
  inherits its parent's clone exactly like it inherits `founder_id` (§2,
  `simulator/population.py::divide`) — a clone is a heritable identity, not
  a per-division draw.
* **Composition rule with the per-cell arithmetic of §2.** `shortening_rate`
  and `stress_sensitivity` are never schedulable (§2.1), so a clone's
  override on either simply *replaces* the config's scalar for that clone's
  cells in the `deterministic_loss` term — no ambiguity with time-varying
  behaviour. `maintenance_rate` and `repair_rate` *can* be scheduled; the
  chosen rule is: **the shared schedule (or scalar) is the culture
  environment's dosing level and applies uniformly to every clone**; a
  clone's override on `maintenance_rate`/`repair_rate`, when present, means
  "this clone's own constant value, ignoring the shared schedule for that
  parameter" — a clone without that specific override still reads the
  shared per-step scheduled/scalar value, exactly as every cell did before
  sub-clones existed. Concretely, per cycle the simulator builds a small
  `(n_clones,)` lookup for each of the four overridable parameters (clone's
  override, or the shared value) and indexes it by each dividing cell's
  `clone_id` to get **per-cell** `deterministic_loss` / `max_gain` arrays,
  the natural vectorised generalisation of §2's scalar arithmetic.
  **Backward compatibility**: `subclones=None` (or an unset field) uses a
  single implicit "default" clone with no overrides, whose lookup values are
  therefore identical to the plain scalar/schedule arithmetic — bit-identical
  to the pre-sub-clone model (`tests/test_subclones.py` checks this against
  the same golden fixture `tests/test_schedule.py` uses); a config dict
  without a `subclones` key loads with `subclones=None`; `config_hash`
  includes `subclones` when set and is unchanged when unset.
* **Composition with schedules (§2.1).** Both mechanisms may be set on the
  same config: the schedule drives the shared per-step values every clone
  reads by default, while distinct clones may each pin their own constant
  `maintenance_rate`/`repair_rate` regardless of the schedule's swings on
  that parameter (`tests/test_subclones.py::test_schedule_and_subclones_compose`).
* **Composition with genome stability (§2.3, 2026-09-14).** All four genome-
  stability fields — `replication_error_rate`, `oxidative_mutation_sensitivity`,
  `checkpoint_strength`, `mutation_threshold` — are also per-clone-overridable,
  closing the gap this document (and `docs/ROADMAP.md`'s "Explicitly deferred"
  section) previously flagged: before this, every cell read these four as
  plain config scalars regardless of its clone. None of the four are
  schedulable, so — unlike `maintenance_rate`/`repair_rate` above — there is
  no "shared schedule vs. clone override" ambiguity to resolve: each is a
  plain per-clone constant lookup, exactly like `shortening_rate`/
  `stress_sensitivity`. Two of the four (`replication_error_rate`,
  `oxidative_mutation_sensitivity`) are only read when a cell divides, so
  they are looked up the same way as `shortening_rate`/`stress_sensitivity`
  (indexed by the *dividing* cells' clones). The other two
  (`checkpoint_strength`, `mutation_threshold`) gate the apoptosis checkpoint,
  which runs against every *living* cell each cycle regardless of whether it
  just divided — so they are looked up against the *full* population's clone
  IDs, a new lookup shape this feature introduces
  (`simulator/model.py::checkpoint_strength_c[clone_id]` /
  `mutation_threshold_c[clone_id]`); `simulator/population.py::remove_apoptotic`
  now accepts a per-cell `checkpoint_strength` array in addition to the
  original scalar, so a single-clone/unset-subclones config's RNG draw shape
  is unchanged. `SimulationResult.terminal_metrics["genomic_instability_index"]`
  likewise now compares each surviving cell's burden against its *own*
  clone's threshold rather than the shared scalar.
  **Backward compatibility**: a default/no-subclones config makes every
  per-clone lookup entry equal to the shared scalar, so this is bit-identical
  to the pre-2026-09-14 model (`tests/test_subclones.py
  ::test_genome_stability_composition_bit_identical_when_unused`).
* **Output.** `SimulationResult.clone_fraction[name]` records, on the same
  `(T+1,)` axis as `time`, the fraction of the *living* population in each
  named clone at every cycle (`0.0`, never `NaN`, when the population is
  extinct) — empty when `subclones` is unset. Exported in `to_json_dict()`.
* **Not in scope for the outer search.** The GA/NSGA-II/active-learner
  genome encodings (`evolution/genome.py`) do not expand or evolve
  `subclones` — this is a Simulate-page exploratory lens on the *inner*
  competition dynamics, not a new gene space for the *outer* optimizers.
* **Not reused by the G×E study.** A genotype x environment (G×E)
  reaction-norm study (docs/ROADMAP.md 2026-09-13 follow-up, `analysis/gxe.py`)
  deliberately does **not** build on this sub-clone mechanism, even though it
  reuses the same "named parameter-override bundle" shape (`GenotypeSpec` vs.
  `SubcloneSpec`). Running genotypes as competing sub-clones in one shared
  population would measure frequency-dependent competitive dynamics, not
  classical G×E interaction — a G×E study instead runs each (genotype,
  environment) pair as its own **isolated** simulation via plain
  `ModelConfig.replace()`, exactly like `analysis/sensitivity.py`'s one-axis
  sweep. See `docs/API.md`'s G×E section for the full spec.

#### 2.2.1 Per-cell heritable repair_rate (population-genetics-style)

By default every cell in a clone shares that clone's `repair_rate` for its
entire life (§2.2 above). `ModelConfig.repair_rate_mutation_sigma` (0.0
default, the feature's off switch) makes `repair_rate` a genuinely per-CELL
continuous trait instead: mutation-selection balance on a heritable value,
not a clone-shared constant — the population-genetics-style upgrade
ROADMAP.md asked for.

* **Seeding.** At population creation, each cell is seeded from its own
  clone's cycle-0 `repair_rate` lookup (the same value §2.2's
  `repair_override_mask`/`repair_override_vals` produce) — a sub-clone
  override becomes the trait's *initial condition* per clone, not a value
  re-applied every cycle.
* **Inheritance and mutation.** A daughter inherits its parent's current
  value at division (`simulator/population.py::divide`, mirroring how
  `mutation_burden` §2.3 is inherited). Immediately afterward, every
  dividing row (parent copy and daughter alike) gets an independent
  `Normal(0, repair_rate_mutation_sigma)` step added and clipped to
  `PARAMETER_BOUNDS["repair_rate"]` — the same `division_noise` RNG helper
  §2 already uses for per-telomere length noise, just shaped per-cell
  instead of per-telomere.
* **Used every cycle** in place of the clone-shared `repair_lookup[clone_id]`
  in both the shortening formula (§2) and the mutation-burden oxidative
  offset (§2.3) — each cell's own drifted value, not its clone's.
* **Incompatible with a `repair_rate` schedule (§2.1).** A population-wide
  time schedule and per-cell heritable drift have no combined semantics, so
  `ModelConfig.validate()` raises `ConfigError` if both
  `repair_rate_mutation_sigma > 0` and `is_scheduled("repair_rate")` are set
  — an explicit rejection rather than silently picking one.
* **Unaffected consumers.** The GA/NSGA-II/active-learner genome encodings
  (`evolution/genome.py`), the intervention-cost fitness term
  (`mean_value("repair_rate")`), sensitivity sweeps, the G×E study, the
  organ-on-a-chip adapter and the LLM protocol proposer all keep treating
  `ModelConfig.repair_rate` (and its schedule) as the scalar "seed"/nominal
  value — none of them opt into `repair_rate_mutation_sigma > 0` by default,
  so they are numerically unaffected. This is a documented simplification:
  intervention cost reflects the nominal seed value, not the emergent
  per-cell drifted mean.
* **Output.** `SimulationResult.mean_repair_rate` (per-cycle mean, same
  `(T+1,)` axis as `time`) and terminal metrics `final_repair_rate_mean` /
  `final_repair_rate_std` (the latter shows whether the population
  diversified). All present and meaningful even at the default
  (`_std == 0.0`, `_mean` equal to the constant seed value).
* **Backward compatibility.** `repair_rate_mutation_sigma == 0.0` (default)
  is bit-identical to the pre-existing model: zero RNG draws are spent on
  the mutation step, and the shortening/mutation-burden formulas keep using
  the exact clone-shared `repair_lookup[clone_id]` arithmetic they always
  did (`tests/test_repair_rate_drift.py` checks this against the same
  golden fixture `tests/test_genome_stability.py` uses).

### 2.3 Genome stability (mutation burden and apoptosis checkpoint)

By default a cell's only failure mode is telomere-driven senescence (§2). A
`ModelConfig` may optionally accumulate a per-cell **mutation burden** and
remove cells whose burden crosses a threshold through an **apoptosis
checkpoint** — a second, independent genomic-instability axis alongside
telomere shortening, in the same spirit as sub-clone competition (§2.2): an
additive, off-by-default lens on the existing population, not a new
simulator.

* Four new `ModelConfig` fields govern this: `replication_error_rate` and
  `oxidative_mutation_sensitivity` (both `0.0` by default) drive how fast the
  burden grows; `checkpoint_strength` (`0.0` by default — the feature's
  actual off switch) is the per-cycle removal probability for a flagged cell;
  `mutation_threshold` (a `1.0e9` sentinel by default) is the burden level
  that flags a cell. All four are in `PARAMETER_BOUNDS` and
  `EVOLVABLE_PARAMETERS`; none are schedulable, but all four are
  sub-clone-overridable since 2026-09-14 (see "Composition" below).
* **Accumulation.** Each cell tracks `mutation_burden`, initialised to `0.0`
  at cycle 0. On every division, a dividing cell's (and its daughter's)
  burden increases by
  `replication_error_rate + stress_level * oxidative_mutation_sensitivity * (1 - repair_rate)`
  — reusing exactly the same per-step `repair_rate` lookup (scalar, scheduled,
  or sub-clone-overridden) the telomere-repair arithmetic of §2 already
  computes, so no new lookup machinery is introduced. A daughter inherits its
  parent's burden at the moment of division, then both are incremented
  together, exactly like `founder_id`/`clone_id` inheritance.
* **Apoptosis checkpoint.** Each cycle, after the senescence check (§2) and
  before senescent-cell removal, every cell with `mutation_burden >
  mutation_threshold` is flagged `apoptotic`; a flagged cell is then removed
  with probability `checkpoint_strength` (`simulator/population.py::
  remove_apoptotic`, mirroring `remove_dead`'s exact shape and no-op guard).
  Apoptotic removal happens *before* senescent-death removal each cycle so a
  cell is never double-counted in both.
* **Backward compatibility.** With `replication_error_rate =
  oxidative_mutation_sensitivity = checkpoint_strength = 0.0` (the defaults),
  `mutation_burden` never leaves `0.0` and `remove_apoptotic` is an
  unconditional no-op that consumes no RNG draw — bit-identical to the
  pre-genome-stability model (`tests/test_genome_stability.py` checks this
  against the same golden fixture `tests/test_schedule.py` uses).
* **Composition with schedules/subclones.** Not schedulable (explicitly
  deferred, see `docs/ROADMAP.md`'s "Explicitly deferred" section), but
  sub-clone-overridable since 2026-09-14: all four are in
  `SUBCLONE_OVERRIDABLE_PARAMETERS` (§2.2), so a clone may carry its own
  value of each. Without a sub-clone override, each is a plain config-level
  scalar.
* **Output.** `SimulationResult.mean_mutation_burden` / `apoptotic_fraction`
  are genome-wide per-cycle series on the same `(T+1,)` axis as `time`
  (all-zero, never absent, when the feature is unused).
  `terminal_metrics["final_mutation_burden"]` and
  `terminal_metrics["genomic_instability_index"]` are survivors-only
  snapshots at the final cycle — `genomic_instability_index` is the fraction
  of surviving cells over `mutation_threshold`, consistent with
  `final_senescent_fraction`/`fraction_below_threshold`'s own snapshot
  semantics, not a cumulative count of every cell ever apoptosed.
* **Not in scope.** `mutation_burden` is a scalar rate abstraction, not a
  mechanistic sequence/locus/variant model — there is no genome sequence,
  no mutation spectrum, and no phylogenetic reconstruction
  (`docs/SCIENTIFIC_SCOPE.md`).

### 2.4 Toy sequence layer (DNA -> RNA -> protein)

`telomere_lab.sequence` adds an *illustrative* genome explorer next to the cell
model. It is a toy: the **standard genetic code is real**, but the three genes
(`TOY-CHK` checkpoint, `TOY-REP` repair, `TOY-ESS` essential) are **synthetic**
random coding sequences (ATG ... TAA), and their roles are labels, not real
human genes.

* `classify_mutation(gene, position, alt)` applies a single-base substitution
  and classifies it: synonymous, missense, nonsense, start-loss or stop-loss,
  returning the mutated DNA/protein.
* `simulate_lineage` runs a normal and a damaged lineage. Each generation each
  cell receives Poisson point mutations at `mutation_rate` per base (x
  `repair_penalty` once `TOY-REP` is lost). The chance a mutation knocks a gene
  out comes from that gene's own substitution table (nonsense + start-loss
  always, missense with the toy assumption `missense_lof`). `TOY-ESS` loss
  kills the cell; a functional `TOY-CHK` culls cells whose passenger burden
  reaches `burden_threshold`. A "damaged" lineage starts with `TOY-CHK` and
  `TOY-REP` already lost.
* `subclone_overrides(checkpoint_ok, repair_ok)` maps gene state onto the
  sub-clone genome-stability overrides of §2.3 (values match
  `configs/demo_healthy_vs_damaged.yaml`).

No default simulator path changes; the layer is separate. Not calibrated
against any dataset.

### 2.5 Population doublings and wall-clock time

**Population doublings (PD).** The per-cycle output `population_doublings`
is cumulative, starts at 0 and grows by `log2(N_after_division /
N_before_division)` each cycle, where `N_before_division` is the culture size
entering the cycle and `N_after_division` its size right after step 1
(division), *before* senescence loss, apoptosis, senescent death and passaging.
Consequences: passaging dilution and death never subtract (PD is a growth
counter, not a census), a fully proliferative culture gains exactly 1 PD per
cycle, and a culture with senescent cells gains `log2(1 + f_prolif) < 1`.
**A cycle is therefore not a PD**: once cells arrest or the culture is dilute,
cycles overcount doublings. An extinct culture keeps its final PD. The
terminal metric `total_pd` is the last value. PD is deterministic, spends no
RNG, and is always present (NaN in a failed run).

**Wall-clock time.** `hours_per_cycle` (default 0.0 = unused, bounds 0-240)
maps cycles to hours: when > 0 the output `time_hours` equals `cycle *
hours_per_cycle` and `total_days = cycles * hours_per_cycle / 24` is added to
the terminal metrics; when unused `time_hours` is all-NaN and `total_days` is
absent. A doubling time of about 24 h therefore gives roughly one PD per day
for a fully proliferative culture. This is a bench-timeline *assumption*, not a
fit; it changes no dynamics and spends no RNG.

### 2.6 Within-cell vs between-cell initial length spread

Legacy behaviour (`initial_within_cell_sd = 0`): every telomere of every cell
is an independent draw N(`initial_length`, `initial_length_sd`), i.e. the 800 bp
SD, which is an inter-individual leukocyte figure (§3.2), is used as the spread
*between telomeres of one cell*. When `initial_within_cell_sd = w > 0`, the
model uses two levels: each cell draws one offset N(0, `initial_length_sd`)
(now the **between-cell** SD) and each telomere adds an independent N(0, w).
Per-telomere total variance is `initial_length_sd^2 + w^2`, and the SD of a
cell's mean over `k` telomeres is `sqrt(initial_length_sd^2 + w^2/k)`. Lengths
are floored at 200 bp as before. Bounds 0-3000 bp. Validation rejects a
configuration whose typical cell would start at or below the threshold, using
`initial_length - w*sqrt(2 ln k) <= senescence_threshold` (`k` telomeres per
cell). Unset, the RNG stream and arithmetic are exactly the legacy ones. It
does not claim any particular real within-cell SD.

### 2.7 Stochastic senescence (hazard)

Default rule: a cell arrests when its shortest telomere is below the threshold
(`update_senescence`). Two optional parameters make arrest probabilistic. Each
cycle, after division and shortening, every *proliferating* cell arrests with

    p_len = sigmoid((threshold - shortest) / senescence_softness_bp)   (softness > 0)
    p_len = 1[shortest < threshold]                                     (softness = 0)
    p     = 1 - (1 - p_len) * (1 - random_arrest_rate)

`p_len` is 0.5 exactly at the threshold, tends to 1 far below it (such cells
arrest essentially at once) and to 0 far above it. With softness > 0 the sigmoid
*replaces* the hard rule for proliferating cells (it is not applied on top of
it); `random_arrest_rate` is an independent length-independent per-cycle
probability. Senescence stays irreversible. The founding culture (cycle 0) uses
the hard rule. One uniform per cell is drawn per cycle only when
`senescence_softness_bp > 0` or `random_arrest_rate > 0`; with both 0 the
original code path runs and no RNG is drawn. Bounds: softness 0-2000 bp,
random rate 0-0.5 per cycle. Motivation: heterogeneous arrest timing (for
example the yeast type A/type B picture) cannot be expressed by a hard
threshold. Nothing here is calibrated (Experiment M, docs/EXPERIMENT_PROTOCOL.md).

### 2.8 Heterogeneous per-cell shortening rate

`shortening_rate_cv` (default 0.0 = unused, bounds 0-1): each founder cell
draws a multiplier `m ~ lognormal` with mean exactly 1 and coefficient of
variation `cv` (`sigma^2 = ln(1 + cv^2)`, `mu = -sigma^2/2`), applied to the
division-driven loss `shortening_rate` only (not to stress loss or noise). It
is heritable: daughters copy the parent's `m`, threaded through
`divide` / `remove_dead` / `remove_apoptotic` / `passage` exactly like the
per-cell `repair_rate`. It composes with sub-clones by multiplying the clone's
own `shortening_rate`. The array always exists (all ones) but is drawn and used
only when `cv > 0`; the draws come after the initial lengths, so unset configs
keep their RNG stream. Motivation: the literature attributes the heterogeneous
replicative lifespans of clonal fibroblasts to stochastic variation in the
shortening rate. The default `cv` is not a fitted value; no value of `cv` is
calibrated to data.

## 3. Parameters

| Name | Default | Range | Unit | Kind |
|---|---|---|---|---|
| `initial_length` | 7500 | 3000–15000 | bp | initial condition |
| `initial_length_sd` | 800 | 0–3000 | bp | initial condition |
| `population_size` | 100 | ≥1 | cells | initial condition |
| `carrying_capacity` | 400 | ≥population | cells | structure |
| `telomeres_per_cell` | 32 | 1–92 | – | structure |
| `shortening_rate` | 55 | 10–200 | bp/cycle | model |
| `stress_level` | 0.40 | 0–1 | a.u. | model (evolvable, schedulable §2.1) |
| `stress_sensitivity` | 100 | 0–300 | bp/cycle | model |
| `maintenance_rate` | 0.20 | 0–1 | a.u. | model (evolvable, schedulable §2.1) |
| `maintenance_max_gain` | 120 | 0–300 | bp/cycle | model |
| `repair_rate` | 0.20 | 0–1 | a.u. | model (evolvable, schedulable §2.1) |
| `senescence_threshold` | 3000 | 500–6000 | bp | model (evolvable) |
| `noise_sd` | 30 | 0–200 | bp | randomness |
| `senescent_death_rate` | 0.03 | 0–0.5 | 1/cycle | model |
| `replication_error_rate` | 0.0 | 0–0.05 | 1/cycle | model (evolvable, genome stability §2.3) |
| `oxidative_mutation_sensitivity` | 0.0 | 0–0.05 | 1/cycle | model (evolvable, genome stability §2.3) |
| `checkpoint_strength` | 0.0 | 0–1 | a.u. | model (evolvable, genome stability §2.3) |
| `mutation_threshold` | 1.0e9 | 0–1.0e9 | a.u. | model (evolvable, genome stability §2.3) |
| `repair_rate_mutation_sigma` | 0.0 | 0–0.1 | a.u./cycle | model (per-cell heritable repair_rate §2.2.1) |
| `hours_per_cycle` | 0.0 | 0-240 | h/cycle | optional wall-clock mapping (§2.5) |
| `initial_within_cell_sd` | 0.0 | 0-3000 | bp | optional two-level initial spread (§2.6) |
| `shortening_rate_cv` | 0.0 | 0-1 | fraction | optional per-cell shortening heterogeneity (§2.8) |
| `senescence_softness_bp` | 0.0 | 0-2000 | bp | optional senescence hazard scale (§2.7) |
| `random_arrest_rate` | 0.0 | 0-0.5 | 1/cycle | optional length-independent arrest (§2.7) |
| `cycles` | 120 | ≥1 | cycles | run control |
| `seed` | 42 | – | – | randomness |
| `schedule` | none | 1–8 phases | – | optional protocol (§2.1) |
| `subclones` | none | ≥2 clones | – | optional sub-clone competition (§2.2) |

Evolvable genes (SDD §12): `initial_length`, `shortening_rate`,
`stress_level`, `maintenance_rate`, `repair_rate`, `senescence_threshold`,
`replication_error_rate`, `oxidative_mutation_sensitivity`,
`checkpoint_strength`, `mutation_threshold` (§2.3). The default experiment
frees only the three "culture-condition" genes.

Each candidate's fitness is now averaged over multiple simulator seeds
(`eval_seeds`, default `(1, 2, 3)`) rather than a single draw, to reduce
stochastic noise in the search; Experiments A/B/C in
`docs/EXPERIMENT_PROTOCOL.md` were recorded with a single seed (42).

### 3.1 Literature calibration (2026-09-12)

The defaults above were originally chosen as order-of-magnitude anchors, not
fitted to data. This section replaces that with an actual literature check
(via Consensus.app, human-reviewed) — same "used to choose defaults, not
fitted" status, but now with real citations behind each number instead of a
one-line hand-wave. Nothing in `schemas.py` was changed as a result: every
current default already falls inside, or close to, the ranges below.

| Parameter | Default | Literature anchor | Verdict |
|---|---|---|---|
| `initial_length` | 7500 bp | Adult blood ~6900 bp (Zheng et al., 2024, single-telomere array-FISH); fibroblast TRF (old donors) ~7000 bp (Allsopp et al., 1992) | Within the range reported in the literature; not fitted to data |
| `initial_length_sd` | 800 bp | Inter-individual leukocyte TL SD ~0.8 kb (Sabharwal et al., 2018) | Within the range reported in the literature; not fitted to data |
| `shortening_rate` | 55 bp/cycle | Fibroblasts in vitro: ~48±21 bp/division (Allsopp et al., 1992), ~50 bp (Levy et al., 1992); commonly cited range 50–100 bp, up to ~200 bp depending on cell type/method; newer in vivo estimate ~28 bp (Harris et al., 2025) | Within the range reported in the literature (mid-range of the in vitro fibroblast literature, the most relevant comparator for this model); not fitted to data |
| `stress_sensitivity` | 100 bp/cycle (0–300) | Saretzki et al. (1995): telomere loss rate rises from 90 bp/PD (normoxia) to >500 bp/PD under 40% O₂ hyperoxia — a ~410 bp/PD *excess* under an extreme stress condition; Tchirkov & Lansdorp (2003): 1.5–3.2× increase in oxidatively-stressed (ataxia-telangiectasia) fibroblasts | Directionally in line with the literature; not fitted to data. The single most extreme literature datapoint (severe hyperoxia) exceeds this parameter's 300 bp/cycle upper bound — noted as a scope limit, not corrected, since 40% O₂ is a specific extreme experimental condition rather than the chronic/moderate stress this abstract knob is meant to represent |
| `maintenance_max_gain` | 120 bp/cycle (0–300) | Cristofari & Lingner (2006): telomeres elongate up to 0.8 kb (800 bp) per population doubling under hTERT/hTR **overexpression** — an experimental extreme, not physiological telomerase activity (which the retrieved literature does not quantify as a clean bp/division rate) | Default and range are well below the overexpression extreme, i.e. meant to represent moderate/physiological maintenance rather than engineered telomerase overexpression |
| `senescence_threshold` | 3000 bp | Not a fixed universal value in the literature: the *shortest* telomere in a cell, not the mean, triggers senescence (Allsopp et al., 1995; Xu et al., 2013); short telomeres accumulate at ~1–2 kb before senescence, individual telomeres as low as 0.5–1 kb (Martens et al., 2000); TRF2 overexpression can shift the senescence setpoint from ~7 kb down to ~4 kb without accelerating senescence (Karlseder et al., 2002), showing telomere *protection state*, not length alone, governs the trigger | A single-threshold approximation (not fitted to data) of a "shortest-telomere-driven, protection-state-dependent" mechanism the model deliberately simplifies — documented here as a known simplification, not silently assumed |
| `repair_rate` | 0.20 (0–1, a.u.) | No direct bp/cycle repair-rate analog found; conceptually maps to shelterin-mediated protection and DNA-damage-response suppression at telomeres (de Lange, 2018; Denchi & de Lange, 2007) rather than a literature-quantified "repair rate" | Qualitative abstraction only — flagged as not literature-calibrated in the same numeric sense as the others |

Full citations for every source named above: **§9 References**, "Telomere
biology (§3.1 parameter calibration)".

Every "within the range reported in the literature" verdict above means only
that the default lies inside, or near, the cited ranges; none of these
parameters was fitted to data. Note also that `senescence_threshold` is a
*shortest-telomere* length on the model's own scale: it is not comparable to
a TRF (terminal restriction fragment) mean, because TRF includes subtelomeric
DNA and reports a population mean rather than the shortest telomere.

This is a calibration *check* against literature-reported ranges, not a
parameter re-fit — the model remains a deliberately abstract, coarse-grained
simulation (§1), and none of these anchors change what the model does or
does not claim (`docs/SCIENTIFIC_SCOPE.md`). The qualitative behaviour this
was originally chosen for still holds: a Hayflick-like limit of a few dozen
to ~60 divisions in the unstressed case.

### 3.2 GWAS-variant effect-size calibration check (2026-09-13)

Same status as §3.1 — a calibration *check*, not a re-fit — this time against
the human telomere-length GWAS literature, for the two parameters that
represent *inter-individual genetic variation* rather than within-cell
biophysics: `initial_length_sd` (§2's founder-population spread) and
`repair_rate`/`repair_rate_mutation_sigma` (§2.2.1's heritable trait).

| Parameter | Default | GWAS/heritability anchor | Verdict |
|---|---|---|---|
| `initial_length_sd` | 800 bp | Broad-sense heritability of leukocyte telomere length (LTL) ≈ 0.70 (Broer et al., 2013, meta-analysis of 19,713 subjects, 95% CI 0.64–0.76). Decomposing the existing 800 bp total-phenotypic-variance anchor (Sabharwal et al., 2018, §3.1) by this heritability implies a genetic-component SD of √0.70 × 800 ≈ **669 bp** and an environmental/residual SD of √0.30 × 800 ≈ **438 bp** | Same order of magnitude as the reported range, not fitted to data — 800 bp sits between the pure-genetic and pure-phenotypic estimates, as it should if it is meant to represent total founder-population spread. The model does not decompose `initial_length_sd` into a genetic vs. environmental source (there is no cross-generation inheritance model, §7) — documented as a simplification, not corrected as an error |
| `initial_length_sd` (missing-heritability context) | — | The largest telomere-length GWAS to date (Codd et al., 2021, *Nature Genetics*, UK Biobank, n = 472,174) found 197 independent variants across 138 loci (108 novel) but a common-SNP heritability of only **8.1%**, with the resulting polygenic score explaining **~5.6%** of variance — versus the ~70% twin-based estimate above (Codd et al., 2013, *Nature Genetics*'s original 7-loci discovery explained only ~1%) | Informational only, no verdict on a specific parameter: this "missing heritability" gap means telomere length genetics is highly polygenic with no single dominant locus, so there is no candidate "one gene = one model parameter" mapping even if a per-locus genetic term were ever added |
| `repair_rate` | 0.20 (0–1, a.u.) | DNA-repair/telomere-maintenance loci with GWAS hits (`RTEL1`, `PARP1`) report effect sizes as disease-risk odds ratios or telomere/single-copy (T/S) ratio shifts (e.g. `TERT` rs2736100: +0.026 T/S per C allele, ≈ 3 years' attrition-equivalent) — never a repair-*rate* quantity in units comparable to this model's unitless 0–1 knob | Reconfirms §3.1's existing verdict rather than adding a new one: qualitative conceptual mapping only, no literature-calibrated numeric target exists for this parameter |
| `repair_rate_mutation_sigma` | 0.0 (0–0.1, a.u./cycle) | Not applicable in principle, not just data-limited: GWAS effect sizes and heritability estimates quantify **germline, inter-individual** variation (fixed for an organism's lifetime), while this parameter is a **somatic, per-division drift** step within one simulated lineage — a different biological process. No GWAS study measures a per-mitosis mutation step size for a repair-related phenotype | Out of scope for this calibration exercise by construction; noted in §7 as a known simplification rather than left unaddressed |

Full citations: **§9 References**, "GWAS telomere-length calibration
(§3.2)". Net outcome, consistent with §3.1: **no defaults changed**. The one
actionable finding is a documented gap, not a numeric correction —
`initial_length_sd` conflates genetic and environmental variance sources
into a single founder-spread parameter, which this deliberately
single-generation, non-pedigreed model has no mechanism to separate (§7).

## 4. Outputs

Per cycle: mean, median, 10th percentile and minimum telomere length; mean
of each cell's shortest telomere; senescent fraction; living cells;
proliferative cells; fraction of telomeres below threshold; coefficient
of variation of lengths.

Terminal metrics (`metrics.terminal_metrics`):

* `normalized_survival` — area under the proliferative-cell curve divided
  by `carrying_capacity × cycles` (∈ [0, 1]).
* `normalized_telomere_reserve` — `(mean shortest-per-cell − threshold) /
  (initial_length − threshold)` at the final cycle, clipped to [0, 1].
* `final_senescent_fraction`, `time_to_50pct_senescence` (`inf` if never
  reached), `final_length_cv`, population sizes, `extinct`.

### 4.1 Synthetic "biological age" biomarker score

ROADMAP.md candidate feature #5 (the last of the five originally-ranked
candidate simulation features). `simulator/biomarker.py::biological_age_score`
turns a completed `SimulationResult` into ONE relatable, demo-friendly number
on a **0-100 "synthetic age index"** (0 = fully youthful reference state, 100
= fully senescent/collapsed reference state) — computed at every recorded
cycle (`BiologicalAgeScore.score_over_time`, same `(T+1,)` axis as `time`) as
well as at the end (`final_score`), so a running simulation can be watched as
an age number ticking up, not just read off a static terminal value.

**This is a pure, deterministic, post-hoc re-expression of three quantities
already named in §4 above — not a new measurement, not a new simulation
mechanism, and not anything validated against real biology.** It is computed
*after* `simulate()` finishes (`simulator/model.py::_assemble` /
`_failed_result`, a one-line attachment, not part of the per-cycle
arithmetic of §2) and never feeds back into the model, the fitness function,
or any optimizer gene space.

Formula, for every recorded cycle `t`:

```
survival_t   = cumulative AUC of proliferative_count[0..t] / (carrying_capacity · t)
               (clipped to [0, 1]; the same integrand normalized_survival
               integrates over the whole run, evaluated progressively so it
               reduces to that exact terminal value at the last cycle)
reserve_t    = clip((mean_shortest_per_cell[t] − senescence_threshold)
                     / (initial_length − senescence_threshold), 0, 1)
               (identical formula to normalized_telomere_reserve, evaluated
               at every cycle instead of only the last one)
non_senesc_t = 1 − senescent_fraction[t]           (complement of final_senescent_fraction)

vitality_t   = mean(survival_t, reserve_t, non_senesc_t)     -- equal weights
age_index_t  = 100 · (1 − vitality_t)                        -- clipped [0, 100]
```

**Equal weighting, checked against the literature (2026-09-12).** The
classic Frailty Index (Rockwood/Mitnitski) — the most widely used real
biological-age composite — is *by definition* an unweighted proportion of
accumulated deficits, so equal weighting here mirrors that convention
rather than being an arbitrary/unexplained choice. More recent literature
(regression-/feature-selection-weighted frailty indices, the
Klemera-Doubal method) shows learned weights can out-predict equal
weighting, but only by fitting against a real outcome (mortality,
functional decline) in an actual cohort — a fitting target this simulator's
own internal `survival`/`reserve`/`non_senescent` quantities have no
counterpart of. A "literature-calibrated" reweighting isn't buildable here
without inventing a fake target dataset, so equal weighting stays the
default (`simulator/biomarker.py` docstring carries the same finding).
Full citations: **§9 References**, "Age-index equal weighting (§4.1)".

An extinct culture at cycle `t` (`population_size[t] == 0`) is forced to
`age_index_t = 100` regardless of the formula above — a culture that has
ended is, by construction, at the fully senescent/collapsed end of the
scale, even though the *cumulative* survival term can still be positive from
cycles when the culture was alive. `final_score` equals `score_over_time` at
the last recorded cycle, which by construction equals the same weighted
combination of the three *terminal* metrics named in §4
(`normalized_survival`, `normalized_telomere_reserve`,
`final_senescent_fraction`) — this function invents no new underlying
measurement.

Each of the three terms is chosen because it is already a first-class,
documented output of this model (§4): survival is the strongest "still
young and dividing" signal the model has; telomere reserve is the buffer
remaining before the model's own senescence trigger; senescent fraction is
the direct population-level readout of the terminal state. Deterministic
and pure (no RNG): the same `SimulationResult` in always gives the same
score out.

**Explicitly not modelled.** This is **not** a validated biological-age
clock (e.g. an epigenetic/methylation clock), not a claim about lifespan or
disease risk, and not fit to any real dataset — a documented, transparent
arithmetic function of numbers this simulation already produced (see
`docs/SCIENTIFIC_SCOPE.md`). An invalid `SimulationResult` (`valid=False`)
never crashes or produces NaN: `biological_age_score` returns an explicitly
flagged empty score (`valid=False`, `final_score=None`,
`score_over_time=[]`) instead.

**Output.** `SimulationResult.biological_age` carries a `BiologicalAgeScore`
(`score_over_time`, `final_score`, `scale_label`, `formula_note`, `valid`);
exported in `to_json_dict()`. `formula_note`/`scale_label` are short,
machine-readable strings safe to surface verbatim as a UI caption/tooltip.

## 5. Fitness (optimisation objective)

```
fitness = w_survival    · normalized_survival
        + w_reserve     · normalized_telomere_reserve
        − w_senescence  · final_senescent_fraction
        − w_instability · clip(final_length_cv / 0.5, 0, 1)
        − w_cost        · ½ (m̄² + r̄²)          m̄, r̄ = time-averaged maintenance_rate, repair_rate
        − w_genome_instability · genomic_instability_index     (§2.3)
        + w_canalization · canalization                        (replicate-set only, see below)
```

For a constant (unscheduled) configuration `m̄ = maintenance_rate` and
`r̄ = repair_rate`, i.e. the cost is ½(maintenance² + repair²) exactly as
before; for a scheduled protocol see §2.1.

Default weights 0.40 / 0.30 / 0.20 / 0.10 / 0.30 / 0.0 / 0.0 (the last two
are `w_genome_instability` and `w_canalization`, both inert until opted
into). Invalid simulations (out-of-range parameter, non-finite state)
receive fitness −1000 and are flagged; they never compete with valid
candidates.

**Canalization** (docs/ROADMAP.md 2026-09-13 follow-up) measures the
*consistency* of a genotype's `survival` outcome across its `eval_seeds`
replicate simulations — stochastic robustness, not environmental robustness
(the G×E study, §2.2's cross-reference, covers that) and not structural
parameter robustness (Sensitivity, above, covers that):
```
cv           = std(survival_i for i in eval_seeds) / mean(survival_i for i in eval_seeds)   if mean > 0 else 0
canalization = 1 − clip(cv / 0.5, 0, 1)
```
Unlike every other term above, this is only defined for a *replicate set*,
not a single simulation — `evolution/fitness.py::compute_fitness` (one
simulation) always returns `0.0` for it; only `average_breakdowns` (which
sees every replicate) computes the real value and adds
`w_canalization · canalization` into `total`. The `0.5` scale mirrors
`instability`'s own CV scale exactly; empirically, comfortable
large-population configs show survival CV ≈ 0.7–2%, while a near-extinction
config showed CV ≈ 50%+, so this discriminates rather than degenerating to
always-1.0. A `mean == 0` replicate set (every seed consistently extinct) is
defined as `cv = 0` → `canalization = 1`: a perfectly reproducible outcome,
even a bad one, has no stochastic ambiguity. **Caveat**: `MultiObjectiveConfig`
(§5.1) defaults `eval_seeds` to a single seed `(42,)` — with only one seed,
canalization is trivially `1.0` for every genome and carries no information;
meaningful use requires widening `eval_seeds` to 2 or more.

**Fitness is an experimenter-chosen objective, not a biological truth.**
The cost term is *convex* (quadratic) so the marginal cost of an
"intervention" grows with its intensity and the optimiser has to find
"just enough" maintenance/repair instead of maxing every knob. With a
linear cost and the same weights the optimum sat in a corner
(maintenance = 1, repair = 0), which is a legitimate but uninformative
result; the convex form was chosen to make the trade-off visible.
Reducing `stress_level` is free under the default weights, which is
itself an assumption the user can change.

### 5.1 Multi-objective alternative (NSGA-II)

`evolution/multiobjective.py` optimises any two or more of the seven
components above **without weights**. Objectives and their directions:

| Objective | Direction | Definition |
|---|---|---|
| `survival` | max | normalised proliferative-cell AUC |
| `reserve` | max | normalised shortest-telomere reserve |
| `senescence` | min | final senescent fraction |
| `instability` | min | clip(final CV / 0.5, 0, 1) |
| `cost` | min | ½(m̄² + r̄²), time-averaged maintenance / repair (§2.1) |
| `genome_instability` | min | genomic instability index, fraction of surviving cells over the mutation threshold (§2.3) |
| `canalization` | max | 1 − clip(survival CV across eval_seeds / 0.5, 0, 1) — see above; trivially 1.0 with this page's own single-seed `eval_seeds` default |

NSGA-II (Deb et al., 2002): fast non-dominated sort, crowding distance,
binary tournament on (rank, crowding), (μ+λ) survival with the last front
truncated by crowding. Operators, gene domains and bound repair are shared
with the GA. Because every objective is bounded in [0, 1], the 2-D
hypervolume is computed against the fixed nadir (worst corner) and is
comparable across runs. Invalid simulations are placed at a dominated
sentinel point and never enter the front. The scalar fitness is still
reported per front member for reference only.

### 5.2 Surrogate-model active learning

`evolution/surrogate.py` is a different kind of optimizer, not a rerun of
GA/NSGA-II/random search under another name: it answers "can we reach a
comparable fitness with *fewer* real simulator evaluations by being
selective about which genome to test next?" (the standard "why not just
random search" critique, made concrete and measured).

A small random initial design (uniform over the same normalised gene space
as the GA, `GenomeSpec`) is evaluated with the real simulator. A
`sklearn.gaussian_process.GaussianProcessRegressor` (Matern kernel) is then
fit to the (genome, fitness) pairs seen so far. A Gaussian Process is used
rather than a Random Forest because the free-gene space is low-dimensional
(3-6 genes) and the real-evaluation budget is small (tens of points) — a GP
is cheap to fit at this scale and, unlike a plain regressor, gives a
calibrated predictive mean *and* uncertainty, which the acquisition
function needs. Each iteration scores a random pool of candidate genomes
with the fitted surrogate, computes **Expected Improvement** (EI) against
the best real fitness seen so far, evaluates the EI-maximising candidate
with the real simulator, and refits. Every real evaluation, its surrogate
belief beforehand (mean/std/EI), and the running best-so-far are recorded
(`ActiveLearningResult`), so calibration and convergence are both visible.

`scripts/benchmark_optimizers.py` includes this method as a fourth,
budget-matched entry alongside GA/NSGA-II/random search on the same
convergence axis (real simulator evaluations vs. best fitness so far).

## 6. Organ-on-a-chip mapping (assumption)

`adapters/chip.py` converts chip conditions to model parameters:

```
o2_stress        = clip((O2 − 0.05)/(0.21 − 0.05), 0, 1) · 0.35
exogenous        = stress_exposure · 0.55
nutrient_stress  = (1 − nutrient_state) · 0.25
flow_relief      = flow_rate · 0.15
stress_level     = clip(o2_stress + exogenous + nutrient_stress − flow_relief, 0, 1)
repair_rate      = clip(0.10 + 0.30·nutrient_state + 0.20·flow_rate, 0, 1)
cycles           = culture_days / doubling_time_days   (Sec 6.1: per-condition, not a global 1 day)
```

Coefficients are round numbers chosen to keep outputs in bounds. They are
**not calibrated to any dataset** and the Simulate page's organ-on-chip
mapper labels them as derived
simulation parameters.

`adapters/chip.py::CHIP_PRESETS` (ROADMAP.md candidate feature #3, multi-chip
comparison, 2026-09-11) adds a small set of **named, illustrative** points in
this same input space (a static-well control plus profiles loosely evoking
liver-chip/lung-chip/gut-chip/injury-model *concepts*) so several conditions
can be compared side by side on the Compare page. The names are framing
devices only — they still go through the one, unmodified mapping above, and
are not a claim of calibration to any organ's real physiology.

### 6.1 Literature check against physical chip data (2026-09-12)

Two of the mapping's numbers describe a real, measurable physical quantity
and were checked against the literature (web search, human-reviewed); the
rest (the `0.35`/`0.55`/`0.25`/`0.15`/`0.10`/`0.30`/`0.20` weights) are
**not** checkable the same way — `stress_level` and `repair_rate` are this
model's own unitless `[0, 1]` abstractions, not quantities any chip paper
reports a number for, so those remain a documented modelling choice, same as
before this check.

**Oxygen tension anchors** — the `0.05` "physioxia" reference and the chip
presets' `oxygen_tension` values hold up well:
- General physioxia (most tissues) is commonly reported as ~3–10% O₂
  (pO₂ ≈ 23–70 mmHg) — the model's `0.05` (5%) sits inside this band.
- Liver tissue pO₂ ≈ 46 mmHg ≈ 6% O₂ — matches `liver_chip_like`'s
  `oxygen_tension=0.06` closely.
- Intestinal wall pO₂ spans a steep gradient: ~6% in the vascularized
  submucosa down to <2% at the crypt–lumen interface and ~3% at the villus
  tip — `gut_chip_like`'s `oxygen_tension=0.08` is the right order of
  magnitude but on the high side of most of this range; the preset doesn't
  attempt to model the gradient itself.
- Lung alveolar pO₂ ≈ 100–110 mmHg ≈ 13–14% O₂ on the tissue/blood side —
  `lung_chip_like`'s `oxygen_tension=0.21` (atmospheric) doesn't match that
  number directly, but is defensible for a different reason: an
  air-liquid-interface lung-chip's apical epithelial surface is exposed to
  inhaled air (~21% O₂) directly, not the blood-side tissue value. Framed as
  "the air-facing side," not "lung tissue," 0.21 is reasonable; framed as
  "lung tissue pO₂," it is not — worth keeping this distinction in mind
  when reading the preset's label.

**Doubling time** — originally a single global `ASSUMED_DOUBLING_TIME_DAYS =
1.0` applied to every chip preset; the literature said this should not be
one number, so `ChipConditions` gained a per-condition `doubling_time_days`
field (2026-09-12, still defaulting to 1.0 for custom/unset conditions) and
each named preset now sets its own:
- `static_well` / `injury_stress_chip_like` → **1.0 day**. Human dermal
  fibroblasts in standard culture double in ~18–24 h — matches closely, and
  both presets are fibroblast-like in framing (no organ-specific slow
  tissue implied).
- `liver_chip_like` → **4.5 days**. Primary hepatocyte/liver-organoid
  cultures report doubling times of ~3.5–5.8 days depending on
  passage/duration; 4.5 is the midpoint of that range, not a single
  literature value.
- `gut_chip_like` → **8.0 days**. Intestinal organoids typically take
  ~7–10+ days to the next split/maturity; 8 is the middle of that range.
- `lung_chip_like` → **2.0 days**. Airway epithelial cells in their
  expansion phase report ~1–2 days per population doubling; note the
  literature also says *mature, differentiated* air-liquid-interface
  epithelium becomes far less proliferative than this once established —
  this constant represents the expansion-phase rate, not the fully
  differentiated state, which is a narrower but still real gap (unlike the
  liver/gut numbers, which have a single well-supported range).

**What changed**: `cycles = culture_days / doubling_time_days` is now
per-condition instead of a hardcoded `/ 1`. Before this fix,
`liver_chip_like`/`gut_chip_like` ran 4–8× too many simulated cell
divisions for a given `culture_days` relative to the tissue they're framed
around; the same nominal `culture_days` now produces a `cycles` count
appropriate to each preset's assumed cell type. This changes the recorded
`cycles` (and therefore population dynamics) for these two presets relative
to any run made before 2026-09-12 — a deliberate, documented behavior
change, not a silent one. `stress_level`/`repair_rate` formulas and every
other coefficient are unaffected.

Sources: **§9 References**, "Organ-on-a-chip calibration (§6.1)".

## 7. Known simplifications

* No cell-cycle arrest heterogeneity, no DNA-damage checkpoints beyond
  the single length threshold, no apoptosis of proliferative cells (except
  the optional §2.3 checkpoint, off by default), no
  crisis/ALT escape, no chromosome-specific telomere lengths, no
  asymmetric inheritance of sister-chromatid ends. The literature (§3.1)
  says the *shortest* telomere's protection state, not a fixed length
  alone, actually governs the trigger — the single scalar threshold here
  is a deliberate simplification of that.
* Stress and repair are scalar abstractions (optionally piecewise constant
  in time, §2.1 — no continuous dose–response dynamics or lag).
* Maintenance is a phenomenological gain, not a telomerase kinetic model
  (§3.1: the literature reports telomerase elongation under experimental
  overexpression, not a physiological per-division rate this could be
  fitted to).
* Passaging is state-blind random sub-sampling.
* Sub-clones (§2.2) are abstract parameter variants sharing one culture's
  environment/schedule. `repair_rate` alone can now drift heritably at the
  per-cell level (§2.2.1, mutation-selection balance) if opted into; every
  other trait (shortening_rate, maintenance_rate, stress_sensitivity) is
  still a fixed clone-level constant, not a model of mutation, drift, or
  real genetic heterogeneity — see `docs/SCIENTIFIC_SCOPE.md`.
* `initial_length_sd` conflates genetic and environmental sources of
  inter-individual variance into one founder-spread number (§3.2): the model
  is single-generation and non-pedigreed, so it has no mechanism to
  decompose "genetic" vs. "environmental" spread the way a twin study can.
  `repair_rate_mutation_sigma` (§2.2.1) is a somatic per-division drift step,
  not a germline/inter-individual quantity — the two are not interchangeable
  even though both are called "genetic variation" colloquially.

## 8. Software validation

`tests/test_simulator.py` checks: bounds, deterministic seeding,
monotone shortening without maintenance, qualitative relationships
(faster shortening → earlier senescence; more maintenance → longer
telomeres and less senescence; repair mitigates stress), capacity cap,
maintenance-weight shape, and the <1 s runtime target.
`tests/test_schedule.py` checks schedules (§2.1): validation, the phase
mapping including non-divisible `cycles`, bit-identity of unscheduled and
`K = 1` runs against pre-schedule golden output, time-averaged cost, the
per-phase genome expansion/decoding round trip, and that
`schedule_phases = 1` reproduces the pre-schedule GA run exactly.
`tests/test_subclones.py` checks sub-clone competition (§2.2): schema
validation (fraction sum, clone count, override keys/bounds), bit-identity of
an unset `subclones` config against the same golden fixture, `clone_fraction`
summing to ~1.0 of the living population at every non-extinct cycle, a
resilient-vs-fragile competition scenario where the higher-maintenance/
repair clone's share measurably increases, the extinction edge case,
composition with an active schedule, and composition with genome stability
(§2.2's "Composition with genome stability" — a clone overriding
`replication_error_rate` accumulates burden faster, a clone overriding
`checkpoint_strength`/`mutation_threshold` is removed faster than one that
doesn't, `genomic_instability_index` respects each clone's own threshold,
and the whole composition is bit-identical to the pre-2026-09-14 model when
unused).
`tests/test_repair_rate_drift.py` checks per-cell heritable `repair_rate`
(§2.2.1): bounds validation, rejection of combining it with a `repair_rate`
schedule, bit-identity of an unset (`repair_rate_mutation_sigma == 0.0`)
config against the same golden fixture, values staying within
`PARAMETER_BOUNDS` under large sigma and many divisions, measurable
diversification (`final_repair_rate_std > 0`) versus a control run with the
feature off, the extinction edge case, per-clone seeding at cycle 0, JSON
export, and pure copy-on-division in `population.py::divide`.
`tests/test_biological_age.py` checks the synthetic "biological age"
biomarker score (§4.1): a youthful configuration scores near the youthful
end and a heavily-stressed/senescent-by-end one scores near the senescent
end, the score's front-half/back-half trend over a declining-health
trajectory, `score_over_time` length matches `time`, an invalid result
returns an explicit empty/`valid=False` score rather than crashing or NaN,
an extinct culture saturates every post-extinction cycle at exactly 100,
determinism (same input twice → identical output), and the [0, 100] bound.

## 9. References

Every literature source cited anywhere in this document, grouped by which
section used it. These are calibration *checks* against reported values,
not a systematic review — see the section itself for what each source was
used to check and what the verdict was. Retrieved via Consensus.app
(peer-reviewed paper search, full bibliographic detail available) or
general web search (mixed peer-reviewed papers and technical/vendor
documentation, marked below where that distinction matters).

### Telomere biology (§3.1 parameter calibration)

Retrieved via Consensus.app.

- Allsopp, R.C. et al., 1992, *PNAS*, "Telomere length predicts replicative
  capacity of human fibroblasts" — fibroblast shortening rate, initial
  length.
- Allsopp, R.C. et al., 1995, *Experimental Cell Research* — shortest
  telomere as the senescence trigger.
- Levy, M.Z. et al., 1992, *Journal of Molecular Biology*, "Telomere
  end-replication problem and cell aging" — shortening rate.
- Harris, R.A. et al., 2025 — in vivo telomere-shortening-per-division
  estimate via sex/DKC1 dosage differences.
- Zheng, Y.-L. et al., 2024 — single-telomere array-FISH telomere length
  survey (initial length).
- Sabharwal, S. et al., 2018 — pediatric multi-tissue telomere length
  (initial length SD).
- Karlseder, J. et al., 2002, *Science* — TRF2 overexpression and the
  senescence setpoint.
- Martens, U.M. et al., 2000 — short-telomere accumulation before
  senescence.
- Xu, L. et al., 2013 — shortest telomere as the senescence determinant.
- Saretzki, G., Docke, W. & Lotze, C., 1995, *Experimental Cell Research*,
  doi:10.1006/excr.1995.1305, "Mild hyperoxia shortens telomeres and
  inhibits proliferation of fibroblasts: a model for senescence?" —
  oxidative-stress shortening-rate acceleration.
- Tchirkov, A. & Lansdorp, P.M., 2003, *Human Molecular Genetics*,
  doi:10.1093/hmg/ddg023, "Role of oxidative stress in telomere shortening
  in cultured fibroblasts from normal individuals and patients with
  ataxia-telangiectasia" — oxidative-stress shortening-rate acceleration.
- Cristofari, G. & Lingner, J., 2006, *The EMBO Journal*,
  doi:10.1038/sj.emboj.7600952, "Telomere length homeostasis requires that
  telomerase levels are limiting" — telomerase elongation-rate ceiling.
- de Lange, T., 2018, "Shelterin-Mediated Telomere Protection" — `repair_rate`
  conceptual mapping.
- Denchi, E.L. & de Lange, T., 2007, "Protection of telomeres through
  independent control of ATM and ATR by TRF2 and POT1" — `repair_rate`
  conceptual mapping.

### GWAS telomere-length calibration (§3.2)

Retrieved via general web search (peer-reviewed papers throughout).

- Codd, V. et al., 2013, *Nature Genetics*, "Identification of seven loci
  affecting mean telomere length and their association with disease" —
  first 7 telomere-length GWAS loci (`TERC`, `TERT`, `NAF1`, `OBFC1`,
  `RTEL1`, `ZNF208`, `ACYP2`), ~1% variance explained.
- Codd, V. et al., 2021, *Nature Genetics*, "Polygenic basis and biomedical
  consequences of telomere length variation" — UK Biobank (n = 472,174),
  197 variants / 138 loci, 8.1% common-SNP heritability, ~5.6% polygenic
  score variance explained.
- Broer, L. et al., 2013, *European Journal of Human Genetics*,
  "Meta-analysis of telomere length in 19,713 subjects reveals high
  heritability, stronger maternal inheritance and a paternal age effect" —
  twin-based broad-sense heritability (0.70).
- Sabharwal, S. et al., 2018 — pediatric multi-tissue telomere length
  survey, reused from §3.1 as the total-phenotypic-variance anchor for the
  genetic/environmental decomposition above.
- Xi'an Jiaotong-Liverpool University summary and PMC full-text mirrors of
  the Codd et al. 2013/2021 papers, used to cross-check the loci list and
  variance-explained figures against the primary Nature Genetics abstracts
  (paywalled in this session).
- Association of `TERC`/`OBFC1` haplotypes and leukocyte telomere length /
  coronary heart disease risk (PMC) — `TERT` rs2736100 T/S-ratio effect
  size.
- `RTEL1`/`PARP1` variant-disease-risk association studies (prostate
  cancer, PMC) — DNA-repair-locus effect sizes reported as odds ratios, not
  a repair-rate quantity.

### Organ-on-a-chip calibration (§6.1)

Retrieved via general web search (Consensus.app quota was exhausted that
session) — a mix of peer-reviewed papers and technical/vendor
documentation, marked below.

- Carreau, A. et al., 2011, *Journal of Cellular and Molecular Medicine*,
  "Why is the partial oxygen pressure of human tissues a crucial
  parameter? Small molecules and hypoxia" — general tissue physioxia range.
- Review, *American Journal of Physiology-Cell Physiology*, "Physiologic
  hypoxia and oxygen homeostasis in the healthy intestine" — intestinal
  oxygen gradient.
- Liver tissue pO₂ and lung alveolar pO₂ figures — general physiology
  reference sources returned by web search, not a single named paper.
- Sigma-Aldrich / ZenBio primary human dermal fibroblast culture protocols
  (technical/vendor documentation, not peer-reviewed) — standard fibroblast
  doubling time.
- "Expansion of human primary hepatocytes in vitro through their
  amplification as liver progenitors in a 3D organoid system," *Scientific
  Reports*, 2018 — hepatocyte/liver-organoid doubling time.
- "Drug metabolic activity is a critical cell-intrinsic determinant for
  selection of hepatocytes during long-term culture" — long-term hepatocyte
  culture doubling time.
- STEMCELL Technologies / PromoCell airway epithelial cell culture protocols
  (technical/vendor documentation, not peer-reviewed) and a PMC protocol
  paper on differentiating primary human small airway epithelial cells at
  the air-liquid interface — airway epithelial expansion-phase doubling
  time.

### Age-index equal weighting (§4.1)

Retrieved via general web search.

- "Development and external validation of the electronic frailty index 2
  using routine primary care electronic health record data," *Age and
  Ageing* (Oxford Academic) — frailty index construction/weighting
  conventions.
- "Index or illusion: The case of frailty indices in the Health and
  Retirement Study," *PLOS ONE* — frailty index equal-weighting critique.
- "Feature Selection Algorithms Enhance the Accuracy of Frailty Indexes as
  Measures of Biological Age" (PMC) — regression/feature-selection-weighted
  alternatives to equal weighting.
- "The Frailty Index Constructed Using Feature Selection Methods Is the
  Best Measure of Biological Age" (PMC) — regression/feature-selection-
  weighted alternatives to equal weighting.

### Optimisation algorithm (§5.1)

- Deb, K., Pratap, A., Agarwal, S. & Meyarivan, T., 2002, "A Fast and
  Elitist Multiobjective Genetic Algorithm: NSGA-II," *IEEE Transactions on
  Evolutionary Computation*, 6(2), 182–197 — the NSGA-II algorithm this
  codebase implements (`evolution/multiobjective.py`).
