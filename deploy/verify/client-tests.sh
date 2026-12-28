#!/bin/sh
# Client-side checks for a deployed Local Log whose upstream is
# upstream-stub.py. Run from a machine that reaches the deployment the way
# your tools will: through the load balancer, by its address.
#
#   sh client-tests.sh https://llm.internal.example.com
#
# Each check is one a unit test cannot make, because it is about what sits
# between the client and the proxy: a load balancer that times out a slow
# generation, buffers a stream, or rejects a long prompt. Prints one PASS or
# FAIL line per check and exits nonzero if any failed.
#
# LONG=1 adds a five-minute silent response (the idle-timeout check).
set -u
BASE="${1:?usage: client-tests.sh https://your-proxy-address}"
FAILED=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILED=1; }
# -k: verification deployments use a throwaway self-signed certificate.
get() { curl -sk "$@"; }

# 1. The proxy answers its own health check through the load balancer.
code=$(get -m 10 -o /dev/null -w '%{http_code}' "$BASE/healthz")
[ "$code" = 200 ] && pass "healthz answers (200)" || fail "healthz returned $code"

# 2. A generation that says nothing for 45 seconds still arrives. Default
# load-balancer timeouts (20-60 s) turn this into a 504.
out=$(get -m 120 -o /dev/null -w '%{http_code} %{time_total}' "$BASE/v1/slow?s=45" -d '{"model":"fabricated-model"}')
[ "${out%% *}" = 200 ] && pass "45 s silent response arrives (${out#* } s)" ||
	fail "45 s silent response: HTTP ${out%% *} after ${out#* } s (load-balancer timeout too short)"

# 3. A stream arrives as it is produced. A buffering load balancer delivers
# every event at once at the end; the worst lag then equals the stream length.
lag=$(get -N -m 120 "$BASE/v1/sse?n=6&gap=5" | while IFS= read -r line; do
	case "$line" in
	(data:*)
		sent=$(printf '%s' "$line" | sed 's/.*"t":\([0-9.]*\).*/\1/')
		echo "$(date +%s.%N) $sent"
		;;
	esac
done | awk '{ d = $1 - $2; if (d > m) m = d; n++ } END { printf "%d %.1f", n, m }')
n=${lag%% *}; worst=${lag#* }
if [ "$n" = 6 ] && [ "$(echo "$worst" | awk '{ print ($1 < 2) }')" = 1 ]; then
	pass "stream is real-time (6 events, worst lag ${worst} s)"
else
	fail "stream: $n of 6 events, worst lag ${worst} s (response buffering is on, or the stream was cut)"
fi

# 4. A stream that pauses for 40 seconds between events is not cut off.
n=$(get -N -m 150 "$BASE/v1/sse?n=3&gap=40" | grep -c '^data:')
[ "$n" = 3 ] && pass "stream survives 40 s pauses (3 of 3 events)" ||
	fail "stream with 40 s pauses: $n of 3 events (cut by an idle timeout)"

# 5. A 600 KB prompt passes. A web application firewall at default limits
# rejects it.
python3 -c "print('{\"model\":\"fabricated-model\",\"p\":\"' + 'x' * 600000 + '\"}')" >/tmp/locallog-big.json
out=$(get -m 60 "$BASE/v1/echo" --data-binary @/tmp/locallog-big.json)
case "$out" in (*'"request_bytes": 6000'*) pass "600 KB prompt passes" ;;
(*) fail "600 KB prompt rejected: $(printf '%s' "$out" | cut -c1-80)" ;;
esac
rm -f /tmp/locallog-big.json

# 6. Optional: five minutes of silence.
if [ "${LONG:-0}" = 1 ]; then
	out=$(get -m 400 -o /dev/null -w '%{http_code} %{time_total}' "$BASE/v1/slow?s=300" -d '{"model":"fabricated-model"}')
	[ "${out%% *}" = 200 ] && pass "300 s silent response arrives" ||
		fail "300 s silent response: HTTP ${out%% *} after ${out#* } s"
fi

exit $FAILED
