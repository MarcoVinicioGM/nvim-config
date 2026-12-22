# Test Fixtures

Synthetic, metadata-only fixtures for the offline `nvim -l tests/run.lua` runner.
No user data, secrets, or real repository code lives here.

- `study_root/`: minimal project root with `.coach-study` marker and a fictional `Shipment` sample.
- `Shipment/`: synthetic .NET 8 xUnit fixture for copying & identity contrasts (`w01`/`w03`) — reference by-value vs `ref`, struct copy with mutable `List<int>`, and equal starting values vs two aliases (fresh setup per case, asserting both variables).
- `Disposal/`: synthetic .NET 8 xUnit fixture for resource ownership & disposal contrasts (`w04`) + exact positive and negative fixtures for `CA2000` (owned local vs borrowed parameter, factory transfer, IDE0063 block `using`, custom `.Result`) and `CA1001` (owned disposable field vs borrowed field).
- `Dispatch/`: synthetic .NET 8 xUnit fixture for dispatch contrasts (`w03`) + exact positive and negative fixtures for `CS0108` and `CS0114` (accidental hiding vs `virtual`/`override`, intentional `new` hiding, and non-method field hiding negative case).
- `Bounds/`: synthetic .NET 8 xUnit fixture for runtime checks & bounds debugger drill (`w02`) — in-range null element (`NullReferenceException`) vs `index == Length` (`IndexOutOfRangeException`) vs valid loop.
- `sample_events.json`: synthetic v1 metadata-only event payload.
