#!/usr/bin/env bash
# Load package + grovel (runs cffi-grovel) and copy processed Lisp into grovel/<os>-<arch>/.
# Usage: ./scripts/stage-grovel.sh event-backend-libuv
# Env: TARGET_ARCH (amd64|arm64, default: host). Cross (macOS): GROVEL_SBCL = an
#      SBCL of that arch (x86_64 under Rosetta), run with its own fasl cache.
# Loads event-protocol via cl-repository-client (OCI), not sibling checkout /
# fragile CL_SOURCE_REGISTRY path discovery (Windows).
# Client tree: $CL_REPOSITORY_DEST (setup-lisp / setup-client), else .cl-repository/
# beside this repo. The whole tree: the client needs its bundled deps (ironclad).
# CL_REPOSITORY_CLIENT_DIR is only the cl-oci dir in client 0.27.77+.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SYS="${1:?system name}"

if [[ -z "${EVENT_PROTOCOL_UV_INCLUDE:-}" && -f "$ROOT/build/event-protocol-uv-include" ]]; then
  export EVENT_PROTOCOL_UV_INCLUDE="$(cat "$ROOT/build/event-protocol-uv-include")"
fi

# MinGW treats \ as escape in -I flags; normalize to forward slashes.
if [[ -n "${EVENT_PROTOCOL_UV_INCLUDE:-}" ]]; then
  if command -v cygpath >/dev/null 2>&1; then
    export EVENT_PROTOCOL_UV_INCLUDE="$(cygpath -m "$EVENT_PROTOCOL_UV_INCLUDE")"
  fi
  export EVENT_PROTOCOL_UV_INCLUDE="${EVENT_PROTOCOL_UV_INCLUDE//\\//}"
fi

uname_s="$(uname -s)"
uname_m="$(uname -m)"
case "$uname_s" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  MINGW*|MSYS*|CYGWIN*) os=windows ;;
  *) echo "unsupported OS: $uname_s" >&2; exit 1 ;;
esac
case "$uname_m" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo "unsupported arch: $uname_m" >&2; exit 1 ;;
esac
if [[ -n "${TARGET_ARCH:-}" && "$TARGET_ARCH" != "$arch" ]]; then
  # Grovel output must come from a Lisp of the target arch (#36).
  [[ "$os" == darwin ]] || { echo "TARGET_ARCH=$TARGET_ARCH: cross only on macOS" >&2; exit 1; }
  [[ -n "${GROVEL_SBCL:-}" ]] || { echo "TARGET_ARCH=$TARGET_ARCH needs GROVEL_SBCL (an SBCL of that arch)" >&2; exit 1; }
  if [[ "$arch" == arm64 && "$TARGET_ARCH" == amd64 ]]; then
    # Under Rosetta the x86_64 xcrun shim cannot load the arm64-only
    # CommandLineTools: run the native clang and target x86_64.
    mkdir -p "$ROOT/build"
    cross_cc="$ROOT/build/cc-darwin-amd64"
    printf '#!/bin/sh\nexec arch -arm64 /usr/bin/clang -arch x86_64 "$@"\n' >"$cross_cc"
    chmod +x "$cross_cc"
    export CC="$cross_cc"
  fi
  arch="$TARGET_ARCH"
fi
if [[ -n "${GROVEL_SBCL:-}" ]]; then
  # Own fasl cache: never pick up another arch's processed grovel file.
  export XDG_CACHE_HOME="$ROOT/build/grovel-cache-${os}-${arch}"
  mkdir -p "$XDG_CACHE_HOME"
fi

DEST="$ROOT/grovel/${os}-${arch}"
mkdir -p "$DEST"

export HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-}"
if [[ -z "${HOMEBREW_PREFIX}" && -d /opt/homebrew ]]; then
  export HOMEBREW_PREFIX=/opt/homebrew
fi

# SBCL on Windows needs drive paths; Git Bash gives /d/...
lisp_path() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$p"
  else
    printf '%s' "$p"
  fi
}
msys_path() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -u "$p"
  else
    printf '%s' "$p"
  fi
}
LISP_ROOT="$(lisp_path "$ROOT")"

