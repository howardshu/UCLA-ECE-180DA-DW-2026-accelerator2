"""Calibrate and evaluate the RTL integer arithmetic in batches."""

from itertools import islice

import numpy as np
from numpy.lib.stride_tricks import sliding_window_view


def conv(x, weight, bias):
    # (N, H, W, C, KH, KW) -> (N, H, W, KH, KW, C)
    windows = sliding_window_view(x, (5, 5), axis=(1, 2))
    windows = windows.transpose(0, 1, 2, 4, 5, 3)
    patches = windows.reshape(*windows.shape[:3], -1).astype(np.int32)
    return patches @ weight.reshape(3, -1).T + bias


def pool(x):
    n, h, w, c = x.shape
    return x.reshape(n, h // 2, 2, w // 2, 2, c).max(axis=(2, 4))


def requant(acc, shift):
    return np.clip(acc >> shift, 0, 255).astype(np.uint8)


def quantize_bias(bias, scale, weight):
    quantized = np.rint(bias.astype(np.float64) / scale)
    weights = weight.reshape(len(weight), -1).astype(np.int64)
    # Bound all partial sums as well as the final accumulator for uint8 inputs.
    low = quantized + 255 * np.minimum(weights, 0).sum(axis=1)
    high = quantized + 255 * np.maximum(weights, 0).sum(axis=1)
    limits = np.iinfo(np.int32)
    if not (np.all(low >= limits.min) and np.all(high <= limits.max)):
        raise OverflowError("Bias or accumulator can exceed the signed int32 range")
    return quantized.astype(np.int32)


def batches(images, size=256):
    for start in range(0, len(images), size):
        yield images[start:start + size, :, :, None]


def pack(ref, weights, biases, shifts):
    weight_mem = [0] * 1024
    param_mem = [0] * 32
    param_mem[ref.PAR_MAGIC], param_mem[ref.PAR_VERSION] = ref.MAGIC, ref.VERSION
    param_mem[ref.PAR_SHIFT1], param_mem[ref.PAR_SHIFT2] = shifts
    for base, layer in zip((ref.WGT_CONV1_BASE, ref.WGT_CONV2_BASE, ref.WGT_FC_BASE), weights):
        values = layer.ravel().tolist()
        weight_mem[base:base + len(values)] = values
    for base, bias in zip((ref.PAR_CONV1_B, ref.PAR_CONV2_B, ref.PAR_FC_B), biases):
        param_mem[base:base + len(bias)] = bias.tolist()
    return weight_mem, param_mem


def unpack(ref, weight_mem, param_mem):
    weights = [np.asarray(weight_mem[base:base + int(np.prod(shape))], dtype=np.int32).reshape(shape)
               for base, shape in ((ref.WGT_CONV1_BASE, (3, 5, 5, 1)),
                                   (ref.WGT_CONV2_BASE, (3, 5, 5, 3)),
                                   (ref.WGT_FC_BASE, (10, 48)))]
    biases = [np.asarray(param_mem[base:base + count], dtype=np.int32)
              for base, count in ((ref.PAR_CONV1_B, 3), (ref.PAR_CONV2_B, 3), (ref.PAR_FC_B, 10))]
    return weights, biases, (param_mem[ref.PAR_SHIFT1], param_mem[ref.PAR_SHIFT2])


def forward(x, weights, biases, shifts):
    acc1 = conv(x, weights[0], biases[0])
    a1 = requant(acc1, shifts[0])
    p1 = pool(a1)
    acc2 = conv(p1, weights[1], biases[1])
    a2 = requant(acc2, shifts[1])
    p2 = pool(a2)
    logits = p2.reshape(-1, 48).astype(np.int32) @ weights[2].T + biases[2]
    outputs = dict(a1=a1, p1=p1, a2=a2, p2=p2, logits=logits, argmax=logits.argmax(axis=1))
    clipped = [(int(np.count_nonzero((acc >> shift) > 255)), acc.size)
               for acc, shift in zip((acc1, acc2), shifts)]
    return outputs, clipped


def shift_candidates(acc):
    # Search around the shift that fits the 99.9th percentile of positive peaks.
    peak = float(np.percentile(acc, 99.9))
    center = int(np.ceil(np.log2(max(peak / 255, 1))))
    return range(max(0, center - 2), min(31, center + 2) + 1)


def calibrate(ref, float_weights, float_biases, images, labels):
    scales = [max(float(np.abs(layer).max()) / 127, np.finfo(np.float32).tiny)
              for layer in float_weights]
    weights = [np.clip(np.rint(layer.astype(np.float64) / scale), -128, 127).astype(np.int32)
               for layer, scale in zip(float_weights, scales)]
    scale1 = scales[0] / 255
    bias1 = quantize_bias(float_biases[0], scale1, weights[0])
    # Max pooling commutes with the monotonic shift and clamp. Pool before the
    # shift during calibration so each convolution is reused across candidates.
    peaks1 = np.concatenate([pool(conv(x, weights[0], bias1)) for x in batches(images)])
    scores = []
    best = None
    for shift1 in shift_candidates(peaks1):
        input2 = scale1 * 2**shift1
        scale2 = input2 * scales[1]
        bias2 = quantize_bias(float_biases[1], scale2, weights[1])
        p1 = requant(peaks1, shift1)
        peaks2 = np.concatenate([pool(conv(p1[start:start + 256], weights[1], bias2))
                                 for start in range(0, len(p1), 256)])
        for shift2 in shift_candidates(peaks2):
            input_fc = scale2 * 2**shift2
            bias_fc = quantize_bias(float_biases[2], input_fc * scales[2], weights[2])
            p2 = requant(peaks2, shift2).reshape(-1, 48).astype(np.int32)
            logits = p2 @ weights[2].T + bias_fc
            correct = int(np.count_nonzero(logits.argmax(axis=1) == labels))
            clips = (np.count_nonzero((peaks1 >> shift1) > 255)
                     + np.count_nonzero((peaks2 >> shift2) > 255))
            scores.append({"shifts": [shift1, shift2], "correct": correct})
            rank = (correct, -clips)
            if best is None or rank > best[0]:
                best = rank, (bias1, bias2, bias_fc), (shift1, shift2), (input2, input_fc)

    _, biases, shifts, (input2, input_fc) = best
    metadata = {"validation_candidates": scores, "shifts": shifts,
                "weight_scales": scales, "input_scales": [1 / 255, input2, input_fc],
                "fc_logit_scale": input_fc * scales[2]}
    return pack(ref, weights, biases, shifts), metadata


def verify_reference(ref, model, weight_mem, param_mem, images, indices):
    batch = images[indices, :, :, None]
    outputs, _ = forward(batch, *model)
    for row, index in enumerate(indices):
        expected = ref.run(images[index].ravel().tolist(), weight_mem, param_mem, 0)
        for name, values in expected.items():
            if not np.array_equal(outputs[name][row].ravel(), np.asarray(values).ravel()):
                raise RuntimeError(f"Integer evaluator differs from cnn_ref at index {index}, {name}")


def evaluate(model, images, labels):
    correct = 0
    saturation = np.zeros((2, 2), dtype=np.int64)
    labels_iter = iter(labels)
    for x in batches(images):
        outputs, clipped = forward(x, *model)
        target = np.fromiter(islice(labels_iter, len(x)), dtype=np.int64, count=len(x))
        correct += int(np.count_nonzero(outputs["argmax"] == target))
        saturation += clipped
    return {"correct": correct, "total": len(labels), "accuracy": correct / len(labels),
            "conv_clipped_above_255_fraction": (saturation[:, 0] / saturation[:, 1]).tolist()}
