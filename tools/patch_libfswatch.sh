#!/bin/bash

# Apply watcher's local patches to the vendored libfswatch sources.
#
# Usage: ./tools/patch_libfswatch.sh [LIBFSWATCH_SRC_DIR]
#
#   LIBFSWATCH_SRC_DIR defaults to the package's vendored tree
#   (src/fswatch/libfswatch/src/libfswatch). update_libfswatch.sh passes the
#   staging tree instead.
#
# Every patch is IDEMPOTENT: running this on already-patched sources is a no-op.
# The patches are:
#   1. string_utils.cpp body removal - after patch 3's logging neutering,
#      string_from_format()/vstring_from_format() are referenced only by two
#      regex-error exception messages in monitor.cpp, which watcher can never
#      reach (it adds only event-flag filters, never text filters). Replace
#      those call sites with a static message (1a) and empty string_utils.cpp
#      to an include-only TU (1b). Also resolves a GCC 16 -Warray-bounds false
#      positive against the upstream vector<char>::resize implementation, which
#      R CMD check reports as a significant warning.
#   2. Monitor self-guards - wrap fsevents/inotify/fanotify monitor bodies in
#      their platform #ifdef so they compile to empty objects on the wrong OS
#      (kqueue/fen/windows monitors already self-guard upstream).
#   3. Logging neutering - libfswatch's diagnostics must not write to
#      stdout/stderr from compiled code (R CMD check 'compiled code' policy).
#      watcher never enables libfswatch verbose logging, so this is a no-op in
#      normal use. Neutering removes the printf/stdout/stderr/cerr symbols that
#      would otherwise be flagged when libfswatch is compiled into watcher.so.
#   4. Bubble events by default - flip the monitor's bubble_events default to
#      true. watcher surfaces only event paths to R, so duplicate same-path
#      events within one latency window carry no information (r-lib/watcher#55).
#      The C API does not expose set_bubble_events(); the vendored library is
#      compiled solely for watcher, so flipping the default is safe.
#   5. Portable kqueue timespec - replace the Darwin-only __darwin_time_t cast
#      with time_t so the kqueue monitor compiles on non-macOS BSD systems
#      (r-lib/watcher#62).

set -e

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
LIBFSW_SRC="${1:-$SCRIPT_DIR/../src/fswatch/libfswatch/src/libfswatch}"

if [ ! -d "$LIBFSW_SRC" ]; then
  echo "Error: libfswatch source dir not found: $LIBFSW_SRC" >&2
  exit 1
fi

# Wrap a monitor source body in #ifdef <macro> ... #endif so it compiles to an
# empty object on platforms that lack the feature. Idempotent and portable.
add_guard() {
  file=$1; macro=$2
  if grep -q "WATCHER guard $macro" "$file" 2>/dev/null; then
    echo -e "${GREEN}  ✓ self-guard $macro already present${NC}"; return 0
  fi
  awk -v m="$macro" '
    { print }
    $0 == "#include <libfswatch/libfswatch_config.h>" && !done {
      print ""
      print "#ifdef " m
      done = 1
    }
    END { print ""; print "#endif  /* WATCHER guard " m " */" }
  ' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
  echo -e "${GREEN}  ✓ self-guard $macro applied${NC}"
}

# --- Patch 1a: static regex-error messages in monitor.cpp --------------------
# watcher never adds text filters (only event-flag filters), so the regex-error
# exceptions in add_filter()/add_prune_filter() are unreachable. Replace their
# string_from_format() messages with a static string so string_utils.cpp can be
# emptied (patch 1b).
MON_CPP="$LIBFSW_SRC/c++/monitor.cpp"
if grep -q 'compilation of a filter regex' "$MON_CPP" 2>/dev/null; then
  echo -e "${GREEN}  ✓ monitor.cpp regex-error messages already static${NC}"
else
  perl -0777 -pi -e 's/        string_utils::string_from_format\(\n          _\("An error occurred during the compilation of %s"\),\n          filter\.text\.c_str\(\)\),/        _("An error occurred during the compilation of a filter regex"),/g' "$MON_CPP"
  if grep -q 'filter\.text\.c_str()' "$MON_CPP"; then
    echo "Error: failed to patch string_from_format call sites in $MON_CPP" >&2
    exit 1
  fi
  echo -e "${GREEN}  ✓ monitor.cpp regex-error messages made static${NC}"