# ASDF on Windows splits CL_SOURCE_REGISTRY on ';' (':' splits D:).
# Always rebuild on Windows — inherited GITHUB_ENV may be colon-joined
# msys+D: paths that ASDF treats as one dead entry.
CLIENT_TREE="${CL_REPOSITORY_DEST:-$ROOT/.cl-repository}"
case "$CLIENT_TREE" in
  [A-Za-z]:*|/*) ;;
  *) CLIENT_TREE="$ROOT/$CLIENT_TREE" ;;
esac
# Prefer this checkout + cl-repository client; cl-repo registers its install tree.
if command -v cygpath >/dev/null 2>&1; then
  export CL_SOURCE_REGISTRY="$(lisp_path "$ROOT")//;$(lisp_path "$CLIENT_TREE")//;"
else
  export CL_SOURCE_REGISTRY="$(msys_path "$ROOT")//:$(msys_path "$CLIENT_TREE")//:${CL_SOURCE_REGISTRY:-}"
fi

# Stage only package + grovel — ffi/backend are irrelevant for cffi-grovel-output.
STAGE_LISP="$(mktemp "${TMPDIR:-/tmp}/stage-grovel.XXXXXX")"
cleanup_stage_lisp() { rm -f "$STAGE_LISP"; }
trap cleanup_stage_lisp EXIT
cat >"$STAGE_LISP" <<EOF
(require :asdf)
(setf *debugger-hook*
      (lambda (c h)
        (declare (ignore h))
        (format *error-output* "~&UNHANDLED: ~A~%" c)
        (uiop:quit 1)))
(setf asdf:*compile-file-failure-behaviour* :warn)
(asdf:load-system "cl-repository-client")
(cl-repo:add-registry "https://ghcr.io" :namespace "egao1980/cl-systems"
                      :priority :prepend)
;; event-protocol from OCI (newest tag) — do not rely on sibling / registry paths.
(cl-repo:load-system "event-protocol")
(unless (asdf:component-loaded-p "event-protocol")
  (error "cl-repo: event-protocol did not load"))
(handler-case
    (cl-repo:load-system "cffi"
                         :sources '(("babel" :ql)
                                    ("trivial-features" :ql)
                                    ("cl-unicode" :ql)))
  (error ()
    (uiop:symbol-call :ql :quickload "cffi" :silent t)))
(unless (asdf:find-system "cffi-grovel" nil)
  (uiop:symbol-call :ql :quickload "cffi-grovel" :silent t))
(asdf:load-system "cffi-grovel")
(asdf:load-asd #p"${LISP_ROOT}/${SYS}.asd")
(let* ((sys (asdf:find-system "${SYS}" nil))
       (pkg (and sys (asdf:find-component sys "package")))
       (grovel (and sys (or (asdf:find-component sys "grovel")
                            (asdf:find-component sys "grovel-cached")))))
  (unless (and pkg grovel)
    (error "missing package/grovel components in ~A" "${SYS}"))
  (asdf:operate 'asdf:load-op pkg)
  (asdf:operate 'asdf:load-op grovel))
(format t "GROVEL-STAGED~%")
EOF
LISP_STAGE="$(lisp_path "$STAGE_LISP")"

run_lisp() {
  local load_form="(load #p\"${LISP_STAGE}\")"
  if [[ -n "${GROVEL_SBCL:-}" ]]; then
    "$GROVEL_SBCL" --non-interactive --no-userinit --load "$LISP_STAGE"
    return
  fi
  if command -v ros >/dev/null 2>&1; then
    ros -e "$load_form" -q
  else
    sbcl --non-interactive --load "$LISP_STAGE"
  fi
}

# Restore grovel-cache if a prior run was interrupted after hiding it.
HIDDEN="$ROOT/.grovel-cache.staging-hidden"
if [[ -d "$HIDDEN" ]]; then
  if [[ -d "$HIDDEN/grovel-cache" ]]; then
    rm -rf "$ROOT/grovel-cache"
    mv "$HIDDEN/grovel-cache" "$ROOT/grovel-cache"
    rm -rf "$HIDDEN"
  elif [[ ! -d "$ROOT/grovel-cache" ]]; then
    mv "$HIDDEN" "$ROOT/grovel-cache"
  else
    rm -rf "$HIDDEN"
  fi
fi

# Hide grovel-cache so ASD runs grovel instead of reusing stale cached output.
if [[ -d "$ROOT/grovel-cache" ]]; then
  mv "$ROOT/grovel-cache" "$ROOT/.grovel-cache.staging-hidden"
  restore_grovel_cache() {
    cleanup_stage_lisp
    if [[ -d "$ROOT/.grovel-cache.staging-hidden" ]]; then
      mv "$ROOT/.grovel-cache.staging-hidden" "$ROOT/grovel-cache"
    fi
  }
  trap restore_grovel_cache EXIT
fi

LOG="$(mktemp)"
find_processed() {
  local root="$1"
  [[ -d "$root" ]] || return 0
  find "$root" -path "*${SYS}*/grovel.processed-grovel-file" -print0 2>/dev/null | {
    newest=""
    while IFS= read -r -d '' f; do
      [[ -z "$newest" || "$f" -nt "$newest" ]] && newest="$f"
    done
    printf '%s' "$newest"
  } || true
}

run_lisp >"$LOG" 2>&1 || {
  echo "stage-grovel lisp failed; full log:" >&2
  cat "$LOG" >&2
  exit 1
}

# UIOP on Windows: %LOCALAPPDATA%/cache/common-lisp (not %LOCALAPPDATA%/common-lisp).
CACHE_CANDIDATES=(
  "${XDG_CACHE_HOME:-$HOME/.cache}/common-lisp"
)
if [[ -n "${LOCALAPPDATA:-}" ]]; then
  CACHE_CANDIDATES+=(
    "$(msys_path "$LOCALAPPDATA/cache/common-lisp")"
    "$(msys_path "$LOCALAPPDATA/common-lisp")"
  )
fi

PROCESSED=""
for cache in "${CACHE_CANDIDATES[@]}"; do
  PROCESSED="$(find_processed "$cache")"
  if [[ -n "$PROCESSED" && -f "$PROCESSED" ]]; then
    break
  fi
done

if [[ -z "$PROCESSED" || ! -f "$PROCESSED" ]]; then
  echo "could not locate grovel.processed-grovel-file; searched:" >&2
  printf '  %s\n' "${CACHE_CANDIDATES[@]}" >&2
  echo "full log:" >&2
  cat "$LOG" >&2
  exit 1
fi

cp -f "$PROCESSED" "$DEST/grovel.cffi.lisp"
echo "staged $DEST/grovel.cffi.lisp from $PROCESSED"
