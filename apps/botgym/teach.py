"""A network begun from a simple rule of play instead of from nothing: walk the way, shoot
what is in sight. It copies the rule's choices, with some at random so it sees what comes of
mistakes; train.py goes on from there.

    python apps/botgym/teach.py --out runs/taught --maps ctf_Ash,ctf_Laos --minutes 2
"""
import argparse
import os
import time

import numpy as np
import torch

from gym import HEADS, LEARNER, SCRIPTED, Gym
from train import Net, logps

# where in the senses (neural.sense)
FUEL, GRENADES, GOALS, GOAL, CARRYING, FOE_IN_SIGHT, FOE_DISTANCE = 3, 10, 75, 6, 94, 101, 107
THEIR_FLAG, OUR_BASE = 0, 2


def rule(x, tick):
    rows = np.arange(len(x))
    goal = GOALS + GOAL * np.where(x[:, CARRYING] > 0, OUR_BASE, THEIR_FLAG)
    near_y, far_x, far_y = x[rows, goal + 2], x[rows, goal + 3], x[rows, goal + 4]
    up = (far_y < -0.15) | (near_y < -0.3)
    a = np.zeros((len(x), len(HEADS)), np.int64)
    a[:, 0] = np.where(far_x > 0.05, 2, np.where(far_x < -0.05, 0, 1))
    a[:, 1] = up & (tick % 4 < 2)
    a[:, 2] = up & (x[:, FUEL] > 0.05)
    a[:, 3] = x[:, FOE_IN_SIGHT] > 0
    distance = x[:, FOE_DISTANCE] * 400
    lob = (x[:, FOE_IN_SIGHT] > 0) & (x[:, GRENADES] > 0) & (distance > 100) & (distance < 400) & (np.random.random(len(x)) < 0.05)
    a[:, 4] = lob
    return a


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--out", required=True)
    p.add_argument("--maps", default="ctf_Ash")
    p.add_argument("--minutes", type=float, default=2)
    p.add_argument("--width", type=int, default=256)
    p.add_argument("--threads", type=int, default=6)
    a = p.parse_args()
    os.makedirs(a.out, exist_ok=True)
    torch.set_num_threads(a.threads)
    gym = Gym(192, 3, a.maps.split(","), threads=a.threads, seed=11)
    gym.set({}, scatter=0.7)
    for e in range(64):
        gym.players(e, LEARNER if e % 2 else SCRIPTED, SCRIPTED if e % 2 else LEARNER)
    gym.reset()
    net = Net(gym.senses, a.width)
    opt = torch.optim.Adam(net.parameters(), 1e-3)
    dice = np.random.default_rng(1)
    begun, tick, rounds = time.time(), 0, 0
    while time.time() - begun < a.minutes * 60:
        X, A = [], []
        for _ in range(16):
            right = rule(gym.obs, tick)
            live = (gym.alive > 0) & (np.abs(gym.obs).sum(1) > 0)
            X.append(gym.obs[live].copy())
            A.append(right[live])
            wild = dice.random(right.shape) < 0.1
            gym.step(np.where(wild, dice.integers(0, HEADS, right.shape), right))
            tick += 1
        X, A = torch.from_numpy(np.concatenate(X)), torch.from_numpy(np.concatenate(A))
        if rounds < 30:
            share = 1 / (rounds + 1)
            mean, var = X.mean(0), X.var(0)
            old = 1 / net.scale**2 if rounds else var
            delta = mean - net.mean
            net.mean += share * delta
            net.scale.copy_(1 / ((1 - share) * (old + share * delta**2) + share * var + 1e-2).sqrt())
        for k in torch.randperm(len(X)).split(2048):
            logits, worth = net(X[k])
            # the choices the rule has no view of are left open, and none is made too sure
            parts = logps(logits)
            loss = sum(-(0.95 * lp.gather(1, A[k, h : h + 1]).squeeze(1) + 0.05 * lp.mean(1)).mean() for h, lp in enumerate(parts) if h not in (5, 6))
            loss = loss - 0.5 * parts[5][:, :5].logsumexp(1).mean() - 0.1 * parts[6][:, 0].mean() + 0.01 * worth.pow(2).mean()
            opt.zero_grad(set_to_none=True)
            loss.backward()
            opt.step()
        rounds += 1
        if rounds % 100 == 0:
            print(f"{time.time() - begun:.0f} s: loss {float(loss.detach()):.3f}", flush=True)
    torch.save({"net": net.state_dict(), "width": a.width, "ret_std": 1.0, "updates": 1000, "total": 0, "seen": 0}, os.path.join(a.out, "last.pt"))
    gym.close()


if __name__ == "__main__":
    main()
