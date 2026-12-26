# Zig Crud

A small notes API built in Zig, Go and Rust to compare their performance,
with two Zig servers: the original, with a thread per connection, and a
rewrite on epoll event loops. The four servers have the same endpoints,
status codes and JSON bodies, share one PostgreSQL database and accept each
other's tokens and password hashes.

The Zig server came first. It's written from the ground up with the standard
library: `std.http.Server`, Argon2id from `std.crypto` and a dependency-free
HS256 JWT. The Go and Rust servers mirror its structure file for file.

The second Zig server, `zig_epoll`, is the same server on epoll: one event
loop per CPU, each with its own listening socket and its own share of the
Postgres connections. A loop never blocks. It sends Postgres a query and
serves other connections until epoll says the reply is in, and Argon2id runs
on other threads. It shares the JWT, Argon2id and SQL code with the first.
pg.zig still opens and logs in to its Postgres connections; after that it
speaks Postgres's wire protocol itself on the non-blocking sockets.

```
zig/       two servers: zig_rest (std.http.Server, one OS thread per connection,
           pg.zig) and zig_epoll (epoll event loops, one per CPU, src/epoll/)
go/        net/http, goroutines, pgx
rust/      hyper (HTTP/1) on tokio, tokio-postgres with deadpool
apitest/   checks a running server against the API contract below
bench/     benchmark runner and live dashboard, for servers on separate machines
loadtest/  quick load generator for one server
```

## Running

Requires Zig 0.17, Go 1.26, Rust 1.85+ and Docker. Start PostgreSQL, then one
server (they all listen on port 8080):

```sh
make db
make run-zig   # or run-zig-epoll, run-go, run-rust
```

`make build` builds all four with release optimizations (`ReleaseFast`, plain
`go build`, `cargo build --release` with LTO). `make test` runs their unit
tests.

Each server reads the same environment variables:

| Variable       | Default        |                                          |
| -------------- | -------------- | ---------------------------------------- |
| `JWT_SECRET`   | (required)     | `make` sets `super-secret` for development |
| `HOST`         | `127.0.0.1`    | use `0.0.0.0` to accept remote clients   |
| `PORT`         | `8080`         |                                          |
| `DB_HOST`      | `127.0.0.1`    |                                          |
| `DB_PORT`      | `5432`         |                                          |
| `DB_POOL_SIZE` | `64`           | database connections, all opened at startup |
| `WORKERS`      | CPUs available | `zig_epoll` only: event loops, which split the pool, and password hashes at once |

Register, log in and use the token:

```sh
curl -sS -X POST http://127.0.0.1:8080/user -d '{"username":"alice","password":"secret"}'
TOKEN=$(curl -sS -X POST http://127.0.0.1:8080/login -d '{"username":"alice","password":"secret"}' | jq -r .token)
curl -sS -X POST http://127.0.0.1:8080/notes -H "authorization: Bearer $TOKEN" -d 'my first note'
curl -sS http://127.0.0.1:8080/notes -H "authorization: Bearer $TOKEN"
```

## API contract

Every response has `content-type: application/json`. Errors are
`{"error":"<message>"}` with the messages below. Paths are matched without
the query string.

| Request              | Success                                                           |
| -------------------- | ----------------------------------------------------------------- |
| `POST /user`         | 201 `{"username":"alice"}`                                        |
| `POST /login`        | 200 `{"token":"…","token_type":"Bearer","expires_in":3600}`       |
| `GET /whoami`        | 200 `{"username":"alice","issued_at":1700000000,"expires_at":1700003600}` |
| `GET /notes`         | 200 `[{"id":1,"text":"…"}, …]`: the first 100 notes by id      |
| `POST /notes`        | 201 `{"id":1,"text":"…"}`                                         |
| `GET /notes/:id`     | 200 `{"id":1,"text":"…"}`                                         |
| `PUT /notes/:id`     | 200 `{"id":1,"text":"…"}`                                         |
| `DELETE /notes/:id`  | 200 `{"deleted":true}`                                            |

**Bodies.** `/user` and `/login` take `{"username": "…", "password": "…"}`;
unknown fields are ignored. Note bodies are the raw note text, not JSON. Any
body over 1024 bytes, with or without a `content-length`, is
413 `request body is too large`.

**Credentials.** Invalid JSON, or a missing or non-string field, is
400 `invalid credentials payload`. An empty username or password is
400 `username and password are required`. A taken username is
409 `username already exists`. A wrong password or unknown user is
401 `invalid username or password`.

**Authentication.** Every path except `/user` and `/login` needs exactly one
`authorization: Bearer <token>` header (the scheme is case-insensitive)
with a valid, unexpired token. Otherwise the response is
401 `authentication required` with `www-authenticate: Bearer`, checked before
the path, so unknown paths without a token get 401 too.

**Notes.** `:id` must be decimal digits that fit a signed 32-bit integer,
or the response is 400 `invalid note id`. This check comes before the
method check. A missing note is 404 `note not found`. An empty note body is
400 `request body is empty`.

