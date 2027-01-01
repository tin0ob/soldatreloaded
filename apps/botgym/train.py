"""Teaches the bots' network by play (PPO): against itself, its older selves and the game's
scripted bots.

    python apps/botgym/train.py --out runs/first --minutes 30 --maps ctf_Ash,ctf_Laos

Leaves <out>/last.pt (to go on from with --load), a numbered one now and then, and log.csv.
"""
import argparse
import copy
import os
import time

import numpy as np
import torch
import torch.nn as nn

from gym import HEADS, LEARNER, SCRIPTED, TALLY, Gym

SPLITS = HEADS
MOVING = (0, 1, 2, 5)  # the heads a coach teaches: the way, the leaps, the jets, the cursor
MATE_HAS_IT, OURS_HOME, FOE_KNOWN = 95, 97, 100  # where in the senses
CHUNK = 2048  # rows a network takes at once: what the processor's cache holds
FAST = False  # learn in half precision, where the processor has it (--fast)


class Net(nn.Module):
    def __init__(self, senses, width=256):
        super().__init__()
        self.senses, self.width = senses, width
        self.register_buffer("mean", torch.zeros(senses))
        self.register_buffer("scale", torch.ones(senses))
        self.trunk = nn.Sequential(nn.Linear(senses, width), nn.ReLU(), nn.Linear(width, width), nn.ReLU())
        self.pi = nn.Linear(width, sum(HEADS))
        self.v = nn.Linear(width, 1)
        for layer, gain in ((self.trunk[0], 2**0.5), (self.trunk[2], 2**0.5), (self.pi, 0.01), (self.v, 1.0)):
            nn.init.orthogonal_(layer.weight, gain)
            nn.init.zeros_(layer.bias)

    def forward(self, x):
        """The choices' logits, and the worth of standing here."""
        x = ((x - self.mean) * self.scale).clamp(-6, 6)
        if self.training and FAST:
            with torch.autocast("cpu", torch.bfloat16):
                h = self.trunk(x)
            h = h.float()
        else:
            h = self.trunk(x)
        return self.pi(h), self.v(h).squeeze(-1)


def logps(logits):
    return [torch.log_softmax(part, -1) for part in logits.split(SPLITS, -1)]


def draw(logits):
    """A choice of each head, and how likely it all was."""
    choices, total = [], 0
    for lp in logps(logits):
        a = (lp - torch.log(-torch.log(torch.rand_like(lp).clamp_(1e-9, 1 - 1e-7)))).argmax(-1)
        choices.append(a)
        total = total + lp.gather(-1, a[:, None]).squeeze(-1)
    return torch.stack(choices, 1), total


def judge(logits, choices):
    total, entropy = 0, 0
    for k, lp in enumerate(logps(logits)):
        total = total + lp.gather(-1, choices[:, k : k + 1]).squeeze(-1)
        entropy = entropy - (lp.exp() * lp).sum(-1)
    return total, entropy


def load(path, width=None):
    saved = torch.load(path, map_location="cpu", weights_only=True)
    net = Net(saved["net"]["mean"].shape[0], saved["width"])
    net.load_state_dict(saved["net"])
    return net.eval(), saved


