"""Load MNIST while preserving the original byte values and split order."""

import hashlib
from pathlib import Path
import struct

import numpy as np


def add_data_args(parser):
    sources = parser.add_mutually_exclusive_group()
    sources.add_argument("--idx-dir", type=Path, default=Path(__file__).resolve().parent / "archive")
    sources.add_argument("--npz", type=Path)
    sources.add_argument("--torchvision", type=Path, metavar="DATA_ROOT")


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_idx(path, shape):
    data = path.read_bytes()
    header_size = 4 * (len(shape) + 1)
    header = (0x0800 | len(shape), *shape)
    if (len(data) != header_size + int(np.prod(shape))
            or struct.unpack(f">{len(header)}I", data[:header_size]) != header):
        raise ValueError(f"{path} does not contain the expected uint8 IDX array {shape}")
    return np.frombuffer(data, dtype=np.uint8, offset=header_size).reshape(shape)


def load_data(args, *, test_only=False):
    splits = {"test": ("t10k", 10_000)}
    if not test_only:
        splits["train"] = ("train", 60_000)
    source = {}
    arrays = {}
    if args.npz:
        source = {"format": "MNIST NPZ", "file": str(args.npz.resolve()),
                  "sha256": sha256(args.npz)}
        with np.load(args.npz, allow_pickle=False) as data:
            for split in splits:
                arrays[split] = (data[f"x_{split}"], data[f"y_{split}"])
    elif args.torchvision:
        from torchvision.datasets import MNIST

        source = {"format": "Torchvision MNIST", "root": str(args.torchvision.resolve()),
                  "files": {}}
        for split, (prefix, _) in splits.items():
            dataset = MNIST(args.torchvision, train=split == "train", download=not test_only)
            arrays[split] = (dataset.data.numpy(), dataset.targets.numpy())
            for suffix in ("images-idx3-ubyte", "labels-idx1-ubyte"):
                path = Path(dataset.raw_folder) / f"{prefix}-{suffix}"
                source["files"][path.name] = sha256(path)
    else:
        source = {"format": "local MNIST IDX (Kaggle archive)",
                  "root": str(args.idx_dir.resolve()), "files": {}}
        for split, (prefix, count) in splits.items():
            paths = [args.idx_dir / f"{prefix}-images.idx3-ubyte",
                     args.idx_dir / f"{prefix}-labels.idx1-ubyte"]
            arrays[split] = (read_idx(paths[0], (count, 28, 28)),
                             read_idx(paths[1], (count,)))
            source["files"].update({path.name: sha256(path) for path in paths})

    for split, (_, count) in splits.items():
        images, labels = arrays[split]
        if images.shape != (count, 28, 28) or images.dtype != np.uint8:
            raise ValueError(f"{split} images must be uint8 with shape ({count}, 28, 28)")
        if (labels.shape != (count,) or not np.issubdtype(labels.dtype, np.integer)
                or np.any((labels < 0) | (labels > 9))):
            raise ValueError(f"{split} labels must be {count} integers from 0 through 9")
        arrays[split] = (images, labels.astype(np.int64))
    return arrays, source
