#!/bin/bash
set -Eeuo pipefail

source "$HOME/miniconda3/etc/profile.d/conda.sh"
conda activate secretome

BASE="/mnt/f/fusarium WGS/ALL PROTEINS FOR FUNCTIONAL ANALSYSI"
OUT="/mnt/f/fusarium WGS/secretome analysis/functional_analysis"

mkdir -p "$OUT"

if [ ! -d "$BASE" ]; then
    echo "ERROR: Input folder not found: $BASE"
    exit 1
fi

shopt -s nullglob
FILES=(
    "$BASE"/*.faa "$BASE"/*.fasta "$BASE"/*.fa
    "$BASE"/*.FAA "$BASE"/*.FASTA "$BASE"/*.FA
)

TOTAL=${#FILES[@]}

if [ "$TOTAL" -eq 0 ]; then
    echo "ERROR: No FASTA files found."
    exit 1
fi

declare -A SEEN

for PROT in "${FILES[@]}"; do
    NAME=$(basename "$PROT")
    NAME="${NAME%.*}"

    if [[ -n "${SEEN[$NAME]+x}" ]]; then
        echo "ERROR: Duplicate output name: $NAME"
        exit 1
    fi

    SEEN[$NAME]="$PROT"
done

COMPLETED=0
SKIPPED=0
FAILED=0
COUNT=0

echo "=========================================="
echo "SIGNALP 6 - VALIDATED FUNCTIONAL ANALYSIS"
echo "Input files: $TOTAL"
echo "Input: $BASE"
echo "Output: $OUT"
echo "Subfolders will NOT be processed."
echo "=========================================="

# FUNCTION: VALIDATE EXISTING SIGNALP RESULTS

validate_existing() {

    python - "$1" "$2" "$3" <<'PY'
import sys
from Bio import SeqIO

input_fasta = sys.argv[1]
prediction_file = sys.argv[2]
output_fasta = sys.argv[3]

VALID = set("ACDEFGHIKLMNPQRSTVWYX")

records = list(SeqIO.parse(input_fasta, "fasta"))
record_ids = {record.id for record in records}

if not records:
    raise RuntimeError("Empty input FASTA")

if len(record_ids) != len(records):
    raise RuntimeError("Duplicate input protein IDs")

sp_ids = set()
prediction_ids = set()

with open(prediction_file) as handle:
    for line in handle:

        line = line.rstrip("\r\n")

        if not line.strip() or line.startswith("#"):
            continue

        fields = line.split("\t")

        if len(fields) < 4:
            raise RuntimeError("Invalid SignalP prediction row")

        pid = fields[0].split()[0]
        classification = fields[1].strip()

        if classification not in {"SP", "OTHER"}:
            raise RuntimeError(
                f"Unexpected prediction class: {classification}"
            )

        if pid in prediction_ids:
            raise RuntimeError(
                f"Duplicate prediction ID: {pid}"
            )

        prediction_ids.add(pid)

        if classification == "SP":
            sp_ids.add(pid)

if prediction_ids != record_ids:
    raise RuntimeError(
        "SignalP prediction IDs do not match input FASTA"
    )

expected = {}

for record in records:

    if record.id not in sp_ids:
        continue

    sequence = str(record.seq).upper()

    sequence = "".join(
        aa if aa in VALID else "X"
        for aa in sequence
    )

    expected[record.id] = sequence

existing = list(SeqIO.parse(output_fasta, "fasta"))

observed = {
    record.id: str(record.seq)
    for record in existing
}

if len(existing) != len(expected):
    raise RuntimeError(
        f"SP count mismatch: expected {len(expected)}, "
        f"observed {len(existing)}"
    )

if observed != expected:
    raise RuntimeError(
        "Extracted protein IDs or sequences do not match"
    )

print("Existing results validated")
print("Signal peptide-positive proteins:", len(expected))
PY
}

for PROT in "${FILES[@]}"; do

    COUNT=$((COUNT + 1))

    NAME=$(basename "$PROT")
    NAME="${NAME%.*}"

    DIR="$OUT/$NAME"
    SIGOUT="$DIR/signalp"
    SP="$DIR/signal_positive.faa"
    DONE="$DIR/signalp.done"

    mkdir -p "$DIR"

    INPUT_SIZE=$(stat -c %s "$PROT")
    INPUT_MTIME=$(stat -c %Y "$PROT")

    # CHECK PREVIOUSLY COMPLETED RESULTS

    if [ -f "$DONE" ] &&
       [ -s "$SIGOUT/prediction_results.txt" ] &&
       [ -f "$SP" ] &&
       grep -Fxq "INPUT_SIZE=$INPUT_SIZE" "$DONE" &&
       grep -Fxq "INPUT_MTIME=$INPUT_MTIME" "$DONE"; then

        if validate_existing \
            "$PROT" \
            "$SIGOUT/prediction_results.txt" \
            "$SP"; then

            SKIPPED=$((SKIPPED + 1))

            echo "[$COUNT/$TOTAL] SKIP: $NAME (already completed and validated)"

            continue

        else

            echo "WARNING: Existing results failed validation: $NAME"
            echo "Existing results will be preserved until successful reprocessing."

        fi

    fi

    echo
    echo "[$COUNT/$TOTAL] Processing: $NAME"

    TMP_SIG=$(mktemp -d "$DIR/.signalp_tmp.XXXXXX")
    TMP_INPUT="$DIR/.signalp_input.tmp.$$"
    TMP_SP="$DIR/.signal_positive.tmp.$$"
    TMP_LOG="$DIR/.signalp.log.tmp.$$"

    # STEP 1: VALIDATE FASTA

    if ! python - "$PROT" "$TMP_INPUT" <<'PY'
import sys
from collections import Counter
from Bio import SeqIO
from Bio.Seq import Seq
from Bio.SeqRecord import SeqRecord

source = sys.argv[1]
destination = sys.argv[2]

VALID = set("ACDEFGHIKLMNPQRSTVWYX")

records = list(SeqIO.parse(source, "fasta"))

if not records:
    raise RuntimeError("No FASTA records found")

record_ids = [record.id for record in records]

if len(record_ids) != len(set(record_ids)):
    raise RuntimeError("Duplicate protein IDs found")

cleaned = []
replacements = Counter()
modified = 0

for record in records:

    original = str(record.seq).upper()

    if not original:
        raise RuntimeError(f"Empty protein: {record.id}")

    sequence = []

    for aa in original:

        if aa in VALID:
            sequence.append(aa)

        else:
            sequence.append("X")
            replacements[aa] += 1

    sequence = "".join(sequence)

    if len(sequence) != len(original):
        raise RuntimeError(
            f"Length changed: {record.id}"
        )

    if sequence != original:
        modified += 1

    cleaned.append(
        SeqRecord(
            Seq(sequence),
            id=record.id,
            name=record.name,
            description=record.description
        )
    )

SeqIO.write(cleaned, destination, "fasta")

verified = list(SeqIO.parse(destination, "fasta"))

if len(verified) != len(records):
    raise RuntimeError("FASTA record count changed")

for record in verified:

    invalid = set(str(record.seq)) - VALID

    if invalid:
        raise RuntimeError(
            f"Invalid characters in {record.id}: {invalid}"
        )

print("FASTA validation successful")
print("Input proteins:", len(records))
print("Validated proteins:", len(verified))
print("Modified proteins:", modified)
print("Replacements:", dict(replacements))
print("Total characters replaced:", sum(replacements.values()))
print("Invalid characters remaining: 0")
PY
    then

        FAILED=$((FAILED + 1))
        STAMP=$(date +%Y%m%d_%H%M%S)

        mv "$TMP_SIG" "$DIR/signalp_failed_$STAMP"

        if [ -f "$TMP_LOG" ]; then
            mv "$TMP_LOG" "$DIR/signalp_failed_$STAMP.log"
        fi

        [ ! -f "$TMP_INPUT" ] || \
            mv "$TMP_INPUT" "$DIR/signalp_input_failed_$STAMP.faa"

        echo "FAILED: FASTA validation for $NAME"

        continue

    fi

    # STEP 2: SIGNALP PREDICTION

    if ! python -m signalp.predict \
        --fastafile "$TMP_INPUT" \
        --organism euk \
        --output_dir "$TMP_SIG" \
        --format none \
        --mode fast \
        --bsize 32 > "$TMP_LOG" 2>&1; then

        FAILED=$((FAILED + 1))
        STAMP=$(date +%Y%m%d_%H%M%S)

        mv "$TMP_SIG" "$DIR/signalp_failed_$STAMP"
        mv "$TMP_LOG" "$DIR/signalp_failed_$STAMP.log"
        mv "$TMP_INPUT" "$DIR/signalp_input_failed_$STAMP.faa"

        echo "FAILED: SignalP for $NAME"

        continue

    fi

    if [ ! -s "$TMP_SIG/prediction_results.txt" ]; then

        FAILED=$((FAILED + 1))
        STAMP=$(date +%Y%m%d_%H%M%S)

        mv "$TMP_SIG" "$DIR/signalp_failed_$STAMP"
        mv "$TMP_LOG" "$DIR/signalp_failed_$STAMP.log"
        mv "$TMP_INPUT" "$DIR/signalp_input_failed_$STAMP.faa"

        echo "FAILED: prediction_results.txt missing for $NAME"

        continue

    fi

    # STEP 3: EXTRACT SIGNAL PEPTIDE POSITIVES
    # CORRECTED TAB-SEPARATED PARSING

    if ! INPUT_FASTA="$TMP_INPUT" \
         PREDICTION_FILE="$TMP_SIG/prediction_results.txt" \
         OUTPUT_FASTA="$TMP_SP" \
         python - <<'PY'
import os
from Bio import SeqIO

input_fasta = os.environ["INPUT_FASTA"]
prediction_file = os.environ["PREDICTION_FILE"]
output_fasta = os.environ["OUTPUT_FASTA"]

sp_ids = set()
prediction_ids = set()

with open(prediction_file) as handle:

    for line in handle:

        line = line.rstrip("\r\n")

        if not line.strip() or line.startswith("#"):
            continue

        # CORRECTED: split only at tab characters
        fields = line.split("\t")

        if len(fields) < 4:
            raise RuntimeError(
                f"Invalid SignalP prediction row: {line}"
            )

        # Extract protein ID without its description
        pid = fields[0].split()[0]

        classification = fields[1].strip()

        if classification not in {"SP", "OTHER"}:
            raise RuntimeError(
                f"Unexpected prediction class: {classification}"
            )

        if pid in prediction_ids:
            raise RuntimeError(
                f"Duplicate SignalP prediction ID: {pid}"
            )

        prediction_ids.add(pid)

        if classification == "SP":
            sp_ids.add(pid)

records = list(SeqIO.parse(input_fasta, "fasta"))

record_ids = {record.id for record in records}

if not records:
    raise RuntimeError("Empty validated FASTA")

if len(record_ids) != len(records):
    raise RuntimeError("Duplicate FASTA protein IDs")

missing = prediction_ids - record_ids

if missing:
    raise RuntimeError(
        f"SignalP IDs not found in validated FASTA: "
        f"{list(missing)[:5]}"
    )

unpredicted = record_ids - prediction_ids

if unpredicted:
    raise RuntimeError(
        f"Proteins missing from SignalP predictions: "
        f"{list(unpredicted)[:5]}"
    )

selected = [
    record for record in records
    if record.id in sp_ids
]

if len(selected) != len(sp_ids):
    raise RuntimeError(
        "Extracted SP protein count does not match predictions"
    )

SeqIO.write(selected, output_fasta, "fasta")

# VERIFY THE EXTRACTED FASTA

verified = list(SeqIO.parse(output_fasta, "fasta"))

if len(verified) != len(sp_ids):
    raise RuntimeError(
        "Written FASTA protein count does not match predictions"
    )

verified_ids = {
    record.id for record in verified
}

if verified_ids != sp_ids:
    raise RuntimeError(
        "Written FASTA IDs do not match SP prediction IDs"
    )

expected_sequences = {
    record.id: str(record.seq)
    for record in selected
}

observed_sequences = {
    record.id: str(record.seq)
    for record in verified
}

if expected_sequences != observed_sequences:
    raise RuntimeError(
        "Extracted FASTA sequences do not match validated input"
    )

print("Input proteins:", len(records))
print("Total SignalP predictions:", len(prediction_ids))
print("SignalP OTHER proteins:", len(prediction_ids) - len(sp_ids))
print("SignalP predicted SP proteins:", len(sp_ids))
print("Signal peptide-positive proteins:", len(selected))
print("Verified extracted proteins:", len(verified))
print("Extraction validation: PASSED")
print("SignalP-positive FASTA created:", output_fasta)

if not selected:
    print("WARNING: SignalP genuinely predicted zero SP proteins")
PY
    then

        FAILED=$((FAILED + 1))
        STAMP=$(date +%Y%m%d_%H%M%S)

        mv "$TMP_SIG" "$DIR/signalp_failed_$STAMP"
        mv "$TMP_LOG" "$DIR/signalp_failed_$STAMP.log"
        mv "$TMP_INPUT" "$DIR/signalp_input_failed_$STAMP.faa"

        rm -f "$TMP_SP"

        echo "FAILED: FASTA extraction for $NAME"

        continue

    fi

    # STEP 4: PUBLISH SUCCESSFUL RESULTS

    STAMP=$(date +%Y%m%d_%H%M%S)

    if [ -e "$SIGOUT" ]; then
        mv "$SIGOUT" "$DIR/signalp_backup_$STAMP"
    fi

    if [ -e "$SP" ]; then
        mv "$SP" "$DIR/signal_positive_backup_$STAMP.faa"
    fi

    if [ -e "$DONE" ]; then
        mv "$DONE" "$DIR/signalp.done.backup_$STAMP"
    fi

    if [ -e "$DIR/signalp.log" ]; then
        mv "$DIR/signalp.log" "$DIR/signalp_previous_$STAMP.log"
    fi

    mv "$TMP_SIG" "$SIGOUT"
    mv "$TMP_SP" "$SP"
    mv "$TMP_LOG" "$DIR/signalp.log"

    # Remove temporary validated FASTA after successful completion.

    rm -f "$TMP_INPUT"

    {
        echo "INPUT_SIZE=$INPUT_SIZE"
        echo "INPUT_MTIME=$INPUT_MTIME"
        echo "VALIDATION=completed"
        echo "EXTRACTION_VALIDATION=completed"
        echo "COMPLETED=$(date)"
    } > "$DONE"

    COMPLETED=$((COMPLETED + 1))

    echo "COMPLETED: $NAME"

done

echo
echo "=========================================="
echo "SIGNALP RUN SUMMARY"
echo "Total input files: $TOTAL"
echo "Newly completed: $COMPLETED"
echo "Already completed/skipped: $SKIPPED"
echo "Failed: $FAILED"
echo "Output folder: $OUT"
echo "=========================================="

if [ "$FAILED" -gt 0 ]; then
    exit 1
fi
