#!/usr/bin/env bash
# Rents the benchmark machines on Hetzner Cloud, writes bench/bench.json for
# them, and deletes everything again afterwards. Hetzner bills by the hour
# until a server is deleted (a powered-off server still costs money), so run
# `down` as soon as you're done.
#
#   bench/hetzner.sh up       create whatever is missing, prepare it, write bench/bench.json
#   bench/hetzner.sh status   list the machines and what they've cost so far
#   bench/hetzner.sh down     delete the machines, the network and the firewall
#
# Needs the hcloud CLI with a token (`hcloud context create bench`, or
# HCLOUD_TOKEN), jq, and an ssh key. Settings, as environment variables:
#
#   LOCATION      hel1 (default, the cheapest), fsn1, nbg1, ash, hil or sin
#   SERVER_TYPE   ccx23: 4 dedicated vCPUs, 16 GB. One per server (zig,
#                 zig-epoll, go, rust), runs it and its Postgres, each on its
#                 own vCPUs.
#   SERVER_CORES  2: vCPUs for the server; Postgres gets the rest. A machine
#                 with no more than this many has them shared instead.
#   LOAD_TYPE     cpx42: 8 shared vCPUs, so the load generator isn't the
#                 bottleneck. One per server. Shared because Hetzner caps
#                 dedicated vCPUs per account (22 for a new one) and the
#                 servers take 16; with a higher cap, ccx23 or ccx33 keep the
#                 load generators off shared hosts too. Shared vCPUs have a
#                 cap of their own (33 for a new account); four CPX42s take 32.
#   IMAGE         ubuntu-24.04
#   SSH_KEY       ~/.ssh/id_ed25519.pub
#
# For a cheap dry run of the whole pipeline, use shared vCPUs (2 each, so the
# server and Postgres share them):
#   SERVER_TYPE=cpx22 LOAD_TYPE=cpx22 bench/hetzner.sh up
set -euo pipefail

LOCATION=${LOCATION:-hel1}
SERVER_TYPE=${SERVER_TYPE:-ccx23}
SERVER_CORES=${SERVER_CORES:-2}
LOAD_TYPE=${LOAD_TYPE:-cpx42}
IMAGE=${IMAGE:-ubuntu-24.04}
SSH_KEY_SET=${SSH_KEY:+yes}
SSH_KEY=${SSH_KEY:-$HOME/.ssh/id_ed25519.pub}

LABEL=bench=zig-crud
NAME=bench-zig-crud # the network and the firewall
LANGS=(zig zig-epoll go rust) # the targets' names in bench.json
DIR=$(cd "$(dirname "$0")" && pwd)
CONFIG=$DIR/bench.json
EXAMPLE=$DIR/bench.example.json
PRIVATE_KEY=${SSH_KEY%.pub}
SSH_OPTS=(-i "$PRIVATE_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5)
declare -A SPLIT # lang -> "<server cpus> <postgres cpus>", set by up

die() {
	echo "hetzner.sh: $*" >&2
	exit 1
}

need() {
	command -v "$1" >/dev/null || die "$1 not found${2:+ ($2)}"
}

exists() { # exists <resource> <name>
	hcloud "$1" describe "$2" >/dev/null 2>&1
}

check_tools() {
	need hcloud "install it with: sudo dnf install hcloud"
	need jq
	if [ -z "${HCLOUD_TOKEN:-}" ] && [ -z "$(hcloud context active 2>/dev/null)" ]; then
		die "no Hetzner token: run hcloud context create bench and paste an API token"
	fi
}

zone() {
	case $LOCATION in
	fsn1 | nbg1 | hel1) echo eu-central ;;
	ash) echo us-east ;;
	hil) echo us-west ;;
	sin) echo ap-southeast ;;
	*) die "unknown LOCATION $LOCATION" ;;
	esac
}

