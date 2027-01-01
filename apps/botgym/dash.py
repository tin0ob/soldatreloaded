"""How fast a network gets about, in races on each map: units of the way a second.

    python apps/botgym/dash.py runs/first/last.pt --maps ctf_Steel,ctf_Cobra
"""
import argparse

import numpy as np
import torch

from gym import HEADS, TALLY, Gym
from train import draw, load


def main():
    p = argparse.ArgumentParser()
    p.add_argument("net")
    p.add_argument("--maps", default="ctf_Ash")
    p.add_argument("--seconds", type=float, default=60)
    p.add_argument("--threads", type=int, default=4)
    p.add_argument("--look", help="look before leaping, by this racer (export.py's)")
    p.add_argument("--tries", type=int, default=12)
    a = p.parse_args()
    torch.set_num_threads(a.threads)
    torch.manual_seed(5)
    net = load(a.net)[0]
    speeds, used = [], np.zeros((len(HEADS), max(HEADS)))
    for name in a.maps.split(","):
        gym = Gym(32, 3, [name], threads=a.threads, seed=9)
        gym.set({}, round_seconds=1e5)
        for e in range(gym.envs):
            gym.race(e)
            if a.look:
                gym.look(e, 0, a.look, a.tries)
                gym.look(e, 1, a.look, a.tries)
        gym.reset()
        with torch.no_grad():
            for _ in range(int(a.seconds * 12)):
                choices = draw(net(torch.from_numpy(gym.obs))[0])[0].numpy()
                for h in range(len(HEADS)):
                    used[h] += np.bincount(choices[:, h], minlength=max(HEADS))
                gym.step(choices)
        t = gym.tallies().sum((0, 1))
        gym.close()
        speeds.append(t[TALLY.index("way")] / (t[TALLY.index("ticks")] / 60))
        print(f"{name:14} {speeds[-1]:.0f} a second, own deaths {t[TALLY.index('suicides')]:.0f}", flush=True)
    used /= used.sum(1, keepdims=True)
    print(f"ALL {np.mean(speeds):.0f} a second; jump {used[1][1]:.2f} crouch {used[1][2]:.2f} prone {used[1][3]:.3f} jets {used[2][1]:.2f} behind {used[5][15]:.3f}")


if __name__ == "__main__":
    main()
