#!/usr/bin/env python3
# -*- coding: utf-8 -*-

import argparse
import fractions
import json
import subprocess
import sys
import re

# uuid.log timestamp may be fractional or integral.
TIMESTAMP_REGEXP = re.compile(r'timestamp=([0-9]+(?:[.][0-9]+)?)s\Z')

class GitAnnexError(ValueError):
    def __init__(self, messages):
        self.messages = messages

    def __str__(self):
        return ''.join(messages)

def call(args):
    proc = subprocess.run(args, capture_output=True, text=True)
    data = json.loads(proc.stdout)
    if not data['success']:
        raise GitAnnexError(data['error-messages'])
    return data

def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument('-a', '--all', action='store_true')
    args = parser.parse_args()

    repos = about(show_all=args.all)
    json.dump(repos, sys.stdout)

def about(*, show_all=False):
    info = call(['git-annex', 'info', '--fast', '--json'])
    repos = []

    uuid_lines = []
    for line in subprocess.check_output(
            ['git', 'show', 'git-annex:uuid.log'], text=True
        ).splitlines():
        uuid, *parts, timestamp = line.split(' ')
        result = TIMESTAMP_REGEXP.match(timestamp)
        if not result:
            print("WARNING: invalid timestamp: %r" % timestamp, file=sys.stderr)
            continue
        timeval = fractions.Fraction(result.group(1))
        name = ' '.join(parts)
        uuid_lines.append((uuid, name, timeval))
    uuid_lines.sort(key=lambda ln: ln[2], reverse=True)
    git_remotes = subprocess.check_output(
        ['git', 'remote'], text=True).splitlines()
    git_remote_config = dict(
        line.split('=', 1) for line in subprocess.check_output(
        ['git', 'config', '--list', '--local'], text=True).splitlines()
        if line.startswith('remote.')
    )

    def add_repo_info(repos, trust, info):
        for item in info:
            repo = {}
            uuid = repo['uuid'] = item['uuid']
            repo['trust'] = trust
            desc = None
            if (uuid == '00000000-0000-0000-0000-000000000001' or
                uuid == '00000000-0000-0000-0000-000000000002'):
                desc = item['description']
            else:
                for uuid_match, name, timestamp in uuid_lines:
                    if uuid_match == uuid:
                        desc = name
                        break
                else:
                    desc = None
            repo['description'] = desc
            remote = None
            for name in git_remotes:
                uuid_key = f'remote.{name}.annex-uuid'
                if git_remote_config.get(uuid_key) == uuid:
                    remote = name
                    break
            repo['name'] = remote
            repo['enabled'] = remote is not None
            repo['long_description'] = item['description']
            repo['here'] = item['here']
            repos.append(repo)

    add_repo_info(repos, 'trusted', info['trusted repositories'])
    add_repo_info(repos, 'semitrusted', info['semitrusted repositories'])
    add_repo_info(repos, 'untrusted', info['untrusted repositories'])
    if show_all:
        more_info = call(['git-annex', 'info', '--fast', '--json',
                          '--dead-repositories'])
        add_repo_info(repos, 'dead', more_info['dead repositories'])

    here = []
    nothere = []
    for repo in repos:
        blah = repo.copy()
        if blah.pop('here'):
            here.append(blah)
        else:
            nothere.append(blah)
    assert len(here) == 1
    # the only exception we have to make (hopefully)
    here[0]['name'] = 'here'
    here[0]['enabled'] = True
    nothere.sort(key=lambda r: r['uuid'])
    return here + nothere

if __name__ == '__main__':
    sys.exit(main())
