#!/usr/bin/env bash
# Resume DeepTMHMM across SignalP-positive isolate proteomes.
# Final output location: D:/WGS_DEEPTMHMM (under WSL: /mnt/d).
set -uo pipefail

# 1. Configuration: edit these paths for another workstation.
INPUT_ROOT="/mnt/f/fusarium WGS/secretome analysis/functional_analysis"
DEEPTMHMM_DIR="/mnt/d/DeepTMHMM-Academic-License-v1.0/DeepTMHMM-Academic-License-v1.0"
OLD_OUTPUT="/mnt/d/WGS_DEEPTMHMM"
NEW_OUTPUT="/mnt/d/WGS_DEEPTMHMM"
PREDICTOR="$DEEPTMHMM_DIR/predict_optimized.py"
LOG_ROOT="$NEW_OUTPUT/_batch_logs"
MIN_FREE_GB=5
MAX_FILES="${MAX_FILES:-0}"

# 2. Preflight checks
if [[ "${CONDA_DEFAULT_ENV:-}" != "secretome" ]]; then
    echo "ERROR: Activate secretome environment first."
    exit 1
fi
for DIR in "$INPUT_ROOT" "$DEEPTMHMM_DIR" "$OLD_OUTPUT"; do
    if [[ ! -d "$DIR" ]]; then
        echo "ERROR: Directory missing: $DIR"
        exit 1
    fi
done
if [[ ! -f "$PREDICTOR" ]]; then
    echo "ERROR: Predictor missing: $PREDICTOR"
    exit 1