fi

# --- Patch 1b: empty string_utils.cpp bodies (dead code) ---------------------
# After patch 3's logging neutering and patch 1a, nothing references
# string_from_format()/vstring_from_format(): empty the TU. The object stays in
# the build, compiling empty like the self-guarded monitors. This also resolves
# the GCC 16 -Warray-bounds false positive against the upstream
# vector<char>::resize implementation, which R CMD check reports as a
# significant warning.
STRING_UTILS="$LIBFSW_SRC/c++/string/string_utils.cpp"
if grep -q 'watcher: bodies removed' "$STRING_UTILS" 2>/dev/null; then
  echo -e "${GREEN}  ✓ string_utils.cpp bodies already removed${NC}"
else
  # Preserve the upstream licence header (everything before the first #include).
  HEADER=$(awk '/^#include/{exit} {print}' "$STRING_UTILS")
  {
    printf '%s\n' "$HEADER"
    cat <<'EOF'
/* watcher: bodies removed as dead code. Logging is neutered, and the only
 * other callers (regex-error paths in monitor.cpp) are unreachable in watcher.
 * Also sidesteps a GCC 16 -Warray-bounds false positive.
 * See tools/patch_libfswatch.sh. */
#include "string_utils.hpp"
EOF
  } > "$STRING_UTILS.tmp" && mv "$STRING_UTILS.tmp" "$STRING_UTILS"
  echo -e "${GREEN}  ✓ string_utils.cpp bodies removed${NC}"
fi

# --- Patch 2: self-guard the three non-self-guarding monitors ----------------
add_guard "$LIBFSW_SRC/c++/fsevents_monitor.cpp" HAVE_FSEVENTS_FSEVENTSTREAMSETDISPATCHQUEUE
add_guard "$LIBFSW_SRC/c++/inotify_monitor.cpp"  HAVE_INOTIFY_MONITOR
add_guard "$LIBFSW_SRC/c++/fanotify_monitor.cpp" HAVE_FANOTIFY

# --- Patch 3a: neuter the FSW_*LOG* macros (they expand `stderr` inline) ------
LOG_H="$LIBFSW_SRC/c/libfswatch_log.h"
if grep -q 'fsw_flogf(stderr' "$LOG_H" 2>/dev/null; then
  perl -pi -e 's/^(#  define FSW_[A-Z]+\([^)]*\))\s+.*$/$1 ((void)0)/' "$LOG_H"
  echo -e "${GREEN}  ✓ FSW_*LOG* macros neutered${NC}"
else
  echo -e "${GREEN}  ✓ FSW_*LOG* macros already neutered${NC}"
fi

# --- Patch 3b: empty the fsw_log* function bodies ----------------------------
LOG_CPP="$LIBFSW_SRC/c/libfswatch_log.cpp"
if grep -q 'watcher: logging neutered' "$LOG_CPP" 2>/dev/null; then
  echo -e "${GREEN}  ✓ libfswatch_log.cpp already neutered${NC}"
else
  # Preserve the upstream licence header (everything before the first #include).
  HEADER=$(awk '/^#include/{exit} {print}' "$LOG_CPP")
  {
    printf '%s\n' "$HEADER"
    cat <<'EOF'
/* watcher: logging neutered. libfswatch's diagnostics must not write to
 * stdout/stderr from compiled code; watcher never enables verbose logging,
 * so these are no-ops in normal use. See tools/patch_libfswatch.sh. */
#include "libfswatch_log.h"

void fsw_log(const char *) {}
void fsw_flog(FILE *, const char *) {}
void fsw_logf(const char *, ...) {}
void fsw_flogf(FILE *, const char *, ...) {}
void fsw_log_perror(const char *) {}
void fsw_logf_perror(const char *, ...) {}
EOF
  } > "$LOG_CPP.tmp" && mv "$LOG_CPP.tmp" "$LOG_CPP"
  echo -e "${GREEN}  ✓ libfswatch_log.cpp bodies emptied${NC}"
fi

