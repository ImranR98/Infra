#!/bin/sh
# Serve Qwen4 with the Control's `strata serve` instead of `strata launch`.
#
# The SYCL engine 0.1.74 rejects the launch-time `--stage-timing` probe that
# the newer Control adds, so the launch exits before the engine loads. The
# benchmark path is `strata serve --profile`: it starts the same Control server
# and the same engine, without the launch probe. We reuse the run config the
# one-time launch wrote, strip server-only flags such as `--stage-timing` and
# `--lazy-load` from its engine args, drop any API key, and start it.
set -eu

PY=/opt/strata/terminal/python/bin/python3
CONFIG=/data/install/strata-qwen4-35b-a3b-ud-q4_k_xl.json
SERVE=/data/install/strata-qwen4-serve.json

[ -f "$CONFIG" ] || {
    echo "missing $CONFIG" >&2
    echo "run the one-time launch once (the prepare service has already made the model files)" >&2
    exit 2
}

"$PY" - "$CONFIG" "$SERVE" <<'PY'
import json
import os
import sys

src, dst = sys.argv[1], sys.argv[2]
cfg = json.load(open(src, encoding="utf-8-sig"))

args = []
i = 0
src_args = [str(a) for a in (cfg.get("args") or [])]
# Server-only settings that must never reach the engine's command line. The
# 0.2.27 launch writes --lazy-load into "args" when STRATA_SET names lazy-load;
# engine 0.1.74 has no such flag and exits 2 with "unknown argument:
# --lazy-load" on the first request. --stage-timing is the same class: the
# launch probe's flag, rejected by this engine. Strip the flag and, for the
# flags that take a value, the value too.
server_only = {
    "--stage-timing": True,
    "--lazy-load": True,
    "--idle-unload": True,
    "--min-free-vram-mib": True,
    "--before-load": True,
}
while i < len(src_args):
    takes_value = server_only.get(src_args[i])
    if takes_value is not None:
        i += 1
        if takes_value and i < len(src_args) and not src_args[i].startswith("--"):
            i += 1
        continue
    args.append(src_args[i])
    i += 1


def set_arg(argv, flag, value):
    if flag in argv:
        argv[argv.index(flag) + 1] = str(value)
    else:
        argv += [flag, str(value)]


# 512K: Qwen4-35B-A3B is native 1M, so this is inside the model's window. The
# real limit is the 62 GiB shared pool (int8 KV is ~5.2 GiB at 512K, plus the
# model, expert arena, MTP and desktop). The launcher's "trained on 256K"
# warning is a generic context check, not this model's card.
#
# High-context/compaction verify failures are upstream engine issues in 0.1.74;
# the PLE-row failure is tracked here:
#   https://github.com/Niko1221/Strata/issues/8568
set_arg(args, "--max-context", 524288)
# At 512K, auto-sizing leaves ~8.9k of the 10,240 experts in VRAM and serves the
# rest from the CPU; that produces broken output and verify timeouts. Fill the
# whole profile and use the file-backed expert mode so the host arena is not
# pinned in RAM (the engine warned it was 3 GiB short at the default headroom).
set_arg(args, "--expert-cache", "10240")
if "--mmap-experts" not in args:
    args.append("--mmap-experts")
cfg["args"] = args
cfg["cwd"] = "/opt/strata/terminal"

# Server-side resource policy: never load before a request, unload after 15
# minutes idle, and refuse to load while another GPU workload owns the iGPU.
cfg["lazy_load"] = True
cfg["idle_unload_s"] = 900
cfg["min_free_vram_mib"] = 14000

# MTP was dropped from the run config by the launch; restore it explicitly.
cfg["drafting"] = "mtp"
cfg["qwen4_mtp"] = "/data/Strata-data/mtp/rt"
cfg["qwen4_mtp_mode"] = "on"
cfg["qwen4_mtp_spec"] = 4

# The B390 iGPU needs the MMQ prefill path off; without this a long prompt
# dies with an IGC floating-point exception.
env = dict(cfg.get("env") or {})
env["STRATA_PREFILL_MMQ"] = "0"
# The 512K cache needs the full expert profile; the default 6 GiB system
# headroom caps it below 10,240. The file-backed mode above keeps the arena
# out of pinned RAM, so the engine can use the full VRAM cache.
env["STRATA_UMA_HEADROOM_GIB"] = "0"
cfg["env"] = env

cfg["reasoning_effort"] = "high"

# Qwen4's thinking-mode card leaves presence_penalty at 0.0. Local agent
# sessions can then settle into a repeated word or phrase. Raise the documented
# anti-repetition knob while keeping the card's temperature/top_p/top_k.
sampling = dict(cfg.get("sampling") or {})
sampling["presence_penalty"] = 1.0
sampling["penalty_last_n"] = 128
cfg["sampling"] = sampling

# Strata's loop guards: restart a reply once when its reasoning repeats whole
# passages, and end a single token repeated 128 times in a row. Both are server
# keys, not engine flags.
cfg["reasoning_loop_recovery"] = "recover"
cfg["repeat_stop_tokens"] = 128

# Localhost only (Compose publishes 127.0.0.1:8091): no API key. Drop any key
# a one-time launch or an older wrapper left in the run config, and remove the
# stale state key the image's healthcheck/monitor used to read. The server then
# prints its "no API key" warning, which is expected on a loopback-only port.
cfg.pop("api_key", None)
try:
    os.remove("/data/state/api-key")
except FileNotFoundError:
    pass

tmp = dst + ".tmp"
with open(tmp, "w") as f:
    json.dump(cfg, f, indent=1)
os.chmod(tmp, 0o600)
os.replace(tmp, dst)
PY

# Stock telemetry has no package-sensor fallback for an integrated GPU. Append
# the small patch once; the container filesystem is recreated with the image.
TELEMETRY=/opt/strata/terminal/serve/telemetry.py
PATCH=/opt/strata-qwen4/strata-telemetry.py
if [ -f "$TELEMETRY" ] && [ -f "$PATCH" ] && ! grep -q 'STRATA_TELEMETRY_PATCH' "$TELEMETRY"; then
    if cat "$PATCH" >> "$TELEMETRY"; then
        echo "telemetry patch: applied" >&2
    else
        echo "warning: could not append telemetry patch" >&2
    fi
fi

exec /usr/local/bin/strata serve \
    --profile "$SERVE" \
    --host 0.0.0.0 \
    --port 8090 \
    --parallel 1 \
    --shutdown-timeout 60
