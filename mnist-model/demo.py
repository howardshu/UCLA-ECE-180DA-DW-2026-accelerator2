"""Generate MNIST vectors and verify them with the prebuilt Verilator team bench."""

import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import numpy as np

from mnist_data import add_data_args, load_data, sha256

LAYERS = ("a1", "p1", "a2", "p2")


def check_dataset(recorded, loaded):
    for key in ("format", "sha256"):
        if loaded.get(key) != recorded.get(key):
            raise ValueError("Test dataset does not match the format and hashes in the manifest")
    for name, digest in loaded.get("files", {}).items():
        if recorded.get("files", {}).get(name) != digest:
            raise ValueError(f"Test data hash differs from the manifest: {name}")


def write_vectors(ref, directory, image, weight_file, param_file, weights, params):
    directory.mkdir()
    pixels = image.ravel().tolist()
    img_mem = pixels + [0] * (2048 - len(pixels))
    result = ref.run(img_mem, weights, params, 0)
    ref.write_hex(directory / "img_mem.hex", img_mem, 8)
    shutil.copyfile(weight_file, directory / weight_file.name)
    shutil.copyfile(param_file, directory / param_file.name)
    for layer in LAYERS:
        ref.write_hex(directory / f"golden_{layer}.hex", result[layer], 8)
    ref.write_hex(directory / "expected.hex", ref.expected_res(result), 32)


def run_rtl(simulator, root, sample, rtl_dir):
    result = subprocess.run(
        [str(simulator), f"+vectors={root}", f"+only={sample}", "+offset=0", "+phases"],
        cwd=rtl_dir, capture_output=True, text=True, timeout=30,
    )
    log_file = root / sample / "rtl.log"
    log = result.stdout + result.stderr
    log_file.write_text(log)
    match = re.search(rf"^\s*ok\s+{re.escape(sample)}\s+result\s+(\d+)\s+cycles\s*$", log, re.M)
    if result.returncode or not re.search(r"^TB_TEAM PASS \(1 checks\)$", log, re.M) or not match:
        raise RuntimeError(f"RTL check failed for {sample}; see {log_file}")
    return int(match[1])


def show_image(image):
    levels = " .:-=+*#%@"
    print("+" + "-" * 28 + "+")
    for row in image:
        print("|" + "".join(levels[int(pixel) * (len(levels) - 1) // 255] for pixel in row) + "|")
    print("+" + "-" * 28 + "+")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    add_data_args(parser)
    selection = parser.add_mutually_exclusive_group(required=True)
    selection.add_argument("--index", type=int, help="zero-based official test index")
    selection.add_argument("--suite", action="store_true", help="first official test index of each true digit")
    parser.add_argument("--run", type=Path, default=Path("runs/mnist"), help="training output directory")
    parser.add_argument("--rtl-dir", type=Path, default=Path(__file__).resolve().parent.parent /
                        "OoOFinalProject-Files")
    parser.add_argument("--simulator", type=Path, help="default: <rtl-dir>/build/wave/Vtb")
    args = parser.parse_args()
    rtl_dir = args.rtl_dir.resolve()
    simulator = (args.simulator or rtl_dir / "build/wave/Vtb").resolve()
    if not simulator.is_file():
        parser.error(f"simulator missing at {simulator}; run make wave VEC=v2_random in {rtl_dir}")

    manifest = json.loads((args.run / "manifest.json").read_text())
    sys.path.insert(0, str(rtl_dir / "model"))
    import cnn_ref as ref

    datasets, source = load_data(args, test_only=True)
    check_dataset(manifest["dataset"], source)
    images, labels = datasets["test"]
    if args.index is not None and not 0 <= args.index < len(images):
        parser.error(f"--index must be between 0 and {len(images) - 1}")
    indices = ([int(np.flatnonzero(labels == digit)[0]) for digit in range(10)]
               if args.suite else [args.index])
    weight_file, param_file = (args.run / "wgt_mem.hex", args.run / "param_mem.hex")
    for path in (weight_file, param_file):
        if sha256(path) != manifest["quantization"]["export_sha256"][path.name]:
            raise ValueError(f"{path} differs from the checkpoint export recorded in the manifest")
    weights = ref.read_hex(weight_file, 8)
    params = ref.read_hex(param_file, 32)

    if not args.suite:
        print(f"MNIST test index {args.index}")
        show_image(images[args.index])
    vector_parent = args.run / "vectors"
    vector_parent.mkdir(exist_ok=True)
    root = Path(tempfile.mkdtemp(prefix="suite-" if args.suite else "demo-", dir=vector_parent)).resolve()
    (root / "v0_box").symlink_to(rtl_dir / "tb/vectors/v0_box", target_is_directory=True)
    checks = [*LAYERS, "logits[0:10]", "argmax", "completion_magic"]
    results = []
    for index in indices:
        sample = f"mnist_{index:05d}"
        write_vectors(ref, root / sample, images[index], weight_file, param_file, weights, params)
        cycles = run_rtl(simulator, root, sample, rtl_dir)
        # The bench has matched RES_ARGMAX against expected.hex at this point.
        prediction = ref.read_hex(root / sample / "expected.hex")[10]
        label = int(labels[index])
        results.append({"index": index, "true_label": label, "rtl_verified_prediction": prediction,
                        "correct": prediction == label, "cycles": cycles,
                        "bit_exact": checks, "log": f"{sample}/rtl.log"})
        print(f"Index {index:5} | RTL-verified prediction {prediction} | true label {label} "
              f"| {cycles:,} cycles")
    correct = sum(row["correct"] for row in results)
    report = {"simulator": str(simulator), "simulator_sha256": sha256(simulator),
              "bit_exact_passed": len(results), "ground_truth_correct": correct,
              "total": len(results), "samples": results}
    report_path = root / "rtl_report.json"
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    if args.suite:
        print(f"RTL matches: {len(results)}/{len(indices)} | correct labels: {correct}/{len(indices)}")
    print(f"Report: {report_path}")


if __name__ == "__main__":
    main()
