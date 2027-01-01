"""The gym library (gym.odin) from Python: many games stepped at once, in numpy arrays."""
import ctypes as C
import os

import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HEADS = [3, 4, 2, 2, 3, 16, 3, 3]  # neural.HEAD_SIZES
REWARDS = ["kill", "death", "damage", "hurt", "grab", "return", "capture", "team_capture", "way", "suicide", "idle", "race", "grenade"]
TALLY = ["kills", "deaths", "captures", "against_kills", "against_captures", "shots", "hits", "suicides", "grabs", "returns", "damage", "ticks", "grenade_kills", "way"]
LEARNER, SCRIPTED = 0, 1  # whose a team is


class Gym:
    def __init__(self, envs, team, maps, threads=6, seed=1, lib=None):
        L = self.lib = C.CDLL(lib or os.environ.get("BOTGYM") or os.path.join(ROOT, "build", "botgym.so"))
        L.gym_new.restype = C.c_void_p
        L.gym_new.argtypes = [C.c_int, C.c_int, C.c_int, C.c_uint64, C.c_char_p, C.c_char_p]
        L.gym_set.argtypes = [C.c_void_p, C.c_void_p, C.c_float, C.c_float, C.c_int, C.c_uint32, C.c_float]
        L.gym_players.argtypes = [C.c_void_p, C.c_int, C.c_uint8, C.c_uint8]
        L.gym_race.argtypes = [C.c_void_p, C.c_int, C.c_bool]
        L.gym_look.argtypes = [C.c_void_p, C.c_int, C.c_int, C.c_char_p, C.c_int, C.c_bool]
        L.gym_look.restype = C.c_bool
        L.gym_reset.argtypes = [C.c_void_p] * 3
        L.gym_step.argtypes = [C.c_void_p] * 6
        L.gym_tallies.argtypes = [C.c_void_p] * 2
        L.gym_map.argtypes = [C.c_void_p, C.c_int]
        L.gym_close.argtypes = [C.c_void_p]
        self.envs, self.team, self.rows = envs, team, envs * team * 2
        self.senses = L.gym_senses()
        assert L.gym_choices() == sum(HEADS) and L.gym_tally() == len(TALLY), "the library is of these sources: build it anew"
        here = os.getcwd()
        self.y = L.gym_new(envs, team, threads, seed, ",".join(maps).encode(), os.path.join(ROOT, "assets").encode())
        os.chdir(here)
        assert self.y, "the gym starts"
        self.obs = np.zeros((self.rows, self.senses), np.float32)
        self.earned = np.zeros(self.rows, np.float32)
        self.ended = np.zeros(self.rows, np.uint8)
        self.alive = np.zeros(self.rows, np.uint8)

    def set(self, rewards, round_seconds=90, scatter=0.0, difficulty=100, guns=0, fewer=0.0):
        r = np.array([rewards.get(k, 0) for k in REWARDS], np.float32)
        self.lib.gym_set(self.y, r.ctypes.data, round_seconds, scatter, difficulty, guns, fewer)

    def players(self, env, alpha, bravo):
        self.lib.gym_players(self.y, env, alpha, bravo)

    def race(self, env, on=True):
        """A game with no enemies and no flags: everyone a learner, running from place to place."""
        self.lib.gym_race(self.y, env, on)

    def look(self, env, side, racer, tries, dodges=False):
        """That side looks before it leaps (core/neural/look.odin), by the racer of this file (export.py's)."""
        assert self.lib.gym_look(self.y, env, side, os.path.abspath(racer).encode(), tries, dodges)

    def reset(self):
        self.lib.gym_reset(self.y, self.obs.ctypes.data, self.alive.ctypes.data)
        return self.obs

    def step(self, choices):
        choices = np.ascontiguousarray(choices, np.int32)
        self.lib.gym_step(self.y, choices.ctypes.data, self.obs.ctypes.data, self.earned.ctypes.data, self.ended.ctypes.data, self.alive.ctypes.data)
        return self.obs

    def tallies(self):
        """By env, team and TALLY."""
        out = np.zeros((self.envs, 2, len(TALLY)), np.float32)
        self.lib.gym_tallies(self.y, out.ctypes.data)
        return out

    def close(self):
        self.lib.gym_close(self.y)
