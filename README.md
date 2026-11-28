# Zig Crud

A small notes API built three times, in Zig, Go and Rust, to compare their
performance. The three servers have the same endpoints, status codes and JSON
bodies, share one PostgreSQL database and accept each other's tokens and
password hashes.

The Zig server came first. It's written from the ground up with the standard
library: `std.http.Server`, Argon2id from `std.crypto` and a dependency-free
HS256 JWT. The Go and Rust servers mirror its structure file for file.

```
zig/       std.http.Server, one OS thread per connection (Io.Threaded), pg.zig
go/        net/http, goroutines, pgx
rust/      hyper (HTTP/1) on tokio, tokio-postgres with deadpool
apitest/   checks a running server against the API contract below
loadtest/  load generator for the benchmark
```

## Running

Requires Zig 0.17, Go 1.26, Rust 1.85+ and Docker. Start PostgreSQL, then one
server (they all listen on port 8080):

```sh
make db
make run-zig   # or run-go, run-rust
```

`make build` builds all three with release optimizations (`ReleaseFast`, plain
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
- TCP_NODELAY, HTTP/1.1 keep-alive, no compression
- the same JWT steps (split, HMAC check, decode and parse header and claims)
  and the same Argon2id parameters

What differs is each language's standard way of doing things: the Zig server
runs one OS thread per connection, while Go and Rust multiplex connections
over a thread per core. Each uses its default allocator. Argon2id comes from
`std.crypto` in Zig, `golang.org/x/crypto` in Go and RustCrypto's `argon2` in
Rust, so the login scenario mostly compares those implementations.

`loadtest/` is a small Go load generator. Start a server, then:

```sh
make loadtest                                    # 64 connections, 10s per scenario
make loadtest ARGS="-c 256 -scenarios get,list"  # see -h for all flags
```

| Scenario | Request                     | Measures                     |
| -------- | --------------------------- | ---------------------------- |
| `whoami` | `GET /whoami`               | HTTP and JWT, no database    |
| `get`    | `GET /notes/:id`            | one indexed read             |
| `list`   | `GET /notes`                | 100 rows serialized to JSON  |
| `create` | `POST /notes`               | one insert                   |
| `login`  | `POST /login`               | Argon2id verification        |

For numbers worth comparing:

- Run the load generator on a different machine with `-url`, and start the
  server with `HOST=0.0.0.0`. On the same machine the two compete for CPU.
- Run one server at a time against the same database, and `make reset-db`
  between servers. `create` adds a row per request.
- Repeat each run a few times and look at the spread, not one result.
