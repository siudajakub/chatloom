#!/usr/bin/env python3
"""Run every test in its own process, several at a time: ``run.py [-j N] [filter]``."""
import concurrent.futures
import os
import subprocess
import sys
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))


def ids(suite):
    for item in suite:
        yield from ids(item) if isinstance(item, unittest.TestSuite) else (item.id(),)


def run(test):
    started = time.time()
    try:
        p = subprocess.run([sys.executable, "-B", "-W", "error::ResourceWarning", "-m", "unittest", test], cwd=HERE,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120)
        return test, p.returncode, p.stdout, time.time() - started
    except subprocess.TimeoutExpired:
        return test, 1, "timed out", time.time() - started


def main(argv):
    jobs = int(argv[argv.index("-j") + 1]) if "-j" in argv else 8
    words = [a for i, a in enumerate(argv) if a != "-j" and (i == 0 or argv[i - 1] != "-j")]
    sys.path.insert(0, HERE)
    tests = [t for t in ids(unittest.defaultTestLoader.discover(HERE)) if all(w in t for w in words)]
    failed = 0
    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        for test, code, output, _ in pool.map(run, tests):
            if code:
                failed += 1
                print(f"FAILED {test}\n{output}")
    print(f"{len(tests)} tests, {failed} failed")
    return 1 if failed or not tests else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
