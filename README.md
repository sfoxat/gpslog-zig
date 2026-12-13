# gpslog-sync

Downloads the **original** files of your latest Garmin activities through the
**Garmin Connect Personal API** and keeps them in a ZIP archive
(`gpslog.zip` in the current working directory by default):

```
gpslog.zip
├── 2026/20261208_060001.fit
├── 2026/20261209_073000.fit
└── 2026/20261210_181500.fit
```

Entry names use the activity's **local** start time (`YYYY/YYYYMMDD_HHMMSS.ext`).
File contents and extensions are preserved exactly as Garmin delivers them.

It is a single static-friendly Linux binary written in Zig 0.17. It has no
database, no background service, and no third-party dependencies. It only uses
the Zig standard library (HTTP/TLS, JSON, DEFLATE, CRC-32).

## Installation

Requirements: Linux and **Zig 0.17.x** (tested with 0.17.1).

```sh
# Install Zig 0.17 from https://ziglang.org/download/ (or e.g. `pip install ziglang==0.17.1`)
zig version                                  # 0.17.x

cd gpslog-sync
zig build test                               # run the automated tests
zig build -Doptimize=ReleaseSafe             # build ./zig-out/bin/gpslog-sync
install -m 755 zig-out/bin/gpslog-sync ~/.local/bin/   # optional
```

## Configuration

1. In Garmin Connect (web), go to **Settings → Personal API Key → Create Key**,
   choose an expiration period, and copy the key. It is shown only once.
2. Provide it through the environment:

```sh
export GARMIN_PERSONAL_API_KEY='your-personal-api-key'
```

| Variable | Purpose |
|---|---|
| `GARMIN_PERSONAL_API_KEY` | Personal API key. Required only when no valid cached token exists. |
| `GARMIN_PERSONAL_API_BASE_URL` | API base URL (default `https://personal.connectapi.garmin.com`). Mainly for testing. |
| `XDG_CACHE_HOME` | Cache root. The token cache is `$XDG_CACHE_HOME/gpslog-sync/token.json`, falling back to `~/.cache/gpslog-sync/token.json`. |
| `https_proxy` / `http_proxy` | Standard proxy variables are honoured. |

### Token cache

The API key is exchanged for an access token. The token is valid for up to 24 hours.
The token and its expiration timestamp are stored in `token.json`. The file has mode `0600`, and its directory has mode `0700`.

* A cached token is reused until it expires. It is treated as expired 60 s early.
  A valid cached token works **even without** `GARMIN_PERSONAL_API_KEY` set.
* A missing, unreadable, invalid, or expired cache triggers a new token request.
* If the API answers **HTTP 401**, the token is renewed and the request is retried **once**.
* If the cache cannot be written, a warning is printed and the in-memory token is used.
* The API key is never stored or logged, and access tokens are never logged.

## Usage

```sh
cd ~/Documents/gps          # directory that holds (or will hold) gpslog.zip
gpslog-sync
```

To use a different archive, pass its path:

```sh
gpslog-sync --archive ~/Documents/gps/rides.zip
```

Example output:

```
Authentication: using cached access token
Activities retrieved: 20
Timestamp uniqueness: OK
Archive gpslog.zip: valid, 812 activities
Continuity: OK (18 of 20 returned activities already archived)
Existing: 18, missing: 2
Downloading 1/2: activity 21345678901 (2026-12-11 07:02:13)
  ok: 2026/20261211_070213.fit (184213 bytes)
Downloading 2/2: activity 21334567890 (2026-12-10 18:15:00)
  ok: 2026/20261210_181500.fit (402117 bytes)
Downloaded: 2
ZIP update: gpslog.zip updated, 814 activities (+2)
```

Progress goes to stdout. Warnings and errors go to stderr.

| Exit code | Meaning |
|---|---|
| `0` | Success. This includes the cases "No new activities" (Garmin returned none) and "All activities already archived". |
| `1` | Synchronization aborted. The archive is unchanged. |
| `2` | Invalid command line. |

Options:

| Option | Meaning |
|---|---|
| `-a`, `--archive <path>` | ZIP archive to update (default `gpslog.zip` in the current directory). |
| `-h`, `--help` | Show usage. |
| `--version` | Show the version. |

## How it works

