#!/bin/sh
# One-shot Qwen4 preparation for the Intel Arc Docker image.
#
# The stock SYCL image's `strata launch` refuses to build Qwen4 for Arc;
# it expects the Intel-prepared trunk view, pack, tokenizer, expert profile
# and MTP runtime. This script uses the image's own Terminal tools (CPU only)
# to make them under /data. It is idempotent: each step is skipped when its
# output already exists.
set -eu

PY=/opt/strata/terminal/python/bin/python3
TOOLS=/opt/strata/terminal/tools

DATA=/data
MODEL="$DATA/models/qwen4"
PACK="$DATA/Strata-data/packs/qwen4-35b-a3b-ud-q4_k_xl"
PACK_ALIAS="$DATA/Strata-data/packs/pack-UD-Q4_K_XL"
MTP="$DATA/Strata-data/mtp/rt"
MTP_ALIAS="$DATA/Strata-data/mtp-rt"

# The shared HF cache already holds this revision. `refs/main` is the HF cache
# pointer; STRATA_HF_REV can override it. The Compose file used 3260a77d….
HF_REV="${STRATA_HF_REV:-}"
if [ -z "$HF_REV" ] && [ -f /hf-cache/refs/main ]; then
    HF_REV=$(tr -d '\r\n' < /hf-cache/refs/main)
fi
HF_REV="${HF_REV:-3260a77d6f04ad2a5b227b1915b6a1d148140fad}"
HF="/hf-cache/snapshots/$HF_REV/UD-Q4_K_XL"
SHARD1="$HF/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf"
SHARD2="$HF/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf"

[ -f "$SHARD1" ] || { echo "missing $SHARD1" >&2; exit 2; }
[ -f "$SHARD2" ] || { echo "missing $SHARD2" >&2; exit 2; }

mkdir -p "$MODEL" "$PACK" "$MTP"

# The model folder must be writable: qwen4_split_gguf.py writes trunk40.gguf
# beside the shards. The shards themselves stay in the read-only HF cache.
ln -sfn "$SHARD1" "$MODEL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf"
ln -sfn "$SHARD2" "$MODEL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf"
if [ -f "$HF/mmproj-BF16.gguf" ]; then
    ln -sfn "$HF/mmproj-BF16.gguf" "$MODEL/mmproj-BF16.gguf"
fi

if [ ! -f "$MODEL/trunk40.gguf" ]; then
    echo "==> trunk40.gguf"
    rm -f "$MODEL/trunk40.gguf.tmp"
    "$PY" "$TOOLS/qwen4_split_gguf.py" \
        --gguf "$MODEL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf" \
        --out "$MODEL/trunk40.gguf.tmp"
    mv "$MODEL/trunk40.gguf.tmp" "$MODEL/trunk40.gguf"
fi

if [ ! -f "$PACK/tokenizer/tokenizer.json" ]; then
    echo "==> pack"
    rm -rf "$PACK"
    mkdir -p "$PACK"
    "$PY" "$TOOLS/iq_pack.py" \
        --gguf "$MODEL/trunk40.gguf" \
        --out "$PACK" \
        --compat-bf16
    echo "==> tokenizer"
    "$PY" "$TOOLS/strata_tokenizer.py" \
        --gguf "$MODEL/trunk40.gguf" \
        --out "$PACK/tokenizer" \
        --check
fi

if [ ! -f "$PACK/expert-profile-40x256.bin" ]; then
    echo "==> expert profile"
    # The image ships qwen4_neutral_profile.py, not make_profile.py; write the
    # same 40x256 STRP v1 neutral profile inline so no tool path is needed.
    "$PY" - "$PACK/expert-profile-40x256.bin" <<'PY'
import struct
import sys

NL, NE = 40, 256
ranked = [(layer, expert) for expert in range(NE) for layer in range(NL)]
table = [[-1] * NE for _ in range(NL)]
for slot, (layer, expert) in enumerate(ranked):
    table[layer][expert] = slot

with open(sys.argv[1], "wb") as f:
    f.write(b"STRP" + struct.pack("<5I", 1, NL, NE, len(ranked), len(ranked)))
    for layer, expert in ranked:
        f.write(struct.pack("<HH", layer, expert))
    for layer in range(NL):
        f.write(struct.pack("<%di" % NE, *table[layer]))
print("wrote %s: %d ranked pairs" % (sys.argv[1], len(ranked)))
PY
fi

if [ ! -f "$MTP/dense.bin" ] || [ ! -f "$MTP/experts.bin" ]; then
    echo "==> MTP runtime"
    rm -rf "$MTP"
    mkdir -p "$MTP"
    MTP_TOOL="$TOOLS/qwen4_mtp_rt.py"
    if [ ! -f "$MTP_TOOL" ]; then
        MTP_TOOL="$TOOLS/mtp_qwen4_rt.py"
    fi
    "$PY" "$MTP_TOOL" \
        --gguf "$MODEL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf" \
        --out "$MTP" \
        --experts native
fi

# The Control/config names differ between builds: accept both spellings.
ln -sfn "$PACK" "$PACK_ALIAS"
ln -sfn "$MTP" "$MTP_ALIAS"

echo "prepared: $MODEL $PACK $MTP"
