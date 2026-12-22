# Test Fixtures

Synthetic, metadata-only fixtures for the offline `nvim -l tests/run.lua` runner.
No user data, secrets, or real repository code lives here.

- `study_root/`: minimal project root with `.coach-study` marker and a fictional `Shipment` sample.
- `Shipment/`: synthetic .NET 8 xUnit fixture for the P08 reference-copy / `ref` / struct-with-mutable-list predictive exercise (fresh setup per case, asserting both variables in every case).
- `sample_events.json`: synthetic v1 metadata-only event payload.