def arguments():
    p = argparse.ArgumentParser()
    p.add_argument("--out", required=True)
    p.add_argument("--load")
    p.add_argument("--minutes", type=float, default=10)
    p.add_argument("--maps", default="ctf_Ash")
    p.add_argument("--team", type=int, default=3)
    p.add_argument("--envs", type=int, default=256)
    p.add_argument("--steps", type=int, default=32)
    p.add_argument("--scripted", type=float, default=0.25, help="share of games against the scripted bots")
    p.add_argument("--older", type=float, default=0.15, help="share against older selves")
    p.add_argument("--rewards", default="")
    p.add_argument("--scatter", type=float, default=0.5)
    p.add_argument("--seconds", type=float, default=90, help="a round's")
    p.add_argument("--difficulty", type=int, default=0, help="the scripted bots'; 0 for any")
    p.add_argument("--fewer", type=float, default=0.3, help="share of rounds with smaller teams")
    p.add_argument("--guns", type=lambda v: int(v, 0), default=0)
    p.add_argument("--width", type=int, default=256)
    p.add_argument("--lr", type=float, default=3e-4)
    p.add_argument("--lr-end", type=float, default=None)
    p.add_argument("--gamma", type=float, default=0.995)
    p.add_argument("--lam", type=float, default=0.95)
    p.add_argument("--way-end", type=float, default=None, help="what the way's reward comes down to")
    p.add_argument("--entropy", type=float, default=0.01)
    p.add_argument("--entropy-end", type=float, default=None)
    p.add_argument("--epochs", type=int, default=2)
    p.add_argument("--batch", type=int, default=8192)
    p.add_argument("--race", type=float, default=0.15, help="share of games that are races, without enemies")
    p.add_argument("--coach", help="a network to move like, where no enemy is known of")
    p.add_argument("--coach-minutes", type=float, default=60, help="it is heeded less and less over these")
    p.add_argument("--coach-weight", type=float, default=0.15)
    p.add_argument("--settle", type=int, default=0, help="updates that only learn what a place is worth, first")
    p.add_argument("--fast", action="store_true", help="learn in half precision (a processor with avx512_bf16)")
    p.add_argument("--gym-threads", type=int, default=0, help="the games'; as --threads without")
    p.add_argument("--threads", type=int, default=6)
    p.add_argument("--seed", type=int, default=1)
    return p.parse_args()


REWARDS = {"kill": 1.0, "death": -1.0, "damage": 0.5, "hurt": -0.3, "grab": 1.0, "return": 0.7, "capture": 3.0, "team_capture": 1.5, "way": 0.6, "race": 2.0, "suicide": -0.5, "grenade": 1.0}


