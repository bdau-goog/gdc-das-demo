# Expected Detection Coverage Results

This document defines the exact expected execution order and expected database payload results when running `./system-tests/verify-detection-coverage.sh`.

## Execution Logic

The script tests all 5 event types across the well network. It enforces the system's strict architectural physics rules:
1. **Regional Events** (`microseismic_regional`) map their `source_well_id` to `FIELD` regardless of the well used to trigger them.
2. **Leaks** (`surface_casing_leak`, `aquifer_breach`, `packer_bypass`) are physically impossible on monitoring wells, so those combinations are intentionally skipped by the test loop.

## Expected Sequence & DB Assertions

There are **33 total events** triggered in the following exact sequence. Each event MUST appear in the Cloud SQL `hot_events` table with the corresponding `event_type`, `status` (`RESOLVED`), and `source_well_id`.

### Injection Wells (All 5 Types Valid)

**INJ-01**
1. `microseismic_local` on `INJ-01`
2. `microseismic_regional` (DB target: `FIELD`)
3. `surface_casing_leak` on `INJ-01`
4. `aquifer_breach` on `INJ-01`
5. `packer_bypass` on `INJ-01`

**INJ-02**
6. `microseismic_local` on `INJ-02`
7. `microseismic_regional` (DB target: `FIELD`)
8. `surface_casing_leak` on `INJ-02`
9. `aquifer_breach` on `INJ-02`
10. `packer_bypass` on `INJ-02`

**INJ-03**
11. `microseismic_local` on `INJ-03`
12. `microseismic_regional` (DB target: `FIELD`)
13. `surface_casing_leak` on `INJ-03`
14. `aquifer_breach` on `INJ-03`
15. `packer_bypass` on `INJ-03`

### Monitoring Wells (Seismic Only)

**MON-01**
16. `microseismic_local` on `MON-01`
17. `microseismic_regional` (DB target: `FIELD`)

**MON-02**
18. `microseismic_local` on `MON-02`
19. `microseismic_regional` (DB target: `FIELD`)

**MON-03**
20. `microseismic_local` on `MON-03`
21. `microseismic_regional` (DB target: `FIELD`)

**MON-04**
22. `microseismic_local` on `MON-04`
23. `microseismic_regional` (DB target: `FIELD`)

**MON-05**
24. `microseismic_local` on `MON-05`
25. `microseismic_regional` (DB target: `FIELD`)

**MON-06**
26. `microseismic_local` on `MON-06`
27. `microseismic_regional` (DB target: `FIELD`)

**MON-07**
28. `microseismic_local` on `MON-07`
29. `microseismic_regional` (DB target: `FIELD`)

**MON-08**
30. `microseismic_local` on `MON-08`
31. `microseismic_regional` (DB target: `FIELD`)

**MON-09**
32. `microseismic_local` on `MON-09`
33. `microseismic_regional` (DB target: `FIELD`)

## Expected Logs (Data Reduction & Classification)

When reviewing the `gdc/go-analyzer` logs during this test run, two key architectural behaviors must be observed:

1. **Edge Data Reduction:** You should see logs like `Published 2 (reduced from 61) EventMaster records to Storage Queue`. This proves the analyzer is successfully batching state updates to prevent saturating the VPN link to Cloud SQL.
2. **Spatial Classification Overrides:** During the leak injections, the system may initially log a `CATEGORY CROSSING: packer_bypass -> microseismic_local (Wells: 2)`. This proves the physics engine is working: a leak is defined as a single-well phenomenon; if wave propagation hits a second well, the analyzer correctly overrides the classification to a microseismic burst.
