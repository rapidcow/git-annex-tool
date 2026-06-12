#!/usr/bin/env python3
# -*- coding: utf-8 -*-
import argparse
import json
import subprocess
import sys

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--batch', nargs='?', default='files',
                        choices={'files', 'keys'},
                        help='what to expect from stdin')
    parser.add_argument('--trust', default='semitrusted',
                        choices=('trusted', 'semitrusted', 'untrusted', 'dead'),
                        help='maximum level of trust to display')
    parser.add_argument('--here', action='store_true',
                        help='only show enabled remotes')
    parser.add_argument('--describe', default='both',
                        choices=('both', 'description', 'name', 'uuid'))
    args = parser.parse_args()

    trust_model = {
        'trusted': 255,
        'semitrusted': 1,
        'untrusted': 0,
        'dead': -256,
    }

    repos = json.loads(
        subprocess.check_output(['git', 'annex-about', '--all'], text=True))
    enabled = [
        (r['uuid'],) * 2
        if args.describe == 'uuid' else
        (((r['uuid'], f'{r["description"]} [{r["name"]}]')
           if r['description'] is not None else (r['uuid'], r['name']))
         if args.describe == 'both' else
         (r['uuid'], r['name']))
        if r['name'] is not None and args.describe != 'description' else
        ((r['uuid'], r['description']))
        for r in repos
        if trust_model[r['trust']] >= trust_model[args.trust]
        and (r['enabled'] or not args.here)
    ]
    index = {uuid: i for i, (uuid, name) in enumerate(enabled)}
    assert len(index) == len(enabled), 'you got hacked?!??'

    for i, (uuid, name) in enumerate(enabled):
        print('|' * i, name, sep='')
    print('|' * len(enabled))

    if args.batch == 'files':
        cmd = ['git-annex', 'whereis', '--json', '--batch']
        key = 'file'
    elif args.batch == 'keys':
        cmd = ['git-annex', 'whereis', '--json', '--batch-keys']
        key = 'key'
    else:
        raise ValueError(f'invalid batch mode: {args.batch!r}')

    try:
        _main(cmd, key, enabled, index)
    except (BrokenPipeError, EOFError):
        sys.exit(0)

def _main(cmd, key, enabled, index):
    talkie = subprocess.Popen(cmd,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True, encoding='utf-8')
    status = 0
    for line in sys.stdin:
        talkie.stdin.write(line)
        talkie.stdin.flush()
        out = talkie.stdout.readline()
        if not out.strip():
            status |= 1
            sys.stdout.write('?' * len(enabled))
            sys.stdout.write(' ')
            sys.stdout.write(line)
            continue
        info = json.loads(out)
        critters = ['_'] * len(enabled)
        lost = 1
        for repo in info['whereis']:
            try:
                critters[index[repo['uuid']]] = 'X'
            except KeyError:
                pass
            else:
                lost = 0
        for repo in info['untrusted']:
            try:
                critters[index[repo['uuid']]] = 'x'
            except KeyError:
                pass
            else:
                lost = 0
        print(''.join(critters), info[key])
        status |= lost
    return status

if __name__ == '__main__':
    exitcode = 1
    try:
        exitcode = main()
        # Python IO buffers stdout.  We cannot have
        # EPIPE catch us by surprise on our way out,
        # so force that to explode early on.
        sys.stdout.flush()
    except BrokenPipeError:
        # Advice by https://docs.python.org/3/library/signal.html#note-on-sigpipe
        devnull = os.open(os.devnull, os.O_WRONLY)
        os.dup2(devnull, sys.stdout.fileno())
    sys.exit(exitcode)
