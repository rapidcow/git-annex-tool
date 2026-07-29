#!/usr/bin/env python3

import argparse
import hashlib
import mimetypes
import os
import shutil
import subprocess
import sys

DEBUG = 0

def chomp(line, marker='\n'):
    try:
        return line.removesuffix(marker)
    except AttributeError:
        return line[:-1] if line.endswith(marker) else line

def hashfile(file):
    h = hashlib.sha256()
    h.update(file.encode('utf-8'))
    h.update(b'\0')
    h.update(str(os.path.getsize(file)).encode('ascii'))
    h.update(b'\0')
    with open(file, 'rb') as fp:
        while True:
            chunk = fp.read(8192)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()

def ls_files(path, our_prefix):
    # porcelain=v2 gives us index-mode vs worktree-mode directly, so we
    # can tell a real type change (git-annex symlink materialized into
    # a regular file) apart from an ordinary content edit -- something
    # `ls-files -t`'s H/C tags cannot do (both look identical there).
    # Reading line-by-line (not -z) lets us process paths as git streams
    # them out instead of slurping the whole status output into memory
    # first; that does mean dealing with git's quoting ourselves, same
    # as before.  Plain `git status` already honors .gitignore, so no
    # separate check-ignore pass is needed for untracked files.
    proc = subprocess.Popen(
        ['git', '-c', 'core.quotePath=true', 'status',
         '--porcelain=v2', '--untracked-files=all', '--no-renames',
         '--', path],
        stdout=subprocess.PIPE, text=True, encoding='utf-8')
    for raw_line in proc.stdout:
        line = chomp(raw_line)
        kind = line[0]
        if kind == '1':
            # 1 <XY> <sub> <mHead> <mIndex> <mWorktree> <hHead> <hIndex> <path>
            fields = line.split(' ', 8)
            mode_index, mode_worktree, file = fields[4], fields[5], fields[8]
            # Only the git-annex materialization case is our business:
            # a symlink in the index (git-annex's placeholder) that has
            # become a regular file on disk.  A same-mode content edit
            # of an ordinary tracked file must NOT be re-keyed just for
            # having been touched -- `git rm --cached` it first if you
            # want it picked up (it'll then show up as untracked below).
            if mode_index != '120000' or mode_worktree not in ('100644', '100755'):
                continue
            status = 'T'
        elif kind == '?':
            file = line.split(' ', 1)[1]
            status = '?'
        else:
            # 'u' (unmerged): not our concern
            continue

        # Handle Git quote
        if file.startswith('"'):
            binfile = (file[1:-1]
                .encode('latin-1')
                .decode('unicode_escape')
                .encode('latin-1'))
            file = binfile.decode('utf-8')

        # ignore us
        if any(file.startswith(prefix) for prefix in our_prefix):
            continue

        # A path that is *currently* a symlink in the worktree is never
        # a re-index candidate: an untracked symlink is just weird, and
        # a still-symlinked git-annex placeholder hasn't been
        # materialized into real content yet (mode_worktree above
        # already rules this out for tracked entries, but a stray
        # untracked symlink needs this check explicitly).
        if os.path.islink(file):
            if '.git/annex/' in os.readlink(file):
                if DEBUG > 1:
                    print('note: skipping git-annex link %r'
                          % (file,), file=sys.stderr)
            else:
                if DEBUG > 0:
                    print('note: skipping symbolic link %r'
                          % (file,), file=sys.stderr)
            continue
        yield status, file
    proc.stdout.close()
    code = proc.wait()
    if code:
        sys.exit(code)