def main():
    global FAST
    a = arguments()
    FAST = a.fast
    os.makedirs(a.out, exist_ok=True)
    torch.set_num_threads(a.threads)
    torch.manual_seed(a.seed)
    rewards = dict(REWARDS)
    for part in filter(None, a.rewards.split(",")):
        k, v = part.split("=")
        rewards[k] = float(v)
    gym = Gym(a.envs, a.team, a.maps.split(","), threads=a.gym_threads or a.threads, seed=a.seed)
    gym.set(rewards, a.seconds, a.scatter, a.difficulty, a.guns, a.fewer)
    way = rewards["way"]

    # who plays whom: the first games against the scripted, the next against older selves
    scripted, older = int(a.envs * a.scripted), int(a.envs * a.older)
    rows = np.arange(gym.rows).reshape(a.envs, 2, a.team)
    learns = np.ones((a.envs, 2, a.team), bool)
    for e in range(scripted):
        gym.players(e, SCRIPTED if e % 2 else LEARNER, LEARNER if e % 2 else SCRIPTED)
        learns[e, 0 if e % 2 else 1] = False
    for e in range(scripted, scripted + older):
        learns[e, e % 2] = False
    races = int(a.envs * a.race)
    for e in range(a.envs - races, a.envs):
        gym.race(e)
    mine = torch.from_numpy(rows[learns])
    olds = rows[scripted : scripted + older][~learns[scripted : scripted + older]]

    if a.load:
        net, saved = load(a.load)
        ret_std, updates, total = saved["ret_std"], saved["updates"], saved["total"]
        seen = saved["seen"]
    else:
        net, ret_std, updates, total, seen = Net(gym.senses, a.width), 1.0, 0, 0, 1e-4
    coach = load(a.coach)[0] if a.coach else None
    opt = torch.optim.Adam(net.parameters(), lr=a.lr, eps=1e-5)
    if a.load and saved.get("opt"):
        opt.load_state_dict(saved["opt"])
    pool = [copy.deepcopy(net)]
    for name in sorted(f for f in os.listdir(a.out) if f.endswith("M.pt"))[-16:]:
        pool.insert(0, load(os.path.join(a.out, name))[0])
    rival = pool[0]
    var = 1 / net.scale**2
    first = updates

    def save(name):
        torch.save({"net": net.state_dict(), "width": net.width, "opt": opt.state_dict(), "ret_std": ret_std, "updates": updates, "total": total, "seen": seen}, os.path.join(a.out, name + ".tmp"))
        os.replace(os.path.join(a.out, name + ".tmp"), os.path.join(a.out, name))

    T, N = a.steps, len(mine)
    racing = mine >= (a.envs - races) * 2 * a.team
    obs = torch.zeros(T + 1, N, gym.senses)
    acts = torch.zeros(T, N, len(HEADS), dtype=torch.long)
    lps, vals, rews, alive, ended = torch.zeros(T, N), torch.zeros(T + 1, N), torch.zeros(T, N), torch.zeros(T, N, dtype=torch.uint8), torch.zeros(T, N)
    everyone = np.zeros((gym.rows, len(HEADS)), np.int32)
    gym.reset()
    begun = saved_at = time.time()
    log = open(os.path.join(a.out, "log.csv"), "a")
    window = np.zeros((a.envs, 2, len(TALLY)))
    playing = learning = 0.0
    told = time.time()
    while True:
        gone = (time.time() - begun) / 60 / a.minutes
        if gone >= 1:
            break
        for group in opt.param_groups:
            group["lr"] = a.lr + ((a.lr_end if a.lr_end is not None else a.lr) - a.lr) * gone
        if a.way_end is not None:
            rewards["way"] = way + (a.way_end - way) * gone
            gym.set(rewards, a.seconds, a.scatter, a.difficulty, a.guns, a.fewer)
        entropy_weight = a.entropy + ((a.entropy_end if a.entropy_end is not None else a.entropy) - a.entropy) * gone
        t0 = time.time()
        net.eval()
        with torch.no_grad():
            for t in range(T):
                x = torch.from_numpy(gym.obs)[mine]
                obs[t] = x
                alive[t] = torch.from_numpy(gym.alive)[mine]
                logits, worth = net(x)
                vals[t] = worth * ret_std
                choices, lps[t] = draw(logits)
                acts[t] = choices
                everyone[mine] = choices.numpy()
                if len(olds):
                    everyone[olds] = draw(rival(torch.from_numpy(gym.obs[olds]))[0])[0].numpy()
                gym.step(everyone)
                rews[t] = torch.from_numpy(gym.earned)[mine]
                ended[t] = torch.from_numpy(gym.ended)[mine].float()
            obs[T] = torch.from_numpy(gym.obs)[mine]
            vals[T] = net(obs[T])[1] * ret_std
            flat = obs[:T].reshape(-1, gym.senses)
            # what each step was worth (GAE); a round's end is only the clock's, so it goes on as it stood
            adv, last = torch.zeros(T, N), 0
            for t in reversed(range(T)):
                after = torch.where(ended[t] > 0, vals[t], vals[t + 1])
                delta = rews[t] + a.gamma * after - vals[t]
                last = delta + a.gamma * a.lam * (1 - ended[t]) * last
                adv[t] = last
            rets = adv + vals[:T]
            ret_std = float(0.95 * ret_std + 0.05 * rets.std().clamp(min=1e-3)) if updates else float(rets.std().clamp(min=1e-3))
        playing += time.time() - t0
        t0 = time.time()
        X, A, L, R = flat, acts.reshape(-1, len(HEADS)), lps.reshape(-1), rets.reshape(-1) / ret_std
        G, M = adv.reshape(-1), alive.reshape(-1) == 1
        playing_rows = torch.nonzero(alive.reshape(-1) != 2).squeeze(1)
        # by themselves the races' and the fights', so neither's size drowns the other's
        for kind in (racing, ~racing):
            these = kind.expand(T, N).reshape(-1)
            good = G[M & these]
            if len(good) > 1:
                G[these] = (G[these] - good.mean()) / (good.std() + 1e-6)
        kls = []
        heed = 0.0
        if coach is not None:
            heed = a.coach_weight * max(0, 1 - (time.time() - begun) / 60 / a.coach_minutes)
        if heed > 0:
            # where the race's goal is the fight's too: their flag, or home with it, and its own not out
            alone = (X[:, FOE_KNOWN] == 0) & (X[:, MATE_HAS_IT] == 0) & (X[:, OURS_HOME] == 1) & M
            coached = torch.zeros(len(X), sum(HEADS))
            with torch.no_grad():
                for k in torch.nonzero(alone).squeeze(1).split(CHUNK):
                    coached[k] = torch.cat([lp.exp() for lp in logps(coach(X[k])[0])], 1)
        net.train()
        for _ in range(a.epochs):
            order = playing_rows[torch.randperm(len(playing_rows))]
            for at in range(0, len(order) - a.batch + 1, a.batch):
                batch = order[at : at + a.batch]
                living = max(int(M[batch].sum()), 1)
                opt.zero_grad(set_to_none=True)
                off = 0.0
                for k in batch.split(CHUNK):
                    m = M[k]
                    live = k[m]
                    logits, worth = net(X[k])
                    critic = 0.5 * (worth - R[k]).pow(2).clamp(max=25).sum() / len(batch)
                    lp, ent = judge(logits[m], A[live])
                    ratio = (lp - L[live]).exp()
                    g = G[live]
                    actor = -torch.min(ratio * g, ratio.clamp(0.8, 1.2) * g).sum() / living
                    if heed > 0:
                        follow = alone[live]
                        unlike = 0
                        for h, (lp_h, c_h) in enumerate(zip(logits[m].split(SPLITS, -1), coached[live].split(SPLITS, -1))):
                            if h in MOVING:
                                unlike = unlike - (c_h * torch.log_softmax(lp_h, -1)).sum(-1)
                        actor = actor + heed * (unlike * follow).sum() / living
                    loss = critic if updates - first < a.settle else actor + critic - entropy_weight * ent.sum() / living
                    loss.backward()
                    with torch.no_grad():
                        off += float((ratio - 1 - (lp - L[live])).sum()) / living
                nn.utils.clip_grad_norm_(net.parameters(), 0.5)
                opt.step()
                kls.append(off)
            if np.mean(kls[-4:]) > 0.05:
                break
        learning += time.time() - t0
        # the senses' spread, followed at first and then settled; from the next play on
        if updates < 100:
            with torch.no_grad():
                share, mean = 1 / (updates + 1), flat.mean(0)
                delta = mean - net.mean
                var = (1 - share) * (var + share * delta**2) + share * flat.var(0) if updates else flat.var(0)
                net.mean += share * delta
                net.scale.copy_(1 / (var + 1e-2).sqrt())
        updates += 1
        total += T * N
        window += gym.tallies()
        if updates % 60 == 0:
            pool.append(copy.deepcopy(net))
            if len(pool) > 24:
                pool.pop(np.random.randint(0, len(pool) - 4))
        if len(pool) > 1:
            rival = pool[np.random.randint(len(pool))]
        if time.time() - told > 20:
            told = time.time()
            vs = np.zeros(len(TALLY))
            for e in range(scripted):
                vs += window[e, 1 if e % 2 else 0]
            free = window[scripted + older : a.envs - races].sum((0, 1)) if scripted + older < a.envs - races else vs
            run = window[a.envs - races :].sum((0, 1))
            s, f = dict(zip(TALLY, vs)), dict(zip(TALLY, free))
            hours = lambda d: max(d["ticks"] / a.team / 3600, 1e-6)  # minutes of play
            line = dict(min=(time.time() - begun) / 60, M=total / 1e6, upd=updates, ret=float(rews.sum(0).mean()), ent=float(ent.detach().mean()), kl=float(np.mean(kls)), std=ret_std,
                        kills=s["kills"] / hours(s), lost=s["against_kills"] / hours(s), caps=s["captures"] / hours(s), caps_lost=s["against_captures"] / hours(s), hit=s["hits"] / max(s["shots"], 1), nade=s["grenade_kills"] / hours(s),
                        self_kills=f["kills"] / hours(f), self_caps=f["captures"] / hours(f), self_suicides=f["suicides"] / hours(f), speed=run[TALLY.index("way")] / max(run[TALLY.index("ticks")] / 60, 1), play=playing, learn=learning)
            print(" ".join(f"{k}={v:.3g}" for k, v in line.items()), flush=True)
            if log.tell() == 0:
                log.write(",".join(line) + "\n")
            log.write(",".join(f"{v:.5g}" for v in line.values()) + "\n")
            log.flush()
            window[:] = 0
            playing = learning = 0.0
        if time.time() - saved_at > 600:
            saved_at = time.time()
            save("last.pt")
            save(f"{total // 1000000:05d}M.pt")
    save("last.pt")
    gym.close()


if __name__ == "__main__":
    main()
