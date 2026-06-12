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
    # adding --cached just so --error-unmatch doesn't die
    # if i run this on any file that is already indexed
    glf = subprocess.Popen(
        ['git', '-c', 'core.quotePath=true', 'ls-files',
         '--cached', '--others', '--modified',
         '-t', '--error-unmatch', '--', path],
        stdout=subprocess.PIPE, text=True, encoding='utf-8')
    gci = subprocess.Popen(
        ['git', '-c', 'core.quotePath=true', 'check-ignore',
         '--stdin', '-v', '-n'],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        text=True, encoding='utf-8')
    # apply gitignore
    for line in glf.stdout:
        status, file = line.split(' ', 1)
        gci.stdin.write(file)
        gci.stdin.flush()
        ignore = gci.stdout.readline()
        matched, _ = ignore.split('\t', 1)
        if matched != '::':
            continue
        file = chomp(file)
        # Handle Git quote
        if file.startswith('"'):
            binfile = (file[1:-1]
                .encode('latin-1')
                .decode('unicode_escape')
                .encode('latin-1'))
            unifile = binfile.decode('utf-8')
        else:
            unifile = file
        # ignore us
        if any(unifile.startswith(prefix) for prefix in our_prefix):
            continue
        # git annex filter lies to us: "H" at a symlink *may*
        # mask a type change.  (That git-annex WILL canonicalize
        # incorrectly if we leave it to, say, git-annex-lock!!!)
        #
        # To give it the benefit of the doubt i am going to
        # assume all symlinks whose target exists is up for
        # a re-key / re-injection.
        if os.path.islink(unifile) and not (
            '.git/annex/' in os.readlink(unifile) and
            os.path.exists(unifile) and status in 'CH'
        ):
            if '.git/annex/' in os.readlink(unifile):
                if DEBUG > 1:
                    print('note: skipping git-annex link %r'
                          % (unifile,), file=sys.stderr)
            else:
                if DEBUG > 0:
                    print('note: skipping symbolic link %r'
                          % (unifile,), file=sys.stderr)
            continue
        yield status, unifile
    glf.terminate()
    gci.terminate()
    code = glf.returncode or gci.returncode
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

        if shutil.which('git-annex-silent'):
            annex_stfu = ['annex', 'silent']
        else:
            annex_stfu = ['-c', 'annex.alwayscommit=false', 'annex']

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
                        ['git', 'mv', '-v', '--', ofile, file], check=True)
                    subprocess.run(
                        [*git_annex_stfu, 'annex', 'fix', '--', file], check=True)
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
                subprocess.run(['git', *annex_stfu, 'update-index',
                                '--add', '--', *fixme[i:j]], check=True)
                subprocess.run(['git', *annex_stfu, 'update-index',
                                '--remove', '--', *forgetme[i:j]], check=True)
            for i in range(0, n, ARG_MAX):
                j = min(i + ARG_MAX, n)
                subprocess.run(['git', '-c', 'annex.alwayscommit=false',
                                'annex', 'fix', '--', *fixme[i:j]], check=True)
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
    seen = set()  # "HC" may show up twice as separate entries? wtf!?
    for line in iterable:
        for status, file in ls_files(chomp(line), forbidden):
            if file in seen:
                continue
            seen.add(file)
            # untracked or changed are fine
            if status not in '?C':
                continue

            # We let 'H' through only if we let it through earlier
            # in ls_files() as an annexed file awaiting a re-key.
            # Innocent files *can* get flagged otherwise because
            # for some fabulous reason, the same status is reported
            # for unrelated files.  Thanks for nothing, git-annex!
            if status == 'H' and not os.path.islink(ifile):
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
            # (Xipr.Org allows .ogg to be used for audio)
            if extension == '.oga' and file.endswith('.ogg'):
                return '.ogg'
            return extension
    name = os.path.basename(file)
    left, dot, right = name.rpartition('.')
    return (dot + right if left and ' ' not in right else '').lower()

if __name__ == '__main__':
    main(sys.argv[1:])