def main(argv):
    global DEBUG

    parser = argparse.ArgumentParser(
        prog='git annex-index',
        description='git-annex-add that cares about normalizing keys')
    parser.add_argument('-i', metavar='FILE', help='file of paths to add')
    parser.add_argument('-n', action='store_true', help='dry run and exit '
                        '(guaranteed to inflict no git-annex side effects)')
    parser.add_argument('-d', metavar='DIR', help='temp dir to use', default='tmp')
    parser.add_argument('-v', help='verbosity', action='count', default=0)
    parser.add_argument('-m', metavar='MESSAGE', help='commit message',
                        default='update with git-annex-index')
    parser.add_argument('--slow-it-down', help='restore legacy behavior', action='store_true')
    parser.add_argument('--edit', action='store_true', help='edit commit message')
    parser.add_argument('-f', metavar='FILTER', help='file extension filter')
    parser.add_argument('pathspec', nargs='*', help='paths to add')
    args = parser.parse_args(argv)
    if args.i is None and not args.pathspec:
        raise ValueError('missing -i and pathspec')
    if args.i is not None and args.pathspec:
        raise ValueError('conflicting options: -i and pathspec')
    if args.f is None:
        args.f = os.environ.get('GIT_ANNEX_INDEX_FILTER')
    if args.edit:
        sys.exit("error: Until we find a way to invoke EDITOR, --edit is unimplemented. Sorry :(")
    DEBUG = args.v

    # make sure anything in tmp/*/ actually gets indexed
    # or else git annex add will be very awkward
    gci = subprocess.Popen(
        ['git', 'check-ignore', '--stdin', '-v', '-n'],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        text=True, encoding='utf-8')
    for wantdir in (args.d, os.path.join(args.d, 'i'),
                    os.path.join(args.d, 'o')):
        gci.stdin.write(wantdir)
        gci.stdin.write('\n')
        gci.stdin.flush()
        ignore = gci.stdout.readline()
        matched, _ = ignore.split('\t', 1)
        if matched != '::':
            sys.exit("error: target directory {!r} is ignored by git.\n"
                     "error: you might want to specify something else with -d."
                     .format(args.d))

    os.mkdir(args.d)
    index = os.path.join(args.d, 'i')
    blobs = os.path.join(args.d, 'o')
    os.mkdir(index)
    os.mkdir(blobs)
    rollback = True
    dryrun = args.n
    processed = 0
    slowwww = args.slow_it_down
    try:
        if args.i is not None:
            if args.i == '-':
                processed += map_from_iterable(index, blobs, dryrun, args.f, sys.stdin)
            else:
                with open(args.i, encoding='utf-8') as fp:
                    processed = map_from_iterable(index, blobs, dryrun, args.f, fp)
        else:
            processed = map_from_iterable(index, blobs, dryrun, args.f, args.pathspec)

        if shutil.which('git-annex-commit') and shutil.which('git-annex-commit-editmsg'):
            annex_mesg = ['annex', 'commit', args.m]
        else:
            annex_mesg = ['-c', f'annex.commitmessage={args.m}', 'annex']

        stealthily = ['-c', 'annex.alwayscommit=false']
        if shutil.which('git-annex-silent'):
            annex_stfu = ['annex', 'silent']
        else:
            annex_stfu = [*stealthily, 'annex']

        if processed:
            cmd = ['git', *annex_mesg]
            cmd.extend(['add', blobs])
            subprocess.run(cmd, check=True)

            fixme = []
            forgetme = []
            for e in os.scandir(index):
                with open(e, encoding='utf-8') as inner:
                    extension, file = inner.read().split(' ', 1)
                ofile = os.path.join(blobs, e.name + extension)
                if slowwww:
                    subprocess.run(
                        ['git', *stealthily, 'mv', '-v', '--', ofile, file], check=True)
                    subprocess.run(
                        ['git', *annex_stfu, 'fix', '--', file], check=True)
                else:
                    if not os.path.exists(file):
                        os.replace(ofile, file)
                        print('+', 'mv', repr(ofile), repr(file))
                        fixme.append(file)
                        forgetme.append(ofile)
                    else:
                        print('#', 'mv', repr(ofile), repr(file))

            rollback = False

            ARG_MAX = 1024
            n = len(fixme)
            for i in range(0, n, ARG_MAX):
                j = min(i + ARG_MAX, n)
                subprocess.run(['git', *stealthily, 'update-index',
                                '--add', '--', *fixme[i:j]], check=True)
                subprocess.run(['git', *stealthily, 'update-index',
                                '--remove', '--', *forgetme[i:j]], check=True)
            for i in range(0, n, ARG_MAX):
                j = min(i + ARG_MAX, n)
                subprocess.run(['git', *annex_stfu, 'fix', '--', *fixme[i:j]], check=True)
        elif not dryrun:
            print('nothing added. no action is required.')
    finally:
        if not dryrun and rollback:
            for e in os.scandir(index):
                with open(e, encoding='utf-8') as fp:
                    extension, file = fp.read().split(' ', 1)
                ofile = os.path.join(blobs, e.name + extension)
                if not os.path.exists(file):
                    try:
                        os.replace(ofile, file)
                    except OSError:
                        pass
        shutil.rmtree(args.d, ignore_errors=True)

def map_from_iterable(index, blobs, dryrun, efilter, iterable):
    n = 0
    if efilter:
        efiltproc = subprocess.Popen(
            [efilter],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            text=True, encoding='utf-8')
    else:
        efiltproc = None
    forbidden = (index, blobs) # it's okay to not require trailing
    # slash since nobody except us will have the "tmp/" prefix anyways
    seen = set()  # dedup across overlapping pathspecs, not within a
    # single ls_files() call -- porcelain=v2 never reports a path twice
    for line in iterable:
        for status, file in ls_files(chomp(line), forbidden):
            if file in seen:
                continue
            seen.add(file)
            # untracked ('?') or a git-annex type-change ('T') are the
            # only statuses ls_files() ever yields; anything else was
            # already filtered out there.
            if status not in '?T':
                continue

            filehash = hashfile(file)

            ifile = os.path.join(index, filehash)

            if os.path.exists(ifile):
                with open(ifile, encoding='utf-8') as inner:
                    _, expected = inner.read().split(' ', 1)
                if file != expected:
                    raise RuntimeError(
                        'hash collision (at hash %s, new %r != old %r)'
                        % (filehash, file, expected))
                continue

            extension = '.'
            if efilter:
                efiltproc.stdin.write(file)
                efiltproc.stdin.write('\n')
                efiltproc.stdin.flush()
                extension = chomp(efiltproc.stdout.readline())
            if extension == '.':
                extension = guess_extension(file)
            if ' ' in extension:
                raise ValueError('extension cannot contain space: %r')

            filename = filehash + extension
            ofile = os.path.join(blobs, filename)
            with open(ifile, 'w', encoding='utf-8') as inner:
                inner.write(extension)
                inner.write(' ')
                inner.write(file)

            print(filehash, extension or "(none)", file)
            if dryrun:
                continue
            os.rename(file, ofile)
            n += 1

    if efiltproc is not None:
        efiltproc.terminate()
    return n

def guess_extension(file):
    filetype, encoding = mimetypes.guess_type(file)
    if filetype:
        extension = mimetypes.guess_extension(filetype)
        if extension:
            # Prefer .ogg to .oga if the file was named so
            # (Xiph.Org allows .ogg to be used for audio)
            if extension == '.oga' and file.lower().endswith('.ogg'):
                return '.ogg'
            return extension
    name = os.path.basename(file)
    left, dot, right = name.rpartition('.')
    return (dot + right if left and ' ' not in right else '').lower()

if __name__ == '__main__':
    main(sys.argv[1:])