# The name of the Hetzner ssh key that matches $SSH_KEY, uploading it first if
# Hetzner doesn't have it yet. Hetzner refuses the same key twice, so an
# existing key is found by its fingerprint, whatever it's called.
ssh_key() {
	local fp name
	fp=$(ssh-keygen -E md5 -lf "$SSH_KEY" | awk '{print $2}')
	fp=${fp#MD5:}
	name=$(hcloud ssh-key list -o json | jq -r --arg fp "$fp" '[.[] | select(.fingerprint == $fp)][0].name // empty')
	if [ -z "$name" ]; then
		name=$NAME
		hcloud ssh-key create --name "$name" --public-key-from-file "$SSH_KEY" >/dev/null
	fi
	echo "$name"
}

create_server() { # create_server <name> <type> <ssh key> <lang> <role> <error file>
	if hcloud server create --name "$1" --type "$2" --image "$IMAGE" --location "$LOCATION" \
		--ssh-key "$3" --network "$NAME" --firewall "$NAME" \
		--label "$LABEL" --label "lang=$4" --label "role=$5" >/dev/null 2>"$6"; then
		echo "$1: created"
	else
		echo "$1: FAILED: $(grep -v '^Waiting for' "$6" | tail -1)" >&2
		return 1
	fi
}

# Prints a server type's vCPU count, whether they're dedicated, its net
# hourly price in $LOCATION and whether Hetzner has any there right now:
# "4 dedicated 0.1378 true".
type_info() { # type_info <type>
	hcloud server-type describe "$1" -o json | jq -r --arg l "$LOCATION" '
		"\(.cores) \(.cpu_type) \([.prices[] | select(.location == $l) | .price_hourly.net][0] // "?")" +
		" \([.locations[]? | select(.name == $l) | .available][0] // true)"'
}

# Says what the machines cost and how many dedicated and shared vCPUs they
# take, which Hetzner limits per account. Prints "<dedicated> <shared>" on
# stdout.
plan_summary() {
	local info server load
	info=$(type_info "$SERVER_TYPE") || die "unknown SERVER_TYPE $SERVER_TYPE"
	read -r -a server <<<"$info"
	info=$(type_info "$LOAD_TYPE") || die "unknown LOAD_TYPE $LOAD_TYPE"
	read -r -a load <<<"$info"
	[ "${server[2]}" != "?" ] || die "$SERVER_TYPE isn't offered in $LOCATION"
	[ "${load[2]}" != "?" ] || die "$LOAD_TYPE isn't offered in $LOCATION"
	[ "${server[3]}" = true ] || die "Hetzner has no $SERVER_TYPE free in $LOCATION right now; try another LOCATION"
	[ "${load[3]}" = true ] || die "Hetzner has no $LOAD_TYPE free in $LOCATION right now; try another LOCATION"
	local n=${#LANGS[@]} dedicated=0 shared=0
	if [ "${server[1]}" = dedicated ]; then dedicated=$((dedicated + n * server[0])); else shared=$((shared + n * server[0])); fi
	if [ "${load[1]}" = dedicated ]; then dedicated=$((dedicated + n * load[0])); else shared=$((shared + n * load[0])); fi
	awk -v n="$n" -v st="$SERVER_TYPE" -v lt="$LOAD_TYPE" -v sp="${server[2]}" -v lp="${load[2]}" \
		-v loc="$LOCATION" -v d="$dedicated" -v s="$shared" 'BEGIN {
			printf "Plan: %d x %s for the servers, %d x %s for the load, in %s: %.2f per hour before tax, %d dedicated and %d shared vCPUs\n",
				n, st, n, lt, loc, n * (sp + lp), d, s
		}' >&2
	echo "$dedicated $shared"
}

# Waits for ssh, waits for first-boot setup to finish, and turns off the
# automatic updates, so nothing wakes up and takes CPU in the middle of a race.
prepare() { # prepare <public ip>
	local i
	for i in $(seq 1 60); do
		if ssh "${SSH_OPTS[@]}" "root@$1" true 2>/dev/null; then
			break
		fi
		[ "$i" -lt 60 ] || {
			echo "$1: no ssh after 5 minutes" >&2
			return 1
		}
		sleep 5
	done
	ssh "${SSH_OPTS[@]}" "root@$1" sh -s <<'EOF'
cloud-init status --wait >/dev/null 2>&1 || true
systemctl disable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
EOF
}

# Splits a server machine's vCPUs between the server and Postgres, so neither
# takes CPU time from the other: SERVER_CORES for the server, the rest for
# Postgres. vCPUs are taken in physical-core order, so if the machine shows
# hyperthread pairs, both halves of a pair go to the same side. Prints
# "<server cpus> <postgres cpus>", or nothing if there are too few to split.
cpu_split() { # cpu_split <public ip>
	ssh "${SSH_OPTS[@]}" "root@$1" lscpu -p=CPU,CORE,SOCKET |
		grep -v '^#' | sort -t, -k3,3n -k2,2n -k1,1n | cut -d, -f1 |
		awk -v n="$SERVER_CORES" '
			{ cpu[NR] = $1 }
			END {
				if (NR <= n) exit
				for (i = 1; i <= NR; i++) {
					if (i <= n) s = s (s == "" ? "" : ",") cpu[i]
					else d = d (d == "" ? "" : ",") cpu[i]
				}
				print s, d
			}'
}

up() {
	check_tools
	[[ $SERVER_CORES =~ ^[1-9][0-9]*$ ]] || die "SERVER_CORES must be a whole number of vCPUs"
	[ -f "$SSH_KEY" ] || die "no public key at $SSH_KEY (set SSH_KEY)"
	[ -f "$PRIVATE_KEY" ] || die "no private key at $PRIVATE_KEY"

	local key zone_name
	key=$(ssh_key)
	zone_name=$(zone)

	if ! exists network "$NAME"; then
		hcloud network create --name "$NAME" --ip-range 10.0.0.0/16 --label "$LABEL" >/dev/null
		hcloud network add-subnet "$NAME" --network-zone "$zone_name" --type cloud --ip-range 10.0.1.0/24 >/dev/null
		echo "network $NAME: created"
	fi
	# Only ssh comes in from the internet. The servers listen on their private
	# IPs, which the firewall doesn't touch, and Postgres only on localhost.
	if ! exists firewall "$NAME"; then
		hcloud firewall create --name "$NAME" --label "$LABEL" >/dev/null
		hcloud firewall add-rule "$NAME" --direction in --protocol tcp --port 22 \
			--source-ips 0.0.0.0/0 --source-ips ::/0 --description ssh >/dev/null
		hcloud firewall add-rule "$NAME" --direction in --protocol icmp \
			--source-ips 0.0.0.0/0 --source-ips ::/0 --description ping >/dev/null
		echo "firewall $NAME: created"
	fi

	local plan dedicated shared
	plan=$(plan_summary) # a separate assignment, so set -e stops on its die
	read -r dedicated shared <<<"$plan"
	# Global, not local: the EXIT trap runs after this function has returned.
	ERRORS=$(mktemp -d)
	trap 'rm -rf "$ERRORS"' EXIT

	local lang role name type have pids=() created=() failed=0
	for lang in "${LANGS[@]}"; do
		for role in server load; do
			name=bench-$lang-$role
			type=$SERVER_TYPE
			[ "$role" = server ] || type=$LOAD_TYPE
			if exists server "$name"; then
				have=$(hcloud server describe "$name" -o json | jq -r .server_type.name)
				if [ "$have" != "$type" ]; then
					die "$name is a $have, not a $type. Delete it (hcloud server delete $name) and run up again, or set ${role^^}_TYPE=$have"
				fi
				echo "$name: already running"
				continue
			fi
			echo "$name: creating a $type in $LOCATION"
			create_server "$name" "$type" "$key" "$lang" "$role" "$ERRORS/$name" &
			pids+=($!)
			created+=("$name")
		done
	done
	for i in "${pids[@]}"; do
		wait "$i" || failed=1
	done
	if [ "$failed" != 0 ]; then
		echo >&2
		if cat "$ERRORS"/* | grep -q 'limit_exceeded\|limit exceeded'; then
			echo "Hetzner refused a machine because of your account's limits. These machines need" >&2
			echo "$dedicated dedicated and $shared shared vCPUs; the Limits tab of your project in the Hetzner Console" >&2
			echo "shows what your account allows, across all its projects. Ask for more there with" >&2
			echo "Request change (Hetzner doesn't take requests from brand-new accounts), or pick" >&2
			echo "smaller or shared types: shared vCPUs (cpx...) count against a separate limit." >&2
			echo >&2
		fi
		die "some machines weren't created (see above). The ones that were are running and billed by the hour: fix the cause and run up again, or run make hetzner-down"
	fi

	local json
	json=$(hcloud server list -l "$LABEL" -o json)
	public_ip() { jq -r --arg n "$1" '.[] | select(.name == $n) | .public_net.ipv4.ip' <<<"$json"; }

	# A new machine can get an IP address that an old one had, so forget the
	# old host keys for new machines before connecting.
	for name in "${created[@]}"; do
		ssh-keygen -R "$(public_ip "$name")" >/dev/null 2>&1 || true
	done

	echo "waiting for ssh and first-boot setup"
	pids=()
	for lang in "${LANGS[@]}"; do
		for role in server load; do
			prepare "$(public_ip "bench-$lang-$role")" &
			pids+=($!)
		done
	done
	for i in "${pids[@]}"; do
		wait "$i" || failed=1
	done
	[ "$failed" = 0 ] || die "some machines aren't reachable over ssh"

	# Machines of the same type can land on hosts with different CPU
	# generations. The servers must match for a fair race.
	echo
	echo "CPUs:"
	local models=() model split
	for lang in "${LANGS[@]}"; do
		for role in server load; do
			name=bench-$lang-$role
			model=$(ssh "${SSH_OPTS[@]}" "root@$(public_ip "$name")" \
				"echo \$(nproc) x \$(lscpu | sed -n 's/^Model name: *//p')")
			split=""
			if [ "$role" = server ]; then
				models+=("$model")
				SPLIT[$lang]=$(cpu_split "$(public_ip "$name")")
				if [ -n "${SPLIT[$lang]}" ]; then
					split=" · server on ${SPLIT[$lang]% *}, Postgres on ${SPLIT[$lang]#* }"
				else
					split=" · server and Postgres share them"
				fi
			fi
			printf '  %-23s %s%s\n' "$name" "$model" "$split"
		done
	done
	if [ "$(printf '%s\n' "${models[@]}" | sort -u | wc -l)" -gt 1 ]; then
		echo
		echo "WARNING: the server machines have different CPUs, which makes the race unfair."
		echo "Delete the odd one out (hcloud server delete bench-<lang>-server) and run up again."
	fi
	if [ "$(jq '[.[] | (.location.name // .datacenter.location.name)] | unique | length' <<<"$json")" -gt 1 ]; then
		echo
		echo "WARNING: the machines are in more than one location; keep them in one (see status)."
	fi

	write_config "$json"
	echo
	echo "Wrote $CONFIG. Next: make deploy, then make dashboard."
	echo "Machines bill by the hour until you run: make hetzner-down"
}

# Fills in bench.example.json with the machines' addresses. A config from an
# earlier session keeps its JWT secret, title and run settings.
write_config() { # write_config <server list json>
	local json=$1 secret="" args=() lang upper tmp
	if [ -f "$CONFIG" ]; then
		secret=$(jq -r '.targets[0].server.env.JWT_SECRET // empty' "$CONFIG")
	fi
	if [ -z "$secret" ] || [ "$secret" = change-me ]; then
		secret=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
	fi
	for lang in "${LANGS[@]}"; do
		upper=${lang^^}
		upper=${upper//-/_} # zig-epoll -> ZIG_EPOLL
		args+=(-e "s/${upper}_SERVER_PUBLIC_IP/$(jq -r --arg n "bench-$lang-server" '.[] | select(.name == $n) | .public_net.ipv4.ip' <<<"$json")/g")
		args+=(-e "s/${upper}_SERVER_PRIVATE_IP/$(jq -r --arg n "bench-$lang-server" '.[] | select(.name == $n) | .private_net[0].ip' <<<"$json")/g")
		args+=(-e "s/${upper}_LOAD_PUBLIC_IP/$(jq -r --arg n "bench-$lang-load" '.[] | select(.name == $n) | .public_net.ipv4.ip' <<<"$json")/g")
	done
	args+=(-e "s/\"change-me\"/\"$secret\"/g")

	tmp=$(mktemp)
	sed "${args[@]}" "$EXAMPLE" >"$tmp"
	if [ -f "$CONFIG" ]; then
		jq --slurpfile old "$CONFIG" '.run = ($old[0].run // .run) | .title = ($old[0].title // .title)' "$tmp" >"$tmp.2"
		mv "$tmp.2" "$tmp"
	fi
	if [ -n "$SSH_KEY_SET" ]; then
		jq --arg key "$PRIVATE_KEY" '.ssh_args = ["-i", $key]' "$tmp" >"$tmp.2"
		mv "$tmp.2" "$tmp"
	fi
	# Each server's own vCPU split, or none on a machine too small to split.
	local cpus db
	for lang in "${LANGS[@]}"; do
		read -r cpus db <<<"${SPLIT[$lang]:-}"
		jq --arg l "$lang" --arg c "${cpus:-}" --arg d "${db:-}" '
			(.targets[] | select(.name == $l) | .server) |=
				(if $c == "" then del(.cpus, .db_cpus) else .cpus = $c | .db_cpus = $d end)
		' "$tmp" >"$tmp.2"
		mv "$tmp.2" "$tmp"
	done
	if grep -q '_IP\b\|null' "$tmp"; then
		rm -f "$tmp"
		die "couldn't find every machine's address; run status to see what's missing"
	fi
	mv "$tmp" "$CONFIG"
}

status() {
	check_tools
	local json
	json=$(hcloud server list -l "$LABEL" -o json)
	if [ "$(jq length <<<"$json")" = 0 ]; then
		echo "No benchmark machines are running."
		return
	fi
	# Hetzner bills every started hour at the type's hourly price in that
	# location, so "so far" rounds each machine's age up to whole hours.
	jq -r '
		def loc: .location.name // .datacenter.location.name;
		def hourly: loc as $l | [.server_type.prices[]? | select(.location == $l) | .price_hourly.net | tonumber] | first;
		def hours: ((now - (.created | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601)) / 3600 | ceil);
		(["NAME", "TYPE", "LOCATION", "PUBLIC IP", "PRIVATE IP", "HOURS", "PER HOUR"] | @tsv),
		(.[] | [.name, .server_type.name, loc, .public_net.ipv4.ip, (.private_net[0].ip // "-"), hours, (if hourly then (hourly * 10000 | round / 10000) else "?" end)] | @tsv)
	' <<<"$json" | column -t -s $'\t'
	jq -r '
		def loc: .location.name // .datacenter.location.name;
		def hourly: loc as $l | [.server_type.prices[]? | select(.location == $l) | .price_hourly.net | tonumber] | first;
		def hours: ((now - (.created | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601)) / 3600 | ceil);
		if any(.[]; hourly == null) then "\nPrices unavailable here; see the Hetzner console."
		else "\nNow \(map(hourly) | add * 100 | round / 100) per hour, about \(map(hourly * hours) | add * 100 | round / 100) so far, before tax and the IPv4 addresses (in your account currency)." end
	' <<<"$json"
}

down() {
	check_tools
	local names ips
	names=$(hcloud server list -l "$LABEL" -o json | jq -r '.[].name')
	ips=$(hcloud server list -l "$LABEL" -o json | jq -r '.[].public_net.ipv4.ip // empty')
	if [ -n "$names" ]; then
		echo "$names"
		if [ "${1:-}" != -y ]; then
			read -r -p "Delete these machines? [y/N] " answer
			[ "$answer" = y ] || exit 1
		fi
		# shellcheck disable=SC2086 # one name per word
		hcloud server delete $names
		for ip in $ips; do
			ssh-keygen -R "$ip" >/dev/null 2>&1 || true
		done
	fi
	if exists firewall "$NAME"; then
		hcloud firewall delete "$NAME" >/dev/null
		echo "firewall $NAME: deleted"
	fi
	if exists network "$NAME"; then
		hcloud network delete "$NAME" >/dev/null
		echo "network $NAME: deleted"
	fi
	echo "Nothing left running. (Your ssh key stays in Hetzner; it costs nothing.)"
}

case ${1:-} in
up) up ;;
status) status ;;
down) down "${2:-}" ;;
*)
	echo "usage: $0 up|status|down [-y]" >&2
	exit 2
	;;
esac
