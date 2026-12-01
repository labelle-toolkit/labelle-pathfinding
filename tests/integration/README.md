# Serial endpoint preparation integration

This harness uses `labelle-engine`'s Game with its headless ECS backend and the
actual pathfinder controller. It does not recreate Game, hierarchy, revision or
controller behavior in a test double. It is separate from the library's regular
unit/spec targets so using the published pathfinder does not gain an engine
runtime dependency.

Required sibling layout:

```
labelle-core/
labelle-engine/       # release/5.1.0-rc (5.1.0-rc.1), 144b189c233e6bda55178728e71d50642578ee96
labelle-pathfinding/
```

With Zig 0.17.1, from `labelle-pathfinding`:

```
zig build test --build-file tests/integration/build.zig --summary all
```

The ordinary `zig build test spec` targets remain required. CI runs both and pins
the engine 5.1.0-rc commit supplying position revisions. Replace that pin with the
`v5.1.0-rc.1` tag once the engine prerelease is published. This suite validates the controller/engine lifecycle;
it does not measure WASM performance or replace actual-game acceptance tests.
