"""Repeat fixed, Docker-free scenarios. No cleanup or implicit warm-up."""

import argparse
import json
import math
import statistics
import subprocess
import time
import sys
from pathlib import Path

SCENARIOS = {
    'native-api': ['--profile', 'native'],
    'native-static': ['ui-models', 'ui-motion'],
    'env-contract': ['mock-envd'],
    'chat-goal': ['--quick', 'flutter:chat_reconnect', '--tag', 'chat_goal'],
    'mixed': ['rust:unum-proto', 'flutter:loading'],
    'quick': ['--quick', 'rust:unum-proto', 'flutter:loading'],
    'focused': ['--quick', 'flutter:loading', '--plain-name', 'note search'],
    'renderer': ['flutter:capture_renderer', 'flutter:device_capture', 'flutter:static_html', 'renderer'],
    'demo-core': ['flutter:demo_core'],
    'demo-all': ['flutter:demo'],
    'web': ['surfaces'],
    'capture': ['capture:chat.new', 'surfaces'],
}


def run(scenario, repeat):
    values = []
    for _ in range(repeat):
        start = time.monotonic()
        subprocess.run([sys.executable, 'scripts/verify.py', 'test', *SCENARIOS[scenario]], check=True)
        values.append(round(time.monotonic() - start, 3))
    return dict(scenario=scenario, samples=values, p50=statistics.median(values), p90=sorted(values)[math.ceil(.9 * repeat) - 1])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scenario', choices=SCENARIOS)
    parser.add_argument('--repeat', type=int, default=1)
    parser.add_argument('--max-p90', type=float, help='optional end-to-end budget in seconds')
    args = parser.parse_args()
    if not 1 <= args.repeat <= 100:
        parser.error('choose 1..100 repetitions')
    if args.max_p90 is not None and not (0 < args.max_p90 < math.inf):
        parser.error('expected positive, finite budget')
    if Path.cwd() != Path(__file__).resolve().parents[1]:
        parser.error('run from the repository root')
    result = run(args.scenario, args.repeat)
    print(json.dumps(result), flush=True)
    if args.max_p90 is not None and result['p90'] > args.max_p90:
        raise SystemExit('End-to-end P90 exceeds budget')


if __name__ == '__main__':
    main()
