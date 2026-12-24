#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Fails only for phone tests that are not in known-phone-failures.txt.

Those also fail on main on a hosted runner (goldens drawn on another machine,
stand-alone storage programs). Reads the file `flutter test --file-reporter
json:<file>` wrote, and that command's exit status."""
import json
import pathlib
import sys

known = {
    line.strip()
    for line in (pathlib.Path(__file__).with_name('known-phone-failures.txt')).read_text().splitlines()
    if line.strip() and not line.startswith('#')
}
suites, tests, ended, failed, done = {}, {}, set(), set(), None
root = str(pathlib.Path.cwd()) + '/'
for line in open(sys.argv[1], encoding='utf-8', errors='replace'):
    try:
        event = json.loads(line)
    except ValueError:
        continue
    kind = event.get('type') if isinstance(event, dict) else None
    if kind == 'suite':
        suites[event['suite']['id']] = event['suite']['path'].removeprefix(root)
    elif kind == 'testStart':
        tests[event['test']['id']] = event['test']
    elif kind == 'testDone':
        ended.add(event['testID'])
        if event['result'] == 'success':
            continue
        test = tests[event['testID']]
        path = suites[test['suiteID']]
        name = 'loading' if test['name'].startswith('loading ') else test['name']
        failed.add(f'{path} | {name}')
    elif kind == 'done':
        done = event.get('success')
new = sorted(failed - known)
print(f'{len(tests)} tests started, {len(failed & known)} known failures, {len(new)} new')
for name in sorted(failed & known):
    print('known:', name)
for name in new:
    print('::error::new failure:', name)
problems = []
if done is None or not tests or tests.keys() - ended:
    problems.append('the test run did not finish')
# The verdict and the exit status must be explained by the failures listed.
if (done is False or sys.argv[2] != '0') and not failed:
    problems.append(f'flutter test failed (exit {sys.argv[2]}) without a failed test')
for problem in problems:
    print('::error::' + problem)
sys.exit(1 if new or problems else 0)