fi
if [[ ! "$MAX_FILES" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Invalid MAX_FILES."
    exit 1
fi
mkdir -p "$NEW_OUTPUT" "$LOG_ROOT" || exit 1

# Prevent simultaneous executions of this wrapper.
exec 9>"$LOG_ROOT/.batch.lock"
flock -n 9 || {
    echo "ERROR: Another batch is running."
    exit 1
}

# The local predictor resolves model filenames relative to its working directory.
cd "$DEEPTMHMM_DIR" || exit 1

# 3. Required model files and PyTorch
echo "Checking required models..."
for FILE in \
    esm_model_args.pt \
    esm_model_state_dict.pt \
    deeptmhmm_cv_0.model \
    deeptmhmm_cv_1.model \
    deeptmhmm_cv_2.model \
    deeptmhmm_cv_3.model \
    deeptmhmm_cv_4.model
do
    if [[ ! -s "$FILE" ]]; then
        echo "ERROR: Missing model: $FILE"
        exit 1
    fi
    echo "FOUND: $FILE"
done

python -u -c '
import torch
print("PyTorch:", torch.__version__)
print("CUDA available:", torch.cuda.is_available())
' || exit 1
python "$PREDICTOR" --help >/dev/null || exit 1

# 4. Central logging
STAMP=$(date +%Y%m%d_%H%M%S)
BATCH_LOG="$LOG_ROOT/batch_${STAMP}.log"
exec > >(tee -a "$BATCH_LOG") 2>&1

# 5. Disk space check
check_space() {
    local AVAILABLE REQUIRED
    AVAILABLE=$(df -Pk "$NEW_OUTPUT" | awk 'NR==2 {print $4}')
    REQUIRED=$((MIN_FREE_GB * 1024 * 1024))
    if [[ ! "$AVAILABLE" =~ ^[0-9]+$ ]]; then
        echo "ERROR: Unable to determine available disk space."
        return 1
    fi
    if (( AVAILABLE < REQUIRED )); then
        echo "ERROR: Insufficient free disk space."
        df -h "$NEW_OUTPUT"
        return 1
    fi
    return 0
}

# 6. Validate topology predictions against the input FASTA.
validate_results() {
    local FASTA="$1"
    local DIR="$2"
    [[ -s "$DIR/predicted_topologies.3line" ]] || return 1
    [[ -s "$DIR/TMRs.gff3" ]] || return 1

    python - "$FASTA" "$DIR/predicted_topologies.3line" <<'PY'
import sys

def read_fasta(path):
    records = {}
    pid = None
    with open(path) as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            if line.startswith(">"):
                pid = line[1:].split()[0]
                if pid in records:
                    raise ValueError("Duplicate FASTA ID")
                records[pid] = ""
            elif pid is not None:
                records[pid] += line.upper()
    return records

try:
    proteins = read_fasta(sys.argv[1])
    with open(sys.argv[2]) as handle:
        lines = [x.strip() for x in handle if x.strip()]

    if not proteins or len(lines) % 3:
        raise ValueError("Invalid prediction structure")

    predictions = {}
    for i in range(0, len(lines), 3):
        header, seq, topology = lines[i:i+3]
        if not header.startswith(">"):
            raise ValueError("Invalid prediction header")
        pid = header[1:].split(" | ")[0].split()[0]
        if pid in predictions:
            raise ValueError("Duplicate prediction ID")
        if len(seq) != len(topology):
            raise ValueError("Topology length mismatch")
        predictions[pid] = seq.upper()

    if proteins != predictions:
        raise ValueError("Protein ID or sequence mismatch")

    print("VALIDATED:", len(proteins), "proteins")

except Exception as exc:
    print("VALIDATION FAILED:", exc)
    sys.exit(1)
PY
}

# 7. Clean only a successful direct-child isolate directory.
cleanup_results() {
    local DIR="$1"
    local COUNT
    if [[ "$(dirname "$DIR")" != "$NEW_OUTPUT" ||
          -L "$DIR" ||
          "$DIR" == "$LOG_ROOT" ]]; then
        echo "ERROR: Unsafe cleanup directory."
        return 1
    fi
    [[ -s "$DIR/predicted_topologies.3line" ]] || return 1
    [[ -s "$DIR/TMRs.gff3" ]] || return 1

    echo "Storage before cleanup:"
    du -sh "$DIR"
    find "$DIR" \
        -mindepth 1 -maxdepth 1 \
        ! -name "predicted_topologies.3line" \
        ! -name "TMRs.gff3" \
        -exec rm -rf -- {} + || return 1

    COUNT=$(find "$DIR" -mindepth 1 -maxdepth 1 | wc -l)
    if [[ "$COUNT" -ne 2 ]]; then
        echo "ERROR: Cleanup verification failed."
        return 1
    fi
    echo "Storage after cleanup:"
    du -sh "$DIR"
    echo "Retained files:"
    ls -lh "$DIR"
    echo "CLEANUP SUCCESSFUL"
    return 0
}

# 8. Discover SignalP-positive FASTA files.
mapfile -d '' INPUTS < <(
    find "$INPUT_ROOT" \
        -mindepth 2 -maxdepth 2 \
        -type f -name "signal_positive.faa" \
        -size +0c -print0 | sort -z
)
TOTAL=${#INPUTS[@]}
if (( TOTAL == 0 )); then
    echo "ERROR: No input FASTA files."
    exit 1
fi

COMPLETED_D=0
COMPLETED_OTHER=0
NEWLY_COMPLETED=0
FAILED=0
ATTEMPTED=0
INDEX=0

echo
echo "=============================================="
echo "DEEPTMHMM RESUME WITH AUTOMATIC CLEANUP"
echo "=============================================="
echo "Total isolates: $TOTAL"
echo "Existing results: $OLD_OUTPUT"
echo "New results: $NEW_OUTPUT"
echo "Batch log: $BATCH_LOG"
echo "=============================================="

# 9. Predict only pending isolates.
for FASTA in "${INPUTS[@]}"; do
    ((INDEX+=1))
    ISOLATE=$(basename "$(dirname "$FASTA")")
    OLD_DIR="$OLD_OUTPUT/$ISOLATE"
    NEW_DIR="$NEW_OUTPUT/$ISOLATE"

    echo
    echo "------------------------------------------"
    echo "[$INDEX/$TOTAL] $ISOLATE"
    echo "------------------------------------------"

    # A. Preserve existing completed D: results without modifying them.
    if [[ -s "$OLD_DIR/predicted_topologies.3line" &&
          -s "$OLD_DIR/TMRs.gff3" ]]; then
        echo "SKIPPED: Complete results already exist on D:"
        ((COMPLETED_D+=1))
        continue
    fi

    # B. Retained from the split-drive wrapper for alternative configurations.
    # With OLD_OUTPUT == NEW_OUTPUT, complete results are handled by A.
    if validate_results "$FASTA" "$NEW_DIR"; then
        echo "SKIPPED: Complete results already exist in output directory:"
        if cleanup_results "$NEW_DIR"; then
            ((COMPLETED_OTHER+=1))
        else
            ((FAILED+=1))
            break
        fi
        continue
    fi

    # C. A test limit counts pending predictions, not skipped isolates.
    if (( MAX_FILES > 0 && ATTEMPTED >= MAX_FILES )); then
        echo "Requested test limit reached."
        break
    fi

    # D. Check available storage.
    if ! check_space; then
        ((FAILED+=1))
        break
    fi

    # Archive incomplete results before starting a fresh prediction.
    if [[ -e "$NEW_DIR" ]]; then
        RECOVERY="$NEW_OUTPUT/_incomplete"
        mkdir -p "$RECOVERY" || exit 1
        BACKUP=$(mktemp -d "$RECOVERY/${ISOLATE}_${STAMP}_XXXXXX") || exit 1
        mv -- "$NEW_DIR" "$BACKUP/results" || exit 1
        echo "Previous incomplete results preserved:"
        echo "$BACKUP/results"
    fi

    mkdir -p "$NEW_DIR" || exit 1
    ((ATTEMPTED+=1))
    ISOLATE_LOG="$LOG_ROOT/${ISOLATE}_${STAMP}.log"

    echo "Input: $FASTA"
    echo "Output: $NEW_DIR"
    echo "Started: $(date)"
    echo "Running DeepTMHMM..."

    # E. Run from within the installation directory.
    python -u "$PREDICTOR" \
        --fasta "$FASTA" \
        --output-dir "$NEW_DIR" \
        2>&1 | tee "$ISOLATE_LOG"
    STATUS=${PIPESTATUS[0]}

    # F. Remove intermediates only after prediction and validation succeed.
    if [[ "$STATUS" -eq 0 ]] && validate_results "$FASTA" "$NEW_DIR"; then
        echo
        echo "PREDICTION SUCCESSFUL: $ISOLATE"
        if cleanup_results "$NEW_DIR"; then
            ((NEWLY_COMPLETED+=1))
        else
            ((FAILED+=1))
            break
        fi
    else
        echo "FAILED: $ISOLATE"
        echo "Exit status: $STATUS"
        echo "Intermediate files preserved."
        echo "Log: $ISOLATE_LOG"
        ((FAILED+=1))
        echo "Stopping for investigation."
        break
    fi

    echo
    echo "===== PROGRESS ====="
    echo "Current index: $INDEX/$TOTAL"
    echo "Skipped D: $COMPLETED_D"
    echo "Skipped output directory: $COMPLETED_OTHER"
    echo "Newly completed: $NEWLY_COMPLETED"
    echo "Failed: $FAILED"
    df -h "$NEW_OUTPUT"
done

# 10. Summary
echo
echo "=============================================="
echo "DEEPTMHMM FINAL SUMMARY"
echo "=============================================="
echo "Total isolates: $TOTAL"
echo "Already completed on D: $COMPLETED_D"
echo "Already completed in other output: $COMPLETED_OTHER"
echo "Newly completed: $NEWLY_COMPLETED"
echo "Attempted: $ATTEMPTED"
echo "Failed: $FAILED"
echo "Output: $NEW_OUTPUT"
echo "Batch log: $BATCH_LOG"
echo "Finished: $(date)"
df -h "$NEW_OUTPUT"
echo "=============================================="

if (( FAILED > 0 )); then
    exit 1
fi