**Everything else.** A known path with the wrong method is
405 `method not allowed`. An unknown path is 404 `not found`. An unexpected
failure is 500 `internal server error`.

**Tokens** are HS256 JWTs with the header `{"alg":"HS256","typ":"JWT"}` and
claims `{"sub":"<username>","iat":<now>,"exp":<now + 3600>}`. **Passwords**
are Argon2id PHC strings with OWASP's parameters (`m=19456,t=2,p=1`), a
32-byte salt and a 32-byte hash.

`apitest` checks all of this against a running server:

```sh
make apitest            # or: go -C apitest run . -url http://host:8080
```

## Benchmarking

The servers are built to do the same work in the same way, so differences
come from the language and its ecosystem:

- the same SQL, prepared once per connection and reused
- a pool of `DB_POOL_SIZE` connections, all opened at startup
- the connection goes back to the pool before the response is written and
  before Argon2id runs
- a query finishes even if the client hangs up
- TCP_NODELAY, HTTP/1.1 keep-alive, no compression, a listen backlog of at
  least 1024
- binaries for the benchmark machines built for the same CPU level
  (x86-64-v3 by default)
- the same JWT steps (split, HMAC check, decode and parse header and claims)
  and the same Argon2id parameters

What differs is each language's standard way of doing things: `zig_rest`
runs one OS thread per connection, while Go and Rust multiplex connections
over a thread per core. `zig_epoll` does what Go and Rust do, by hand: an
event loop per core, with each loop's connections and Postgres queries in
flight at once. Each uses its default allocator. Argon2id comes from
`std.crypto` in Zig, `golang.org/x/crypto` in Go and RustCrypto's `argon2` in
Rust, so the login scenario mostly compares those implementations.

The servers also differ in what happens when logins arrive faster than they
can be checked. `zig_epoll` runs one Argon2id hash per loop and queues the
rest, skipping clients that have hung up. The others don't limit it
themselves: `zig_rest` hashes on each connection's thread, Go on each
request's goroutine, and Rust on tokio's blocking pool (up to 512 threads).
Keep the login scenario to a low rate and about 64 connections, and run it
last: past their limit, servers can be busy with abandoned hashes long after
the load stops.

| Scenario | Request          | Measures                     |
| -------- | ---------------- | ---------------------------- |
| `whoami` | `GET /whoami`    | HTTP and JWT, no database    |
| `get`    | `GET /notes/:id` | one indexed read             |
| `list`   | `GET /notes`     | 100 rows serialized to JSON  |
| `create` | `POST /notes`    | one insert                   |
| `login`  | `POST /login`    | Argon2id verification        |

## Running the benchmark

`bench/` runs the benchmark across rented machines and shows it live on a
dashboard made for screen recording. One command on your laptop starts every
server and load generator over ssh. You then ramp the load from the
dashboard and watch each server's throughput, latency, errors, CPU and memory
as it climbs.

```
your laptop                     server machine (one per server)
bench dashboard  ──── ssh ────▶ bench agent server
  │  serves the                   starts zig_rest, reports its CPU and
  │  dashboard on                 memory, Postgres's CPU and CPU steal
  │  :9000
  │                             load machine (one per server)
  └───────────── ssh ─────────▶ bench agent load
                                  sends requests to the server's private
                                  IP at the rate the dashboard sets
```

- **No ports to open.** Each agent talks to the dashboard over its own ssh
  session: commands on stdin, one JSON event per second on stdout. Close the
  dashboard and every agent stops its server or load and exits.
- **The same load at the same moment.** Every second the dashboard works out
  the target rate from the ramp and sends it to all the load agents at once.
- **Open-loop load.** Requests go out at the target rate whether or not
  earlier ones have finished, and latency counts from when each request was
  due. A closed-loop tester (send, wait, repeat) slows down with the server
  and hides the queueing delay. A request that can't get a connection within
  100 ms is dropped and counted as an error. Past a server's capacity,
  throughput then levels off and the excess shows up as errors, while
  latency climbs.
- **Everything is recorded** to `runs/<time>.jsonl`, and can be replayed.

### Machines

Rent identical machines in one region, with a private network between them:
one machine per server, plus a load machine for each (or one bigger load
machine for all of them). Use Ubuntu 22.04+ or Debian 12+ on
x86-64, with root ssh access by key. Dedicated-vCPU plans give steadier
numbers than shared ones, and the dashboard flags CPU steal when a
neighbor interferes. Make the load machines at least as big as the server
machines. If a card warns that its load generator is above 85% CPU, the
result says more about the load machine than the server.

Each server machine also runs that server's Postgres. On a machine with 4
vCPUs or more, give the server its own (`"cpus": "0,1"` in its config) and
Postgres the rest (`"db_cpus": "2,3"`), as `bench.example.json` does. Then
neither takes CPU time from the other, and the race measures the servers
rather than the server and database together. On a 2-vCPU machine, remove
both settings so they share. `make deploy` starts Postgres on `db_cpus`, the
server starts under `taskset` on `cpus`, and the Server CPU chart shows each
as a share of its own cores: solid for the server, dotted for its Postgres.
If a card warns that Postgres is above 85% CPU, the database is what's
holding that server back.

