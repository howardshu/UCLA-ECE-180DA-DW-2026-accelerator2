"""Train the 796-parameter accelerator CNN and export its integer checkpoint."""

import argparse
from copy import deepcopy
import json
from pathlib import Path
import platform
import subprocess
import sys

import numpy as np
import torch
from torch import nn

from mnist_data import add_data_args, load_data, sha256
from mnist_integer import calibrate, evaluate, unpack, verify_reference


class CNN(nn.Module):
    def __init__(self):
        super().__init__()
        self.conv1 = nn.Conv2d(1, 3, 5)
        self.conv2 = nn.Conv2d(3, 3, 5)
        self.fc = nn.Linear(48, 10)
        self.pool = nn.MaxPool2d(2)

    def forward(self, x):
        x = self.pool(self.conv1(x).relu())
        x = self.pool(self.conv2(x).relu())
        return self.fc(x.reshape(-1, 48))


def tensors(pair):
    images, labels = pair
    return torch.from_numpy(images.copy()).unsqueeze(1).float().div_(255), torch.from_numpy(labels)


@torch.inference_mode()
def float_metrics(model, images, labels):
    correct = 0
    loss = 0.0
    for x, y in zip(images.split(512), labels.split(512)):
        logits = model(x)
        correct += int((logits.argmax(dim=1) == y).sum())
        loss += nn.functional.cross_entropy(logits, y, reduction="sum").item()
    return {"correct": correct, "total": len(labels), "accuracy": correct / len(labels),
            "cross_entropy": loss / len(labels)}


def train(args, data):
    torch.manual_seed(args.seed)
    torch.set_num_threads(args.threads)
    torch.use_deterministic_algorithms(True)
    x, y = tensors(data)
    order = np.random.default_rng(args.seed).permutation(len(x))
    val = order[:args.val_size]
    training = torch.from_numpy(order[args.val_size:])
    val_x, val_y = x[val], y[val]
    model = CNN().to(memory_format=torch.channels_last)
    optimizer = torch.optim.AdamW(model.parameters(), lr=args.lr)
    scheduler = torch.optim.lr_scheduler.CosineAnnealingLR(optimizer, T_max=args.epochs)
    generator = torch.Generator().manual_seed(args.seed)
    best_score = (-1, float("-inf"))
    history = []

    for epoch in range(1, args.epochs + 1):
        model.train()
        for ids in training[torch.randperm(len(training), generator=generator)].split(args.batch_size):
            optimizer.zero_grad(set_to_none=True)
            loss = nn.functional.cross_entropy(model(x[ids]), y[ids])
            loss.backward()
            optimizer.step()
        scheduler.step()
        model.eval()
        metrics = float_metrics(model, val_x, val_y)
        history.append({"epoch": epoch, **metrics})
        print(f"Epoch {epoch:2}/{args.epochs} | validation {metrics['accuracy']:.2%}"
              f" | loss {metrics['cross_entropy']:.4f}", flush=True)
        score = (metrics["correct"], -metrics["cross_entropy"])
        if score > best_score:
            best_score = score
            best_epoch = epoch
            best_state = deepcopy(model.state_dict())

    model.load_state_dict(best_state)
    return model, val, history, best_epoch


