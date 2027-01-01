"""How a network does against the game's scripted bots, or another network: whole rounds from
the real spawns, on each map, both sides.

    python apps/botgym/exam.py runs/first/last.pt --maps ctf_Ash,ctf_Laos --difficulty 100
"""
import argparse

import numpy as np
import torch

from gym import HEADS, LEARNER, SCRIPTED, TALLY, Gym
from train import draw, load


def main():
    p = argparse.ArgumentParser()
    p.add_argument("net")
    p.add_argument("--rival", help="another network; the scripted bots without")
    p.add_argument("--maps", default="ctf_Ash")
    p.add_argument("--team", type=int, default=3)
    p.add_argument("--games", type=int, default=16, help="a map")
    p.add_argument("--minutes", type=float, default=3, help="of play, each game")
    p.add_argument("--difficulty", type=int, default=100)
    p.add_argument("--threads", type=int, default=3)
    p.add_argument("--seed", type=int, default=77)
    p.add_argument("--look", help="look before leaping, by this racer (export.py's)")
    p.add_argument("--rival-looks", action="store_true", help="the rival looks too, but does not dodge")
    p.add_argument("--dodge", action="store_true", help="and step out of the way of shots")
    p.add_argument("--tries", type=int, default=12)
    a = p.parse_args()
    torch.set_num_threads(a.threads)
    torch.manual_seed(a.seed)
    net = load(a.net)[0]
    rival = load(a.rival)[0] if a.rival else None
    whole, dodged = np.zeros(len(TALLY)), np.zeros(len(TALLY))
    won = lost = 0
    for name in a.maps.split(","):
        gym = Gym(a.games, a.team, [name], threads=a.threads, seed=a.seed)
        gym.set({}, round_seconds=1e5, difficulty=a.difficulty)
        rows = np.arange(gym.rows).reshape(a.games, 2, a.team)
        mine = np.concatenate([rows[e, e % 2] for e in range(a.games)])
        theirs = np.concatenate([rows[e, 1 - e % 2] for e in range(a.games)])
        if rival is None:
            for e in range(a.games):
                gym.players(e, SCRIPTED if e % 2 else LEARNER, LEARNER if e % 2 else SCRIPTED)
        if a.look:
            for e in range(a.games):
                gym.look(e, e % 2, a.look, a.tries, a.dodge)
                if a.rival_looks:
                    gym.look(e, 1 - e % 2, a.look, a.tries)
        gym.reset()
        choices = np.zeros((gym.rows, len(HEADS)), np.int32)
        with torch.no_grad():
            for _ in range(int(a.minutes * 720)):
                choices[mine] = draw(net(torch.from_numpy(gym.obs[mine]))[0])[0].numpy()
                if rival is not None:
                    choices[theirs] = draw(rival(torch.from_numpy(gym.obs[theirs]))[0])[0].numpy()
                gym.step(choices)
        t = gym.tallies()
        dodged += t[np.arange(a.games), 1 - np.arange(a.games) % 2].sum(0)
        t = np.stack([t[e, e % 2] for e in range(a.games)])
        gym.close()
        d = dict(zip(TALLY, t.T))
        ahead = np.sign(d["captures"] - d["against_captures"])
        won, lost, whole = won + (ahead > 0).sum(), lost + (ahead < 0).sum(), whole + t.sum(0)
        n = a.games * a.minutes
        print(f"{name:16} won {(ahead > 0).sum():2} lost {(ahead < 0).sum():2} of {a.games}  a minute: kills {d['kills'].sum() / n:.2f} : {d['against_kills'].sum() / n:.2f}  captures {d['captures'].sum() / n:.2f} : {d['against_captures'].sum() / n:.2f}", flush=True)
    d = dict(zip(TALLY, whole))
    print(f"ALL won {won} lost {lost}; kills {d['kills']:.0f} : {d['against_kills']:.0f}, captures {d['captures']:.0f} : {d['against_captures']:.0f}, hit {d['hits'] / max(d['shots'], 1):.2f}, theirs {dodged[TALLY.index('hits')] / max(dodged[TALLY.index('shots')], 1):.3f}, own deaths {d['suicides']:.0f}, by grenade {d['grenade_kills']:.0f}")


if __name__ == "__main__":
    main()