# --- Patch 3c: drop the lone std::cerr in fsevents_monitor.cpp ---------------
FSEVENTS="$LIBFSW_SRC/c++/fsevents_monitor.cpp"
if grep -q 'std::cerr << "Warning: Failed to convert CFStringRef' "$FSEVENTS" 2>/dev/null; then
  perl -ni -e 'print unless /std::cerr << "Warning: Failed to convert CFStringRef/' "$FSEVENTS"
  echo -e "${GREEN}  ✓ fsevents_monitor.cpp std::cerr removed${NC}"
else
  echo -e "${GREEN}  ✓ fsevents_monitor.cpp std::cerr already removed${NC}"
fi

# --- Patch 3d: drop the Windows-only stderr/cerr diagnostics -----------------
# These compile only on Windows (so they escape the POSIX checks); same policy
# as 3a-3c. perror() is left as-is throughout -- R's compiled-code check does
# not flag it. Each write is the lone statement in a braced block, so removing
# the line leaves valid code (an empty else / a bare return false).
WIN_DCE="$LIBFSW_SRC/c++/windows/win_directory_change_event.cpp"
if grep -q 'cerr << _("File name unexpectedly empty' "$WIN_DCE" 2>/dev/null; then
  perl -ni -e 'print unless /cerr << _\("File name unexpectedly empty/' "$WIN_DCE"
  echo -e "${GREEN}  ✓ win_directory_change_event.cpp cerr removed${NC}"
else
  echo -e "${GREEN}  ✓ win_directory_change_event.cpp cerr already removed${NC}"
fi

WIN_MON="$LIBFSW_SRC/c++/windows_monitor.cpp"
if grep -q 'fprintf(stderr, _("Invalid handle when opening' "$WIN_MON" 2>/dev/null; then
  perl -ni -e 'print unless /fprintf\(stderr, _\("Invalid handle when opening/' "$WIN_MON"
  echo -e "${GREEN}  ✓ windows_monitor.cpp fprintf(stderr) removed${NC}"
else
  echo -e "${GREEN}  ✓ windows_monitor.cpp fprintf(stderr) already removed${NC}"
fi

# --- Patch 4: enable event bubbling by default --------------------------------
# watcher surfaces only event paths to R, so duplicate same-path events within
# one latency window carry no information (r-lib/watcher#55). The C API does
# not expose set_bubble_events(); as the vendored library is compiled solely
# for watcher, flip the monitor default instead.
MON_HPP="$LIBFSW_SRC/c++/monitor.hpp"
if grep -q 'bool bubble_events = true;' "$MON_HPP" 2>/dev/null; then
  echo -e "${GREEN}  ✓ bubble_events default already enabled${NC}"
else
  sed -i.bak 's|bool bubble_events = false;|bool bubble_events = true;|' "$MON_HPP"
  rm -f "$MON_HPP.bak"
  if ! grep -q 'bool bubble_events = true;' "$MON_HPP"; then
    echo "Error: failed to enable bubble_events in $MON_HPP" >&2
    exit 1
  fi
  echo -e "${GREEN}  ✓ bubble_events default enabled${NC}"
fi

# --- Patch 5: use portable time_t for the kqueue timeout ----------------------
# __darwin_time_t is private to Darwin. POSIX specifies timespec::tv_sec as
# time_t, which is available on macOS and the other kqueue platforms.
KQUEUE_CPP="$LIBFSW_SRC/c++/kqueue_monitor.cpp"
if grep -q 'ts.tv_sec = static_cast<time_t>(seconds);' "$KQUEUE_CPP" 2>/dev/null; then
  echo -e "${GREEN}  ✓ kqueue timespec type already portable${NC}"
else
  sed -i.bak 's|ts.tv_sec = static_cast<__darwin_time_t>(seconds);|ts.tv_sec = static_cast<time_t>(seconds);|' "$KQUEUE_CPP"
  rm -f "$KQUEUE_CPP.bak"
  if ! grep -q 'ts.tv_sec = static_cast<time_t>(seconds);' "$KQUEUE_CPP"; then
    echo "Error: failed to use time_t for kqueue timespec in $KQUEUE_CPP" >&2
    exit 1
  fi
  echo -e "${GREEN}  ✓ kqueue timespec type made portable${NC}"
fi