def export(args, model, images, labels, ref):
    layers = [model.conv1, model.conv2, model.fc]
    weights = [layer.weight.detach().numpy() for layer in layers]
    weights = [weights[0].transpose(0, 2, 3, 1), weights[1].transpose(0, 2, 3, 1),
               weights[2].reshape(10, 3, 4, 4).transpose(0, 2, 3, 1).reshape(10, 48)]
    biases = [layer.bias.detach().numpy() for layer in layers]
    (weight_mem, param_mem), metadata = calibrate(ref, weights, biases, images, labels)
    weight_file = args.out / "wgt_mem.hex"
    param_file = args.out / "param_mem.hex"
    ref.write_hex(weight_file, weight_mem, 8)
    ref.write_hex(param_file, param_mem, 32)
    metadata["export_sha256"] = {file.name: sha256(file) for file in (weight_file, param_file)}
    return ref.read_hex(weight_file, 8), ref.read_hex(param_file, 32), metadata


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    add_data_args(parser)
    parser.add_argument("--rtl-dir", type=Path, default=Path(__file__).resolve().parent.parent /
                        "OoOFinalProject-Files")
    parser.add_argument("--out", type=Path, default=Path("runs/mnist"))
    parser.add_argument("--seed", type=int, default=180)
    parser.add_argument("--epochs", type=int, default=20)
    parser.add_argument("--batch-size", type=int, default=256)
    parser.add_argument("--threads", type=int, default=6)
    parser.add_argument("--val-size", type=int, default=5_000)
    parser.add_argument("--lr", type=float, default=0.005)
    args = parser.parse_args()
    if not (0 < args.val_size < 60_000 and min(args.epochs, args.batch_size, args.threads) > 0
            and args.lr > 0 and args.seed >= 0):
        parser.error("invalid seed, split size, epoch count, batch size, thread count, or learning rate")
    sys.path.insert(0, str(args.rtl_dir.resolve() / "model"))
    import cnn_ref as ref

    args.out.mkdir(parents=True, exist_ok=True)
    if any(args.out.iterdir()):
        parser.error(f"{args.out} must be empty; choose a fresh --out directory")
    datasets, source = load_data(args)
    train_images, train_labels = datasets["train"]
    print(f"Training on {len(train_images) - args.val_size:,} images, "
          f"validating on {args.val_size:,} | {source['format']} | seed {args.seed}", flush=True)
    model, val, history, best_epoch = train(args, datasets["train"])
    torch.save(model.state_dict(), args.out / "checkpoint.pt")
    print(f"Calibrating integer shifts using checkpoint from epoch {best_epoch}", flush=True)
    weight_mem, param_mem, quantization = export(args, model, train_images[val], train_labels[val], ref)
    integer_model = unpack(ref, weight_mem, param_mem)
    integer_val = evaluate(integer_model, train_images[val], train_labels[val])
    test_images, test_labels = datasets["test"]
    indices = [int(np.flatnonzero(test_labels == digit)[0]) for digit in range(10)]
    verify_reference(ref, integer_model, weight_mem, param_mem, test_images, indices)
    float_test = float_metrics(model, *tensors(datasets["test"]))
    integer_test = evaluate(integer_model, test_images, test_labels)
    print(f"Official test | float {float_test['accuracy']:.2%} | integer {integer_test['accuracy']:.2%}"
          f" | shifts {quantization['shifts']}", flush=True)

    manifest = {
        "dataset": source,
        "training": {"seed": args.seed, "train_count": len(train_images) - args.val_size,
                     "validation_count": args.val_size, "split": "NumPy default_rng permutation",
                     "epochs": args.epochs, "selected_epoch": best_epoch, "batch_size": args.batch_size,
                     "optimizer": "AdamW with cosine learning-rate annealing", "initial_lr": args.lr,
                     "cpu_threads": args.threads, "parameter_count": sum(p.numel() for p in model.parameters()),
                     "python": platform.python_version(), "torch": torch.__version__, "numpy": np.__version__,
                     "platform": platform.platform()},
        "preprocessing": {"float": "uint8 pixel / 255", "rtl": "uint8 pixel"},
        "checkpoint_sha256": sha256(args.out / "checkpoint.pt"),
        "rtl_revision": subprocess.check_output(
            ["git", "-C", str(args.rtl_dir), "rev-parse", "HEAD"], text=True).strip(),
        "quantization": quantization,
        "validation": {"float_history": history, "integer": integer_val},
        "test": {"float": float_test, "integer": integer_test, "cnn_ref_match_indices": indices},
    }
    (args.out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Wrote {args.out.resolve()}", flush=True)


if __name__ == "__main__":
    main()
