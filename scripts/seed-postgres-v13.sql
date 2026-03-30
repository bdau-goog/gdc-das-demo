-- Seed Data for V13 Postgres Well Definitions
-- Well IDs updated to canonical IBDP names (v2026.1):
--   CCS1 (was INJ-01), CCS2 (was INJ-02), CCS5 (was INJ-03)
--   VW1  (was MON-01), VW2  (was MON-02), VW4  (was MON-03), VW5  (was MON-04)
--   GM1  (was MON-09)
--   MON-05, MON-06, MON-07, MON-08 retain logical IDs (no IBDP short name)
--
-- Science corrections applied vs previous seed:
--   CO2 capacities: 500/450/475 -> 2740/3013/3050 t/day (real IBDP permit values)
--   CCS5 injection_zone: Primary -> Lower Mt. Simon (Maroa Extension target zone)
--   MON-05/06 formation: Maquoketa Shale -> Ironton-Galesville / Eau Claire Formation
--   MON-05/06 monitoring_depth_m: 1500.0 -> 1524.0 (5,000 ft EPA AOR threshold)
--   MON-07/08 monitoring_depth_m: 200.0 -> 33.5 m (real Mahomet Aquifer depth, ISGS)
--   GM1 (was MON-09) formation: Mt. Simon Sandstone -> Precambrian Basement
--   GM1 monitoring_depth_m: 2129.6 -> 2240.0 m (full fiber to basement)
--   MON-06 lat corrected: 39.879383 -> 39.864383
--   VW5  lat corrected:   39.868479 -> 39.863479

DELETE FROM well_definitions;

INSERT INTO well_definitions (well_id, well_type, location, zones)
VALUES
  -- INJECTION WELLS
  ('CCS1', 'injection', '{"lat": 39.876963, "lon": -88.893410}',
   '{"formation": "Mt. Simon Sandstone", "injection_zone": "Primary Reservoir", "total_depth_m": 2205.5, "monitoring_depth_m": 2149.4, "co2_capacity_tons_day": 2740}'),

  ('CCS2', 'injection', '{"lat": 39.871565, "lon": -88.902800}',
   '{"formation": "Mt. Simon Sandstone", "injection_zone": "Primary Reservoir", "total_depth_m": 2210.0, "monitoring_depth_m": 2150.0, "co2_capacity_tons_day": 3013}'),

  ('CCS5', 'injection', '{"lat": 39.867974, "lon": -88.888729}',
   '{"formation": "Mt. Simon Sandstone", "injection_zone": "Lower Mt. Simon", "total_depth_m": 2200.0, "monitoring_depth_m": 2145.0, "co2_capacity_tons_day": 3050}'),

  -- DEEP MONITORING (Mt. Simon Reservoir)
  ('VW1', 'monitoring', '{"lat": 39.876963, "lon": -88.899266}',
   '{"formation": "Mt. Simon Sandstone", "purpose": "Plume monitoring", "total_depth_m": 2160.0, "monitoring_depth_m": 2149.4}'),

  ('VW2', 'monitoring', '{"lat": 39.876963, "lon": -88.887554}',
   '{"formation": "Mt. Simon Sandstone", "purpose": "Plume monitoring", "total_depth_m": 2160.0, "monitoring_depth_m": 2149.4}'),

  ('VW4', 'monitoring', '{"lat": 39.885952, "lon": -88.893410}',
   '{"formation": "Mt. Simon Sandstone", "purpose": "Extension monitoring (Maroa North)", "total_depth_m": 2140.0, "monitoring_depth_m": 2129.6}'),

  ('VW5', 'monitoring', '{"lat": 39.863479, "lon": -88.893410}',
   '{"formation": "Mt. Simon Sandstone", "purpose": "Extension monitoring (Maroa South)", "total_depth_m": 2140.0, "monitoring_depth_m": 2129.6}'),

  -- INTEGRITY MONITORING (Seal & Caprock Surveillance)
  -- 1524.0 m = 5,000 ft — EPA Class VI AOR corrective action trigger depth (40 CFR §146)
  ('MON-05', 'monitoring', '{"lat": 39.889543, "lon": -88.876952}',
   '{"formation": "Ironton-Galesville", "purpose": "Unauthorized zone fluid migration detection", "total_depth_m": 1550.0, "monitoring_depth_m": 1524.0}'),

  ('MON-06', 'monitoring', '{"lat": 39.864383, "lon": -88.909868}',
   '{"formation": "Eau Claire Formation", "purpose": "Primary seal (caprock) integrity", "total_depth_m": 1550.0, "monitoring_depth_m": 1524.0}'),

  -- SHALLOW MONITORING (Mahomet Aquifer — public drinking water supply)
  -- 33.5 m = real Mahomet Aquifer depth at Decatur (ISGS Well Database)
  ('MON-07', 'monitoring', '{"lat": 39.883258, "lon": -88.901684}',
   '{"formation": "Glacial Drift (Mahomet Aquifer)", "purpose": "Public water supply protection", "total_depth_m": 110.0, "monitoring_depth_m": 33.5}'),

  ('MON-08', 'monitoring', '{"lat": 39.870668, "lon": -88.885136}',
   '{"formation": "Glacial Drift (Mahomet Aquifer)", "purpose": "Public water supply protection", "total_depth_m": 110.0, "monitoring_depth_m": 33.5}'),

  -- GEOPHYSICAL BASELINE (Full-fiber to Precambrian Basement)
  ('GM1', 'monitoring', '{"lat": 39.901908, "lon": -88.893410}',
   '{"formation": "Precambrian Basement", "purpose": "Induced seismicity monitoring (regional baseline)", "total_depth_m": 2250.0, "monitoring_depth_m": 2240.0}');
