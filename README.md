# event-backend-libuv

Loading libuv registers `make-libuv-backend` as the preferred event backend.
It takes precedence over other registered constructors in either load order.
`run-promise` and `await` can then create a loop on demand. Explicit backend
choices and dynamic bindings still take priority.

MIT. **libuv** backend for [`event-protocol`](https://github.com/egao1980/event-protocol) — default / Windows-primary.

| | |
|--|--|
| Protocol | `egao1980/event-protocol` |
| Native | `libuv` (+ `cffi-grovel` at overlay build) |
| Matrix | linux/amd64+arm64, darwin/arm64+amd64, **windows/amd64** |

## Load / test

Needs `event-protocol` on the ASDF registry and `libuv` (+ headers for first grovel).

```bash
export HOMEBREW_PREFIX=/opt/homebrew   # macOS local-dev
ros -e '(asdf:load-asd "event-backend-libuv.asd")' \
    -e '(asdf:test-system "event-backend-libuv")' -q
```

Conformance suite is shared (`event-protocol/conformance`); this repo sets the backend maker.

## IO callbacks

`register-io` / `update-io` callbacks are called as `(status &optional code)`, the
`event-protocol` contract:

- `(funcall callback :ok)`: the fd is ready (`uv_poll_cb` status 0).
- `(funcall callback :error code)`: the poll failed. `code` is libuv's negative
  `UV_E*` status. On Unix libuv reports `POLLERR` (a peer reset, for example) as
  `UV_EBADF` and has already stopped the poll: treat it as a connection failure,
  cancel the handle and close the fd.

An error signalled from a callback is caught and turned into a warning so the loop
keeps running. Any other serious condition comes out of `run`. A callback that takes only one argument therefore loses the poll
error, and its owner never completes
([http-backend-async#62](https://github.com/egao1980/http-backend-async/issues/62)).

`submit` with no `:executor` uses a per-loop [`cl-stack-executors`](https://github.com/egao1980/cl-stack-executors) thread pool (not `uv_queue_work`). Pass a function of one thunk to override. `close-event-loop` does not wait for a thunk that is still running (0.2.4): the pool stops, the thunk finishes on its own, and its callback is dropped because the loop is closed. Queued thunks that had not started never run.

`submit` to a closing or closed loop signals `event-loop-error` before it makes a
pool or calls the executor (0.2.7, [#40](https://github.com/egao1980/event-backend-libuv/issues/40)).

`defer` runs callbacks in the order they were deferred, as asyncio `call_soon`
does; one deferred from a callback runs on the next loop iteration (0.2.8,
[#42](https://github.com/egao1980/event-backend-libuv/issues/42)). One idle handle per loop drains a FIFO.

## Threads

One loop per thread; any number of threads may each run their own loop at
once (0.2.6, [#31](https://github.com/egao1980/event-backend-libuv/issues/31)).
Handle entries live on the loop object, not in process-global tables. Drive a
given loop from one thread at a time; other threads reach it with `wake`,
`wake-call`, `submit`, `stop` and `close-event-loop`.

`close-event-loop` works from any thread and in a callback (0.3.0,
[#62](https://github.com/egao1980/event-backend-libuv/issues/62)): a loop that is in
`run` ends that `run`, which frees it. `stop` from another thread wakes a blocked
loop (0.3.0, [#63](https://github.com/egao1980/event-backend-libuv/issues/63)). The
rules are event-protocol's, [which thread may do what](https://github.com/egao1980/event-protocol#which-thread-may-do-what).

`wake-call` signals `event-loop-error` only when it did not queue the function
(0.2.17, [#59](https://github.com/egao1980/event-backend-libuv/issues/59)): after
the error the function will not run.

A default `run` (`:stop-when-idle t`) counts queued `wake-call` callbacks as
work: it returns only once they have run, or on `stop` (0.2.7,
[#39](https://github.com/egao1980/event-backend-libuv/issues/39)). Work given to
`submit` counts too, until its thunk has finished and its callback has run
(0.2.15, [#55](https://github.com/egao1980/event-backend-libuv/issues/55)). A
thunk that never returns therefore keeps a default `run` going, and so does an
`:executor` that drops a task it took. The count is event-protocol's
`event-loop-work-pending-p`; a task counts once, also when its `:executor` signals after
running it (0.2.16, [#57](https://github.com/egao1980/event-backend-libuv/issues/57)). A long-lived
loop shared by many threads runs with `:stop-when-idle nil` and takes work by
`wake-call`.

## Overlay

```bash
./scripts/build-libuv.sh          # Unix
./scripts/build-libuv.ps1         # Windows: MSVC + CMake → lib/windows-amd64 + uv.h
./scripts/stage-grovel.sh event-backend-libuv
# macOS x86_64 on an arm64 Mac (Intel Macs, Rosetta Lisps; 0.2.10, #36):
TARGET_ARCH=amd64 ./scripts/build-libuv.sh
TARGET_ARCH=amd64 GROVEL_SBCL=<x86_64 sbcl> ./scripts/stage-grovel.sh event-backend-libuv
```

Publish dry run of a branch: `gh workflow run publish-oci.yml --ref <branch> -f build_only=true`.

Windows split: **MSVC (`VsDevCmd` + NMake) builds `libuv.dll`**; **MinGW `gcc` is only for
cffi-grovel** against the same installed headers (`EVENT_PROTOCOL_UV_INCLUDE`). No Chocolatey
cmake — use the runner/VS-provided one.

Ship `native-library` + `cffi-grovel-output` via cl-repository (see `:cl-repo` in the `.asd`).
Publish: Actions → **Publish OCI Package** (`workflow_dispatch`, version `0.1.0`).

Clean-container proof (no `gcc` / `libuv-dev`):

```bash
./scripts/smoke-clean-container.sh 0.1.0
```

When `grovel-cache/grovel.cffi.lisp` is present next to the `.asd`, load skips `grovel-file` (no CC).

Tracking: [cl-stack#16](https://github.com/egao1980/cl-stack/issues/16).
