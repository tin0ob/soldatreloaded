"""Writes a trained network as the game reads it (core/neural/net.odin).

    python apps/botgym/export.py runs/first/last.pt assets/data/bots/neural.net
"""
import struct
import sys

import numpy as np

from gym import HEADS
from train import load


def main():
    net = load(sys.argv[1])[0]
    with open(sys.argv[2], "wb") as f:
        f.write(struct.pack("<4I", 0x314E4253, net.senses, net.width, sum(HEADS)))
        parts = [net.mean, net.scale]
        for layer in (net.trunk[0], net.trunk[2], net.pi):
            parts += [layer.weight, layer.bias]
        for part in parts:
            f.write(part.detach().numpy().astype(np.float32).tobytes())


if __name__ == "__main__":
    main()
