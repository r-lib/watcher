# Runs later callbacks until cond() is TRUE or timeout (s) elapses.
wait_for_event <- function(cond, timeout = 5) {
  deadline <- Sys.time() + timeout
  repeat {
    later::run_now(0.5)
    if (cond() || Sys.time() > deadline) break
  }
  cond()
}

# Probe event delivery once per run: some machines (e.g. CRAN's macOS 13.3
# x86_64 builder) deliver no filesystem events, so skip rather than fail.
events_ok <- NULL

skip_if_events_undelivered <- function(path) {
  if (is.null(events_ok)) {
    n <- 0L
    w <- watcher(path, callback = function(.) n <<- n + 1L, latency = 0.2)
    w$start()
    Sys.sleep(1)
    probe <- file.path(path, ".watcher-probe")
    for (i in 1:20) {
      file.create(probe)
      file.remove(probe)
      later::run_now(0.25)
      if (n > 0L) break
    }
    w$stop()
    # drain in-flight probe events so they cannot short-circuit later run_now()
    wait_for_event(later::loop_empty)
    events_ok <<- n > 0L
  }
  if (!events_ok) skip("Filesystem events are not delivered on this machine")
}
