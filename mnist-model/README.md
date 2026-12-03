# MNIST CNN checkpoint for ECE 180DA

This workflow trains the accelerator's 796-parameter CNN, calibrates its integer
shifts on held-out training data, exports its memory images, and checks the
export against the Verilator team bench.

## Train and evaluate

From this directory, using Python 3.12 or newer:

```bash
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python train.py --out runs/retrain
```

Training defaults to the local Kaggle IDX files in `archive/`. Keep the
`train-images.idx3-ubyte`, `train-labels.idx1-ubyte`, `t10k-images.idx3-ubyte`,
and `t10k-labels.idx1-ubyte` files there or pass `--idx-dir /path/to/archive`.
Alternatively, pass `--npz /path/to/mnist.npz` for the Keras MNIST archive or
install Torchvision compatible with the installed PyTorch and pass
`--torchvision ./data` to fetch and cache MNIST. Pass the same dataset option to
`demo.py` when you use a nondefault source. The demo reads cached data offline.

The default run uses seed 180, 55,000 training images, 5,000 validation images,
and 20 epochs. The checkpoint and shifts are selected on validation accuracy,
then evaluated on all 10,000 official test images. Training consumes pixels
divided by 255. RTL consumes the original bytes. Export uses symmetric
per-layer int8 weights, int32 biases, and hardware-ordered convolution and FC
weights. Calibration runs the integer shift, truncation and saturation on the
validation split. Tied candidate accuracy is resolved by preferring fewer
clipped pooled values, then the first pair in ascending shift order.

Each run directory has a PyTorch state dict (`checkpoint.pt`), the exported
`wgt_mem.hex` and `param_mem.hex`, and `manifest.json` with dataset hashes,
seed, checkpoint selection, float and integer metrics, quantization parameters,
and the test indices cross-checked against `model/cnn_ref.py`.

## Run the offline RTL demo

Build the simulator once, then choose any zero-based test index from 0 to 9999.

```bash
make -C ../OoOFinalProject-Files wave VEC=v2_random
.venv/bin/python demo.py --run runs/mnist --suite
.venv/bin/python demo.py --run runs/mnist --index 0
```

For a fresh training run, pass its directory to `--run`. The local IDX and NPZ
demo paths only need NumPy and the prebuilt simulator, so any existing Python
with NumPy can also run these commands. The terminal renders the 28×28 image,
then shows the RTL-verified prediction, true label, and testbench cycle count.

The suite picks the first test example of each true digit. The existing bench
checks every byte of A1, P1, A2 and P2, all ten signed logits, argmax, and
completion magic. The demo reports the golden argmax only after Verilator
confirms that the RTL readback matches it. It logs per-image vectors, simulator
output, and a JSON report under the run's `vectors/` directory. A prediction
can match RTL bit for bit and still differ from the MNIST label. Testbench
cycles describe the simulated no-stall accelerator job.
