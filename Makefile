# Builds, runs and checks the servers: two in Zig (zig_rest, a thread per
# connection, and zig_epoll, event loops), one in Go and one in Rust. Run one
# server at a time: they all listen on $PORT (default 8080) and share the
# database.

JWT_SECRET ?= super-secret
URL ?= http://127.0.0.1:8080
export JWT_SECRET

.PHONY: build zig go rust run-zig run-zig-epoll run-go run-rust test apitest loadtest db reset-db \
	dist bench-tool deploy dashboard bench-local hetzner-up hetzner-status hetzner-down

build: zig go rust

zig:
	cd zig && zig build -Doptimize=ReleaseFast

go:
	cd go && go build -o go_rest .

rust:
	cd rust && cargo build --release

run-zig: zig
	./zig/zig-out/bin/zig_rest

run-zig-epoll: zig
	./zig/zig-out/bin/zig_epoll

run-go: go
	./go/go_rest

run-rust: rust
	./rust/target/release/rust_rest

# Unit tests for each server and the bench tool.
test:
	cd zig && zig build test
	cd go && go vet ./... && go test ./...
	cd rust && cargo test --release
	cd bench && go vet ./... && go test ./...

# Checks the running server against the API contract in the README.
apitest:
	go -C apitest run . -url $(URL)

# make loadtest ARGS="-c 256 -scenarios get,list"
loadtest:
	go -C loadtest run . -url $(URL) $(ARGS)

db:
	docker compose up -d

# Empties both tables between benchmark runs so every server starts from the
# same state. The servers create the tables at startup.
reset-db:
	docker compose exec db psql -U postgres -d notes -c 'TRUNCATE notes, users RESTART IDENTITY'

# --- Benchmark dashboard (see "Running the benchmark" in the README) ---

CONFIG ?= bench/bench.json
# Every binary targets the same CPU level, so no language gets newer
# instructions than another. x86-64-v3 (AVX2) runs on any recent server CPU;
# use CPU_LEVEL=v1 for older ones.
CPU_LEVEL ?= v3

# Binaries for the benchmark machines: linux/amd64. The Rust binary needs
# glibc 2.34 or newer (Ubuntu 22.04+, Debian 12+); the others are static.
dist:
	mkdir -p dist
	cd zig && zig build -Doptimize=ReleaseFast -Dtarget=x86_64-linux -Dcpu=x86_64_$(CPU_LEVEL) -p ../dist/zig
	cp dist/zig/bin/zig_rest dist/zig_rest
	cp dist/zig/bin/zig_epoll dist/zig_epoll
	cd go && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOAMD64=$(CPU_LEVEL) go build -trimpath -o ../dist/go_rest .
	cd rust && RUSTFLAGS="-C target-cpu=x86-64-$(CPU_LEVEL)" cargo build --release --target x86_64-unknown-linux-gnu
	cp rust/target/x86_64-unknown-linux-gnu/release/rust_rest dist/rust_rest
	cd bench && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -o ../dist/bench .

# The bench tool for this machine, which runs the dashboard.
bench-tool:
	cd bench && go build -o ../bin/bench .

# Rents the benchmark machines on Hetzner Cloud and writes bench/bench.json
# for them. They bill by the hour until hetzner-down deletes them. Settings
# are at the top of bench/hetzner.sh.
hetzner-up:
	./bench/hetzner.sh up

hetzner-status:
	./bench/hetzner.sh status

hetzner-down:
	./bench/hetzner.sh down

# Copies the binaries to the machines in $(CONFIG) and starts Postgres on
# each server machine.
deploy: dist bench-tool
	./bin/bench deploy -config $(CONFIG)

# Starts every server and load generator in $(CONFIG) and opens the dashboard.
dashboard: bench-tool
	./bin/bench dashboard -config $(CONFIG) -open

# A rehearsal with everything on this machine. The numbers mean nothing
# (servers and load generators share the CPU) but it exercises the whole
# pipeline.
bench-local: build bench-tool
	./bin/bench dashboard -config bench/local.json -open
