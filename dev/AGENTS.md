# watcher

R bindings for libfswatch, providing asynchronous, recursive filesystem
monitoring.

## Commands

``` bash
R CMD INSTALL .
R CMD build .
R CMD check watcher_*.tar.gz
```

In the R console:

``` r

devtools::test()
testthat::test_file("tests/testthat/test-watch.R")
roxygen2::roxygenize()
```

Run tests after R or native-code changes. Run `R CMD check` after
build-system or vendored-source changes.

## Architecture and Runtime Contracts

- `R/watch.R`: public
  [`watcher()`](https://watcher.r-lib.org/dev/reference/watcher.md)
  function and R6 `Watcher` class.
- `src/watcher.c`: libfswatch sessions, monitoring thread, event
  filtering, and callbacks.
- `src/init.c`: library initialization, registration, and access to
  later’s `execLaterNative2`.
- Monitoring runs on a detached pthread. Never call R’s API from that
  thread; schedule R callbacks with `execLaterNative2`. They run when R
  is idle or via
  [`later::run_now()`](https://later.r-lib.org/reference/run_now.html).
- The external-pointer finalizer stops and destroys the native session.
  Preserve this cleanup and all native memory ownership when changing
  callback code.
- Watching is recursive on every platform. Report only Created, Updated,
  Removed, and Renamed events; deduplicate paths per callback, keeping
  their first occurrence. A `NULL` callback prints paths to stdout.

## Native Build

- Bundled libfswatch sources compile directly into the package shared
  object; do not introduce cmake, a static archive, or a separate
  library.
- Unix `configure` uses a linkable system libfswatch when available and
  otherwise builds the bundled sources. Set `WATCHER_LIBS` to force the
  bundled build. Test both configurations when changing this logic.
- `configure` and `configure.ucrt` generate `src/Makevars` and
  `src/Makevars.ucrt`; do not edit those outputs.
- `tools/update_libfswatch.sh` owns the vendored tree,
  `libfswatch_config.h`, `tools/fsw_objects_posix.list`, and
  `src/Makevars.in`, `src/Makevars.win`, and `src/Makevars.ucrt.in`.
  Change the generator rather than its outputs.
- Keep Makevars portable: explicit per-object compile rules, no GNU-make
  extensions, and `all` as the first target. POSIX and Windows object
  lists differ because Windows sources include `<windows.h>`.
- `src/link.cpp` intentionally forces linking with the C++ linker.
- Bundled libfswatch requires C++17 for `std::filesystem`, hence R \>=
  3.5. Emit `CXX_STD = CXX17` only for R \< 4.3; newer R defaults to
  C++17 and CRAN flags a redundant specification.
- Preserve platform-specific linking: the `-latomic` probe, macOS
  CoreServices, and `-lstdc++fs` for legacy Windows. Windows always
  builds bundled libfswatch; `Biarch: true` supports legacy i386/x64
  builds.

## Vendored libfswatch

- Re-vendor with `tools/update_libfswatch.sh [version/commit/tag]`; it
  applies `tools/patch_libfswatch.sh` and regenerates the build files.
- Keep local patches idempotent and documented in the patch script
  rather than duplicating their details here.
- Preserve monitor self-guards, disabled libfswatch stdout/stderr/cerr
  logging (required by R CMD check), and default event bubbling. The
  hand-maintained config header selects features using compiler platform
  macros, not host probing.

## Event Tests

Filesystem events are asynchronous and platform-dependent. Use
[`later::run_now()`](https://later.r-lib.org/reference/run_now.html),
`wait_for_event()`, and `skip_if_events_undelivered()` from
`tests/testthat/helper-events.R`; do not replace the delivery probe with
unconditional event assertions.
