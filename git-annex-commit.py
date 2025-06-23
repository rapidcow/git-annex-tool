#!/usr/bin/env python3
# -*- coding: utf-8 -*-
import subprocess
import shlex
import sys

def die(message):
    print('usage:', sys.argv[0], '[-i] message ...', file=sys.stderr)
    print('error:', message)
    sys.exit(1)

def prologue(args):
    lines = []
    write = lines.append
    write('# In the space above write or confirm your commit message.')
    write('# I will strip any line that starts with "#", so please')
    write('# don\'t worry about deleting these lines.')
    write('#')
    write('# git-annex was run with the following arguments:')
    for arg in args:
        write('#    {!r}'.format(arg))
    content = ''.join('{}\n'.format(line) for line in lines)
    return '\n\n{}'.format(content)

def qx(args):
    child = subprocess.run(args, check=True,
        capture_output=True, text=True)
    return child.stdout.removesuffix('\n')

if __name__ == '__main__':
    positional = []
    optind = 1
    argc = len(sys.argv)
    interactive = False
    while optind < argc:
        arg = sys.argv[optind]
        if arg == '-i':
            interactive = True
        elif arg == '--':
            optind += 1
            break
        else:
            break
        optind += 1

    git_dir = qx(['git', 'rev-parse', '--git-dir'])
    oldrev = qx(['git', 'rev-parse', 'refs/heads/git-annex'])

    positional.extend(sys.argv[optind:])
    if not positional:
        die('missing message argument')
    message, *annex_args = positional

    editmsg = shlex.join([
        'git', '-C', git_dir, 'annex-commit-editmsg',
        'edit' if interactive else 'noedit'])
    message = message + prologue(annex_args) if interactive else message
    real_args = ['git',
        '-c', 'annex.alwayscommit',
        '-c', 'annex.commitmessage={}'.format(message),
        '-c', 'annex.commitmessage-command={}'.format(editmsg),
        'annex', *annex_args]
    # XXX: commands with xargs can get very long!
    # uncomment with care...
    #print('spawning child with args:', real_args)
    #print('shell mock-up:', shlex.join(real_args))
    print('spawning child with args:', real_args[:8])
    process = subprocess.run(real_args)

    if process.returncode:
        print('child exited with code {}'.format(process.returncode))
    newrev = qx(['git', 'rev-parse', 'refs/heads/git-annex'])
    less, more = qx(['git', 'rev-list', '--count',
        '--left-right', oldrev + '...' + newrev]).split('\t')
    print(
        'Update refs/heads/git-annex {}..{} (+{}-{})'
        .format(
            qx(['git', 'rev-parse', '--short', oldrev]),
            qx(['git', 'rev-parse', '--short', newrev]),
            more, less))

    for rev in qx([
            'git', 'rev-list', oldrev + '..' + newrev
        ]).splitlines():
        for ln in qx(['git', 'log', '-1', '--format=%h %ai (%at) %s',
                      '--shortstat', rev, '--']).splitlines():
            ln = ln.lstrip()
            if ln:
                print(' ', ln)

    sys.exit(process.returncode)
