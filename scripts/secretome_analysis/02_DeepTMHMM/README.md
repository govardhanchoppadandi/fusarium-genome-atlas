# DeepTMHMM Batch Analysis for Fusarium Secretome Prediction

A standardized, resumable Bash wrapper for running DeepTMHMM on SignalP-positive protein sequences from multiple fungal isolates. The workflow skips completed isolates, validates newly generated predictions, and automatically removes intermediate files to reduce disk usage.

## DeepTMHMM installation

DeepTMHMM Academic License v1.0 was obtained using the following academic-license request form:

[Request DeepTMHMM academic access](https://forms.cloud.microsoft/Pages/ResponsePage.aspx?id=rURVGECW5U69G3ew50KVeHoV9Bi7sdNBnLmAyRfuhiJUM1lRRVY0MExIMEU1V0UxN1ZDVkFFUzlVQi4u)

Download and install DeepTMHMM according to the instructions provided with the authorized distribution. This repository contains the standardized batch wrapper, not the DeepTMHMM software or licensed model weights. The wrapper uses the locally available `predict_optimized.py` supporting `--fasta` and `--output-dir`.

## Requirements

- Linux or Windows Subsystem for Linux (WSL)
- Bash 4.4+, GNU coreutils, findutils and util-linux (`flock`)
- Python 3 and PyTorch
- Conda environment named `secretome` with the dependencies required by DeepTMHMM
- An authorized DeepTMHMM installation containing the local predictor and the following files:

```text
esm_model_args.pt
esm_model_state_dict.pt
deeptmhmm_cv_0.model
deeptmhmm_cv_1.model
deeptmhmm_cv_2.model
deeptmhmm_cv_3.model
deeptmhmm_cv_4.model
```

## Input files

Run SignalP before using this script. Organize the SignalP-positive protein FASTA files as follows:

```text
functional_analysis/
├── isolate_1/
│   └── signal_positive.faa
├── isolate_2/
│   └── signal_positive.faa
└── isolate_3/
    └── signal_positive.faa
```

## Configuration

Edit the configuration block in the script to match your installation and data locations. The default paths are from the WSL analysis environment:

| Variable | Path |
| --- | --- |
| INPUT_ROOT | `/mnt/f/fusarium WGS/secretome analysis/functional_analysis` |
| DEEPTMHMM_DIR | `/mnt/d/DeepTMHMM-Academic-License-v1.0/DeepTMHMM-Academic-License-v1.0` |
| OLD_OUTPUT | `/mnt/d/WGS_DEEPTMHMM` |
| NEW_OUTPUT | `/mnt/d/WGS_DEEPTMHMM` |

Both existing and new results use the same destination, `D:\WGS_DEEPTMHMM`. Logs are stored in `_batch_logs` within this destination.

## Usage

Activate the environment and make the script executable:

```bash
conda activate secretome
chmod +x run_deeptmhmm_clean_resume.sh
mkdir -p /mnt/d/WGS_DEEPTMHMM
```

Test one pending isolate:

```bash
MAX_FILES=1 bash run_deeptmhmm_clean_resume.sh
```

Run all pending isolates or resume an interrupted batch:

```bash
MAX_FILES=0 bash run_deeptmhmm_clean_resume.sh
```

Do not run multiple predictors against the same output directories.

## Workflow

1. Check the DeepTMHMM installation, model files, PyTorch and available disk space.
2. Identify non-empty SignalP-positive FASTA files.
3. Skip isolates for which both final non-empty output files already exist.
4. Execute DeepTMHMM for each pending isolate from the installation directory.
5. Validate newly generated topology predictions against input protein IDs and sequences and check topology lengths.
6. After successful prediction and validation, delete all intermediate files in the isolate directory.
7. Retain the two final output files and proceed to the next isolate.

## Output

```text
WGS_DEEPTMHMM/
├── isolate_1/
│   ├── predicted_topologies.3line
│   └── TMRs.gff3
├── isolate_2/
│   ├── predicted_topologies.3line
│   └── TMRs.gff3
├── _batch_logs/
└── _incomplete/     # created only when necessary
```

- `predicted_topologies.3line`: Protein sequences and predicted residue-level topologies.
- `TMRs.gff3`: Predicted topology region annotations.
- `_batch_logs/`: Batch and isolate-specific execution logs.
- `_incomplete/`: Archived partial results from previous interrupted attempts.

The cleanup permanently removes embeddings, probabilities, plots and all other intermediate files from newly successful isolate folders. Keep only pipeline-generated files in these directories.

## Resume and validation

Existing folders with both non-empty final files are skipped without modification. Interrupted or incomplete isolates are restarted, with previous partial results archived separately. Failed predictions are preserved for troubleshooting. New topology files are checked against the input FASTA; existing results and GFF3 contents require separate detailed validation if needed.

The script checks for at least 5 GiB of available storage before starting a pending isolate. Monitor storage using `df -h /mnt/d`. Previously completed results on another drive should be transferred and checked before resuming on D:.

## Scope and reference

This repository covers DeepTMHMM batch topology prediction after SignalP. Secretome filtering and effector prediction are separate downstream stages.

Hallgren J, et al. (2022). DeepTMHMM predicts alpha and beta transmembrane proteins using deep neural networks. *bioRxiv*. [https://doi.org/10.1101/2022.04.08.487609](https://doi.org/10.1101/2022.04.08.487609).

DeepTMHMM and its model files remain subject to their applicable license.