1. **Authenticate**: uses the cached token or renews it, as described above.
2. **Retrieve** the latest 20 activities (`start=0&limit=20`) in API order. The tool uses no
   pagination, date filters, or checkpoints. If Garmin returns zero activities, it prints
   `No new activities` and exits 0 **without touching the archive**.
3. **Timestamp uniqueness**: if two distinct activity IDs share a local start
   time, the run aborts and names both activities.
4. **Archive validation**: if the archive exists, every entry is decompressed and
   CRC-checked. Entry names must match `YYYY/YYYYMMDD_HHMMSS.ext`, and timestamps must
   be unique regardless of extension. Empty, corrupted, or foreign archives are rejected.
5. **Continuity**: at least one returned activity must already be in the
   archive. Matching uses the extension-less key. Otherwise the run aborts **before any
   download**, because a gap would silently lose activities. A missing archive means
   initial synchronization.
6. **Download** missing activities **sequentially**. A ZIP container must hold
   exactly one file (zero or several abort the run). Raw responses use the
   `Content-Disposition` file name. FIT files are validated (header, size,
   CRC-16), GPX/TCX/KML must be XML, and empty files are rejected.
7. **Safe update**:
   1. Write `.<archive-name>.tmp-<random>` in the same directory. Existing entries are copied byte-for-byte, and new entries are appended in chronological order.
   2. Flush, `fsync`, and close the temp file.
   3. Reopen and fully re-validate it: integrity, completeness, unchanged old entries, identical new contents, and unique timestamps.
   4. Replace the archive with an atomic `rename(2)`, then `fsync` the directory.
   
   Any failure deletes the temp file and leaves the archive untouched.

The run uses bounded retries for transient failures (network errors, HTTP 408/429/5xx). It makes
4 attempts with 1 s / 2 s / 4 s backoff. Everything runs synchronously.

### Limits

* The ZIP64 format is not supported: the archive is limited to 65,534 entries and 4 GiB.
* If the process is killed (e.g. `SIGKILL`) during the update, the archive is
  still intact, but a hidden `.<archive-name>.tmp-*` file may remain and can be deleted.
* Only Linux is supported.

## Tests

```sh
zig build test
```

The 44 automated tests use a mocked Garmin API. They need no account or network access.
They cover:

* token caching, reuse without an API key, expiration, invalid caches, renewal on 401
  (exactly once), rejected keys, and non-fatal cache write failures
* empty Garmin responses (the archive is not accessed), duplicate timestamps, and malformed lists
* missing, empty (0 bytes / 0 entries), corrupted (garbage / truncated / CRC), foreign,
  and duplicate-timestamp archives
* continuity success and failure, and extension-independent duplicate detection
* original raw files, containers with zero, one, or multiple files, and invalid file contents
* sequential downloads in API order, with no archive write before all downloads succeed
* bounded retry/backoff
* initial creation, incremental updates (byte-identical preservation), and atomic replacement
  (an old file handle still sees the old archive)
* injected failures before the replace step and a corrupted temp archive, both of which leave the archive preserved
  and remove the temp file
* no API key or token ever appears in the logs

Optional end-to-end smoke test: real binary, real HTTP, local mock server. It needs
`python3` and `unzip`:

```sh
zig build && tests/e2e.sh
```

## Project layout

```
build.zig, build.zig.zon   build definition (no external dependencies)
src/main.zig               CLI entry point, environment, real HTTP/clock wiring
src/sync.zig               the synchronization procedure
src/auth.zig               API-key → token exchange, token.json cache
src/garmin.zig             activity list / download endpoints, 401 handling
src/http.zig               bounded retries with exponential backoff
src/transport.zig          HTTP transport (std.http.Client) + mockable interface
src/archive.zig            gpslog.zip validation and safe atomic update
src/zip.zig                strict ZIP reader/verifier/writer (store + deflate)
src/fileval.zig            container extraction, FIT/XML validation
src/timestamp.zig          local start time parsing, archive keys
src/tests.zig              automated tests with mocked Garmin API
tests/e2e.sh, tests/mock_garmin.py   optional end-to-end smoke test
```

### Note on Zig 0.17.1

`std.http.Client` in Zig 0.17.1 does not transmit `privileged_headers`. This tool
therefore sets `Authorization` explicitly and follows redirects itself. The
header is only sent to the origin of the original request, so tokens never leak to a
redirect target on another host.