### Renting them on Hetzner

Hetzner Cloud bills by the hour, so a whole benchmark session costs a few
euros. `make hetzner-up` rents eight machines in one location (Helsinki by
default): a CCX23 per server (4 dedicated vCPUs, 16 GB) and a CPX42 per load
generator (8 shared vCPUs). In December 2026 that came to about €1.00 an hour
for all eight; `up` prints the current price before it creates anything. It
puts them on a private network behind a firewall that only lets ssh in,
waits for them to boot, turns off automatic updates so nothing runs
mid-race, checks that the four server machines got the same CPU model, and
writes `bench/bench.json`. Each server gets 2 of its machine's vCPUs and Postgres
the other 2 (`SERVER_CORES` changes the split); if the machine shows
hyperthread pairs, both halves of a pair go to the same side.

Hetzner caps how many vCPUs an account can have running, across all its
projects (see the Limits tab in the Console), and new accounts can't ask for
more yet. A new account gets 22 dedicated vCPUs: enough for the four server
machines (16) but not for dedicated load machines as well (another 16),
which is why the load generators default to shared vCPUs. Shared vCPUs have
their own cap, 33 for a new account, and the four CPX42s take 32. If a load box's
card warns about CPU steal, a neighbor took its CPU and that run's latencies
are suspect. With a higher limit, `LOAD_TYPE=ccx23` (or `ccx33` for more
headroom) keeps the load generators on dedicated vCPUs too.

1. Create a Hetzner Cloud project and an API token with read and write
   access (Security, API tokens).
2. `sudo dnf install hcloud` (or see the hcloud CLI's releases), then
   `hcloud context create bench` and paste the token.
3. `make hetzner-up`, then continue from step 2 below.
4. `make hetzner-status` shows the machines and what they've cost so far.
5. `make hetzner-down` deletes the machines, the network and the firewall.
   A machine that is only powered off is still billed.

Settings such as `LOCATION`, `SERVER_TYPE` and `LOAD_TYPE` are environment
variables, listed at the top of `bench/hetzner.sh`. To rehearse the pipeline
on cheap shared vCPUs first, run
`SERVER_TYPE=cpx22 LOAD_TYPE=cpx22 make hetzner-up`, then
`make hetzner-down` before renting the real ones. Those have 2 vCPUs, so the
server and Postgres share them. Machines left over from an earlier session
must match the requested types; `up` stops and says which to delete if not.

### Steps

1. `cp bench/bench.example.json bench/bench.json`, then fill in each
   machine's public IP (for ssh), the server's private IP (for `HOST` and the
   load URL) and a `JWT_SECRET`. Remove `cpus` and `db_cpus` if the server
   machines have fewer than 4 vCPUs. `bench/bench.json` is ignored by git.
   `make hetzner-up` does this for you.
2. `make deploy` builds Linux binaries into `dist/`, copies them out,
   installs Docker on the server machines if needed and starts a fresh
   Postgres on each. Run it again whenever a binary changes.
3. `make dashboard` starts everything and opens the dashboard. Each server's
   `setup` command drops the tables first, so every session starts clean.
4. Press **C** for the controls, pick a scenario and a ramp, and start the
   run. Press **R** for the results table.

To rehearse with everything on your laptop, `make db` then `make bench-local`.
The numbers mean nothing there, since the servers and load generators share
one CPU, but it exercises the whole pipeline.

| Key   | Does                              |
| ----- | --------------------------------- |
| C     | open or close the controls        |
| R     | open or close the results table   |
| Esc   | close both                        |

The controls set the scenario, a ramp from a start rate to an end rate (in
steps, or smooth), how long to hold at the end, the connections per server
and the request timeout. During a run, **Hold** freezes the ramp and the
slider sets the rate by hand. `-autostart` starts the config's `run` as soon
as every load agent is ready.

To replay a recording, for example to re-record the video:

```sh
./bin/bench dashboard -replay runs/2026-11-28T15-04-05.jsonl -speed 2
```

### Config

| Field             |                                                              |
| ----------------- | ------------------------------------------------------------ |
| `server.host`     | ssh destination, such as `root@203.0.113.10`, or `local`      |
| `server.binary`   | local file that `make deploy` copies to the machine           |
| `server.command`  | how to start the server, run in `server.dir` (default `bench`) |
| `server.env`      | environment for the server                                    |
| `server.setup`    | shell command run before the server starts                    |
| `load.host`       | ssh destination of the load machine, or `local`               |
| `load.url`        | the server's URL as the load machine reaches it               |
| `ssh_args`        | extra ssh and scp options, such as `["-i", "~/.ssh/bench"]`   |
| `run`             | the controls' initial values, and what `-autostart` runs      |

A new machine's host key is accepted on first connect; a changed one is
refused.

### A quick test from the command line

`loadtest/` is a smaller, closed-loop load generator for one server, handy
for a quick check without the dashboard:

```sh
make loadtest                                    # 64 connections, 10s per scenario
make loadtest ARGS="-c 256 -scenarios get,list"  # see -h for all flags
```
