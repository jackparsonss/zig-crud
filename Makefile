# Builds, runs and checks the three servers. Run one server at a time: they
# all listen on $PORT (default 8080) and share the database.

JWT_SECRET ?= super-secret
URL ?= http://127.0.0.1:8080
export JWT_SECRET

.PHONY: build zig go rust run-zig run-go run-rust test apitest loadtest db reset-db

build: zig go rust

zig:
	cd zig && zig build -Doptimize=ReleaseFast

go:
	cd go && go build -o go_rest .

rust:
	cd rust && cargo build --release

run-zig: zig
	./zig/zig-out/bin/zig_rest

run-go: go
	./go/go_rest

run-rust: rust
	./rust/target/release/rust_rest

# Unit tests for each server.
test:
	cd zig && zig build test
	cd go && go vet ./... && go test ./...
	cd rust && cargo test --release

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
