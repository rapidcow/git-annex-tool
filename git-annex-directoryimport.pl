#!/usr/bin/env perl

use strict;
use warnings;

use Data::Dumper; # DEBUG :P

use Digest::MD5 qw(md5_hex);  # hashdirmixed, hashDirLower (branchHashDir)
use Fcntl qw(:flock);  # LOCK_EX
use File::Basename;
use File::Temp qw(tempdir);
use File::Spec;
use Getopt::Long;
use List::Util qw(any all);
use IPC::Open2;
use POSIX qw(:sys_wait_h access R_OK);  # WNOHANG; access() -- see -r _ below
use Time::HiRes ();  # sub-second stat(), for content-identifier logging

# Octal stat (OS) constants
use constant OS_IFLNK => '120000';
use constant OS_IFDIR => '040000';

# POSIX compat
use constant S_IFMT => 0777000;

#
# Be lax: Git asks the file type bits, so 040xxx -> dir ok.
# I don't think ls-tree would ever show non-standard modes,
# but whatever i suppose.
#
sub OS_ISDIR
{
	#
	# We are only certainly dealing with the wire format
	# of file modes, so interpret the digits as octal first.
	#
	(oct($_[0]) & S_IFMT) == (oct(OS_IFDIR) & S_IFMT);
}

my $prog = basename($0);
my $usage = (
	"usage: $prog "
	. "[--batch [-z]] [--nono] [--ask tty] [--amend] <hash-object args...> "
	. "remote [branch:]path\n"
	. "       $prog --touch [--batch [-z]] remote branch:path [path ...]\n"
);
my $status = 0;

GetOptions(
	'h|help' => \my $dohelp,
	'batch' => \my $stdin, '0|z' => \my $NULmode,
	'nono|n' => \my $nono,
	'b|backend=s' => \my $backend, 'rekey' => \my $rekey,
	'f|filter=s' => \my $sniffr,
	'm|mimedb=s' => \my $mimedb,
	'ask=s' => \my $ask,
	'amend' => \my $amend,
	'touch' => \my $touch,
) or die $usage;

if ($dohelp) {
	print $usage;
	exit $status;
}

@ARGV >= 2 or die $usage;
my ($remote, $target, @path) = @ARGV;

($stdin or @path) or die "missing --batch and import paths\n";
($stdin xor @path) or die "--batch mode and import paths are mutually exclusive\n";

#
# --touch is a whole separate, much cheaper mode: it doesn't hash
# anything or write any new tree/commit -- it just re-derives each
# file's already-known key (by reading it back out of the git tree
# a prior import already wrote) and refreshes that key's CID journal
# entry, so an export remote's presence check passes again without
# redoing the import.  None of the other flags below have any meaning
# for it.
#
if ($touch) {
	$amend and die "--touch: cannot be combined with --amend\n";
	$rekey and die "--touch: cannot be combined with --rekey\n";
	defined $backend and die "--touch: cannot be combined with --backend\n";
	defined $sniffr and die "--touch: cannot be combined with --filter\n";
	defined $mimedb and die "--touch: cannot be combined with --mimedb\n";
	defined $ask and die "--touch: cannot be combined with --ask\n";
	$nono and die "--touch: cannot be combined with --nono\n";
}

my $GIT_DIR = `git rev-parse --git-dir`;
defined $GIT_DIR or die "cannot haz GIT_DIR (Not in a git repository?)\n";
chomp $GIT_DIR;
my $JOUR_LOCK = File::Spec->catfile($GIT_DIR, "annex", "journal.lck");
my $JOUR_ROOT = File::Spec->catfile($GIT_DIR, "annex", "journal");

#
# Opened once, up front (cheap).  We do NOT hold this locked for the
# whole run: `git annex setpresentkey --batch` (spawned below) takes
# and releases this same lock once per key it processes, so holding
# it continuously here would stall every one of its writes.  Instead,
# each journal read-modify-write critical section (see
# write_maplog_entry() below) flocks it just for its own duration.
#
open my $jour_lock, '>>', $JOUR_LOCK or die "open $JOUR_LOCK: $!\n";

#
# Precise (BSD/Darwin/Linux, for now) nanosecond-exact stat(), via
# Inline::C -- see mtime_to_sec_ps()'s big comment for WHY this is
# needed: Time::HiRes::stat's IEEE double can't exactly represent
# nanosecond-resolution mtimes at current epoch magnitudes, but
# checkExportContent (Remote/Directory.hs) needs an exact string match
# against what git-annex will later independently recompute.
#
# Only attempted when we'll actually need it ($nono skips all CID
# writing, so skip the compile too -- no reason to risk a missing
# C-compiler failure on a codepath that doesn't need it) and only on
# platforms where we know which struct-stat field carries the
# sub-second mtime as an exact integer timespec: Darwin/*BSD name it
# `st_mtimespec.tv_sec`/`.tv_nsec`; Linux names the same idea
# `st_mtim.tv_sec`/`.tv_nsec` (glibc exposes `st_mtim` when
# _POSIX_C_SOURCE >= 200809L, which we define explicitly below rather
# than relying on glibc's default feature-test macros).  Anywhere
# else (Windows, whatever), $HAVE_PRECISE_STAT stays false and
# import_file() falls back to the existing Time::HiRes-based
# mtime_to_sec_ps() -- imprecise, but present -- with a one-time
# warning so that fallback can't silently become "the normal path"
# on some platform without anyone noticing.
#
my $HAVE_PRECISE_STAT = 0;
my $warned_imprecise_stat = 0;

unless ($nono) {
	my %bsdish = map { $_ => 1 } qw(darwin freebsd openbsd netbsd dragonfly);
	my $is_linux = $^O eq 'linux';
	if ($bsdish{$^O} || $is_linux) {
		#
		# Cache compiled output under .git/annex/, not the default
		# (cwd/_Inline/) -- we don't want to litter the repo's
		# working tree with build artifacts.  Keyed per-repo, which
		# is fine: the C here is tiny, first-run compile is ~1-2s,
		# every run after that just loads the cached .so (~instant;
		# see final report for measured numbers).
		#
		my $inline_dir = File::Spec->catdir($GIT_DIR, "annex", "directoryimport-inline");
		my $mtime_field = $is_linux ? 'st_mtim' : 'st_mtimespec';
		my $feature_defines = $is_linux ? "#define _POSIX_C_SOURCE 200809L\n" : "";
		my $c_src = $feature_defines . <<"END_C";
#include <sys/types.h>
#include <sys/stat.h>
#include <stdio.h>

/*
 * One stat(2) call -- inode, size, and raw integer mtime
 * seconds+nanoseconds ($mtime_field, exact-integer timespec
 * struct stat field on this platform), space-separated in a static
 * buffer.  All four numbers come from the SAME syscall, so they're
 * guaranteed to describe the same snapshot of the file (no TOCTOU
 * window between separately fetching inode vs. size vs. mtime).  No
 * floating point anywhere on this side -- nsec is a plain integer,
 * exact.
 *
 * Empty string return means stat() failed (nonexistent, EACCES on
 * a parent dir, etc.); caller treats that like -e failing.
 */
char* gadi_precise_stat(char *path) {
	static char buf[256];
	struct stat st;

	if (stat(path, &st) != 0) {
		buf[0] = '\\0';
		return buf;
	}

	snprintf(buf, sizeof(buf), "%llu %llu %ld %ld",
		(unsigned long long) st.st_ino,
		(unsigned long long) st.st_size,
		(long) st.$mtime_field.tv_sec,
		(long) st.$mtime_field.tv_nsec);

	return buf;
}
END_C
		eval {
			require File::Path;
			File::Path::make_path($inline_dir);
			require Inline;
			Inline->import(C => Config => DIRECTORY => $inline_dir);
			Inline->import(C => $c_src);
			1;
		} or do {
			my $err = $@;
			warn "warning: Inline::C setup for precise $^O stat() failed; " .
				"falling back to imprecise Time::HiRes-based mtimes for " .
				"content-identifier logging: $err";
		};
		$HAVE_PRECISE_STAT = 1 if defined &gadi_precise_stat;
	}
}

#
# Perl-side wrapper: returns (inode, size, sec, ps) on success (ps in
# picoseconds, exact -- just nsec*1000, no rounding needed), or the
# empty list if precise stat isn't available/wired up, or the
# underlying stat() failed.  Callers should fall back to
# mtime_to_sec_ps() + the already-in-hand Time::HiRes::stat() data in
# either of those cases.
#
sub precise_stat
{
	my ($fn) = @_;
	return unless $HAVE_PRECISE_STAT;

	my $raw = gadi_precise_stat($fn);
	return unless defined $raw && length $raw;

	my ($inode, $size, $sec, $nsec) = split ' ', $raw;
	return unless defined $nsec;

	($inode, $size, $sec, $nsec * 1000);
}

my $myid = `git config annex.uuid`;
defined $myid and length $myid or die "missing annex.uuid\n";
chomp $myid;

my $urid = `git config remote.$remote.annex-uuid`;
defined $urid and length $urid or die "bad remote \`$remote': missing annex-uuid\n";
chomp $urid;

my $root = `git config remote.$remote.annex-directory`;
defined $root and length $root or die "bad remote \`$remote': missing annex-directory\n";
chomp $root;

-e $root or die "bad remote \`$remote': directory does not exist: \`$root'\n";
-d _ or die "bad remote \`$remote': not a directory: \`$root'\n";

unless ($target =~ /:/) {
	die "missing : in [branch:]path\n";
}
my ($branch, $topath) = split ':', $target, 2;
if ($branch eq 'git-annex') {
	die "illegal branch name: $branch\n";
}
# A trailing slash is OK
$topath =~ s/\/$//;

# Save base tree

#
# the Empty tree is not a constant in the sense that 1 or 2 are.
# In fact, run this too soon and we'd be showing an unintellible
# error, showing that we're not in a git repository (or worse,
# the git binary is absent)... et cetera.  But because i am lazy
# so, instead of properly inspecting error code, i just defer
# stuff like these that are less likely to fail in a row here. :P
#
# Due to this i am also not going to make this inlineable...
# (I think i probably could try... but nah.  I'm good today. :)
#
{
	my $null;
	sub EMPTY
	{
		local $/ = "\012";
		unless (defined $null) {
			$null = `git hash-object -t tree --stdin </dev/null`;
			defined $null or die "git hash-object -t tree --stdin </dev/null: $!\n";
			chomp $null;
		}
		return $null;
	}
}


my ($orig, $base);
if (length $branch) {
	$orig = `git rev-parse --verify refs/heads/$branch`;
	defined $orig or exit ($? >> 8 || $! || 255);
	chomp $orig;
	#
	# --touch doesn't regard refs/remotes/$remote/* at all -- it's not
	# creating an export, just refreshing CID entries -- so skip this
	# bookkeeping ref update for it.
	#
	unless ($touch) {
		system "git update-ref refs/remotes/$remote/$branch $orig"
			and exit ($? || $! || 255);
	}
	$base = `git rev-parse --verify $orig^{tree}`;
	defined $base or exit ($? >> 8 || $! || 255);
	chomp $base;
} else {
	$base = EMPTY;
}

run_touch($orig) if $touch;   # never returns

my %tree;

#
# --amend support: pre-populate %tree with the existing contents of
# $base:$topath, so a partial (re-)import -- a handful of files
# passed this run, e.g. to replace a couple that turned out corrupt --
# only overwrites those specific entries downstream in
# set_tree_by_path(), rather than %tree starting empty and wiping out
# every previously-imported file under $topath that isn't part of
# this run's batch.  (Everything OUTSIDE $topath is already preserved
# unconditionally by set_tree_by_path()'s own round-tripping of
# sibling entries -- see its ls-tree loop below -- so --amend only
# needs to concern itself with $topath's own contents.)
#
# `git ls-tree -r` recursively lists only the leaves (blobs etc, no
# intermediate tree entries) with full paths relative to $tish --
# exactly the input shape set_by_path() already knows how to fold
# into %tree, synthesizing the intermediate directory nodes itself.
#
sub populate_tree_from_git
{
	my ($tree, $tish) = @_;

	open my $ls, '-|', qw(git ls-tree --full-tree -r -z), $tish
		or die "exec ls-tree --full-tree -r -z $tish: $!\n";

	local $/ = "\0";
	while (<$ls>) {
		chomp;
		my ($info, $name) = split /\t/, $_, 2;
		my ($mode, $type, $oid) = split ' ', $info, 3;
		set_by_path($tree, $name, $mode, $type, $oid);
	}

	unless ($! = 0, close $ls) {
		my $why = $! ? "due to error: $!"
			: $? & 127 ? "with signal @{[$? & 127]}"
			: "with code @{[$? >> 8]}";
		die "ls-tree --full-tree -r -z $tish exited $why\n";
	}
}

# Sanity check: we only import to a (new, or possibly existing) tree.
#
# This will be quite noisy on new paths without
# re-opening STDERR to /dev/null, but will do...
{
	open my $out, '-|', qw(git cat-file -t), "$base:$topath"
		or die "exec git cat-file: $!\n";
	my $type = <$out>;
	close $out;

	if (defined $type && (chomp $type, $type ne 'tree')) {
		die "E: refusing to clobber a $type at path `$base:$topath'.\n";
	}

	populate_tree_from_git(\%tree, "$base:$topath")
		if $amend && defined $type && $type eq 'tree';
}

# Save git-annex state
my $annex = `git rev-parse --verify refs/heads/git-annex`;
defined $annex or exit ($? >> 8 || $! || 255);
chomp $annex;
system "git update-ref refs/remotes/$remote/git-annex $annex"
	and exit ($? >> 8 || $! || 255);

{
	my %chld_pid;
	sub adopt {
		foreach (@_) {
			$chld_pid{$_} = 1;
		}
	}
	sub disown {
		foreach (@_) {
			delete $chld_pid{$_};
		}
	}
	sub reap {
		my ($wopt) = (@_, WNOHANG);
		foreach (keys %chld_pid) {
			if ((my $child = waitpid($_, $wopt)) > 0) {
				disown $child;
				return $child;
			}
		}
		return -1;
	}
}

my @hash_ob_argv;
push @hash_ob_argv, '--backend' => $backend  if defined $backend;
push @hash_ob_argv, '--filter'  => $sniffr   if defined $sniffr;
push @hash_ob_argv, '--mimedb'  => $mimedb   if defined $mimedb;
push @hash_ob_argv, '--rekey'                if defined $rekey;

my $tmp = tempdir( CLEANUP => 1 );
adopt my $hd = open2 my ($hi, $ho), 'git',
	'annex-hash-object', qw(-u --batch -z), @hash_ob_argv;
adopt my $wd = open2 my ($wi, $wo), qw(git
	hash-object --stdin-paths --no-filters),
	('-w') x !$nono;
# Keep location logs in a jar(journal)
adopt my $sd = open2 my ($si, $so), qw(git
	-c annex.alwayscommit=false
	annex setpresentkey --batch) unless $nono;

$SIG{CHLD} = sub {
	#
	# SIGCHLD fires for ANY reaped child of this process, not just
	# hd/wd/sd -- e.g. the backtick/system() calls sprinkled all over
	# this script (git cat-file, git rev-parse, ...), or a compiler
	# subprocess forked by Inline::C.  Only treat it as fatal when we
	# actually lost one of OUR tracked children (mirrors the $bad
	# guard the second $SIG{CHLD} handler, below, already uses for
	# git mktree) -- previously this exited unconditionally on every
	# single SIGCHLD delivery, fatally, regardless of which process
	# it was actually for.
	#
	my $bad;
	while ((my $child = reap) > 0) {
		my $proc = $child == $hd ? "git-annex-hash-object"
			: $child == $wd ? "git hash-object"
			: $child == $sd ? "git annex setpresentkey"
			: next;
		my $code = $? & 127 ? "signal @{[$? & 127]}" : "code @{[$? >> 8]}";
		print STDERR "[$proc exited with $code]\n";
		$bad = 1;
	}
	if ($bad) {
		# Delete ourselves.
		$SIG{CHLD} = "IGNORE";
		# Can't really continue without any of these children.
		exit 255;
	}
};

# Maybe Open2 already sets autoflush?
# Eh who knows.
select(( select($ho), $| = 1 )[0]);
select(( select($wo), $| = 1 )[0]);
select(( select($so), $| = 1 )[0]) unless $nono;

sub write_key
{
	local ($., $/);
	my ($link, $key, $fn, $fh, $oid);

	($link) = @_;
	$key = basename($link);
	$fn = File::Spec->join($tmp, $key);

	open $fh, '>', $fn or die "write_key: open $key: $!\n";
	print $fh $link and close $fh or die "write_key: $key: $!\n";

	$/ = "\012";
	print $wo "${fn}$/";
	# git hash-object dies at this point anyways; no point in continuing.
	defined ($oid = <$wi>) or die "write_key: $key: hash-object EOF\n";

	unlink $fn;
	chomp $oid;
	$oid;
}

sub file_hash
{
	local ($., $/);
	my ($fn, $key);

	($fn) = @_;
	$/ = "\0";
	print $ho "${fn}$/";
	defined ($key = <$hi>) or die "file_hash: \`$fn': annex-hash-object EOF\n";

	chomp $key;
	if (!$key) {
		warn "file_hash: \`$fn': annex-hash-object failed\n";
	}
	$key;
}

sub setpresentkey
{
	local ($., $/);
	my ($key, $out);

	($key) = @_;

	$/ = "\012";
	print $so "$key $urid 1$/";
	defined ($out = <$si>) or die "setpresentkey EOF\n";

	unless ($out =~ /setpresentkey \Q$key\E ok/) {
		warn "setpresentkey: did not get confirmation from git-annex?\n";
	}
}

#
# --- git-annex branch journal: generic MapLog read/write machinery ---
#
# Both export.log and <key>.log.cid share the same on-wire format
# (Logs/MapLog.hs): each line is "<clock> <field> <value>\n", where
# <clock> is a plain decimal integer (a trailing "s" is accepted but
# not required -- Utility/TimeStamp.hs's parserPOSIXTime treats it as
# optional), and duplicate <field> lines are folded by keeping the one
# with the highest clock (ties broken arbitrarily/last-wins, per the
# MapLog.hs `best` function using a non-strict ">").
#

sub read_maplog
{
	# Copy only!  We want to round-trip the raw lines verbatim.
	my %jour;
	chomp (my @lines = @_);

	foreach (@lines) {
		my ($clock, $field, $value) = split ' ', $_, 3;
		next unless defined $field;
		$clock =~ s/s$//;

	# Loose at tiebreakers; last critter wins?
		unless (exists $jour{$field} && $clock < $jour{$field}->{clock}) {
			$jour{$field} = {
				clock => $clock,
				value => $value,
			};
		}
	}

	%jour;
}

#
# Given a folded MapLog map and a field, return a clock value that is
# guaranteed to be strictly greater than whatever is already recorded
# for that field (or just $witness itself -- default: now -- if there's
# no existing entry, or $witness already exceeds it).
#
# ("Git annex calls this thing "vector clock"; i have no idea what
# that is... perhaps vector = monotonic?)
#
sub next_clock
{
	my ($jour, $field, $witness) = @_;
	$witness = time unless defined $witness;

	if (exists $jour->{$field} && $witness <= $jour->{$field}->{clock}) {
		#
		# Lie about our clock, shhhhhh...
		#
		$witness = $jour->{$field}->{clock} + 1;
	}

	$witness;
}

#
# journalFile mangling (Annex/Journal.hs):
#   mangle c | isPathSeparator c = '_'
#            | c == '_'          = "__"
#            | otherwise         = c
# A single left-to-right per-character fold: order between the two
# special cases doesn't matter since a character can't be both.
#
sub journal_mangle
{
	my ($path) = @_;
	my $out = '';
	foreach my $c (split //, $path) {
		if ($c eq '_') {
			$out .= '__';
		} elsif ($c eq '/') {
			$out .= '_';
		} else {
			$out .= $c;
		}
	}
	$out;
}

#
# Read (if present) + fold + compute new clock + atomically append one
# fresh line + write back, for the journal file corresponding to
# branch-relative path $relpath (e.g. "export.log" or
# "<h1>/<h2>/<key>.log.cid").  Locking is scoped to just this
# read-modify-write; see the note by $jour_lock above for why.
#
# Returns the clock actually used (which the caller may need again,
# e.g. export.log's $witness is reused for nothing else currently, but
# keeping it symmetric is cheap and matches next_clock()'s contract).
#
{
my $tmp_ctr = 0;
sub write_maplog_entry
{
	my ($relpath, $field, $value, $witness) = @_;
	my $jourfile = File::Spec->catfile($JOUR_ROOT, journal_mangle($relpath));
	my (@lines, %jour);

	flock $jour_lock, LOCK_EX or die "flock LOCK_EX: $!\n";

	if (-f $jourfile) {
		open my $jf, '<', $jourfile
			or die "journal open $relpath: $!\n";
		@lines = <$jf>;
		close $jf;
	} else {
		@lines = `git cat-file blob refs/heads/git-annex:$relpath 2>/dev/null`;
	}
	%jour = read_maplog(@lines);
	$witness = next_clock(\%jour, $field, $witness);

	#
	# Atomic write: build the temp file in the SAME directory as the
	# target (never File::Temp's default /tmp, which may be a
	# different filesystem -- that'd make the rename() a cross-device
	# copy-in-disguise, not atomic), then rename() onto the target.
	#
	my $tmpfile = File::Spec->catfile($JOUR_ROOT, ".tmp.$$." . (++$tmp_ctr));
	my $ok = eval {
		open my $out, '>', $tmpfile
			or die "journal open tmp for $relpath: $!\n";
		print $out @lines, "${witness}s $field $value\n" and close $out
			or die "journal write $relpath: $!\n";
		rename $tmpfile, $jourfile
			or die "journal rename $relpath: $!\n";
		1;
	};
	unless ($ok) {
		my $err = $@;
		unlink $tmpfile;
		flock $jour_lock, LOCK_UN;
		die $err;
	}

	flock $jour_lock, LOCK_UN;
	$witness;
}
}

#
# hashDirLower (Annex/DirHashes.hs), with the default HashLevels 2:
#   hashDirLower n k = hashDirs n 3 $ S.take 6 $ hashByteString $
#       digestToHash $ md5s $ serializeKey' $ nonChunkKey k
# digestToHash renders the MD5 digest via `convertToBase Base16`
# (Utility/Hash/Types.hs), i.e. plain lowercase hex -- confirmed by
# reading that source, and cross-checked live against the real repo's
# git-annex branch (a known key's .log path landed exactly where this
# formula predicts; see conversation).  serializeKey' of an ordinary
# key (no '&', '%', ':', '/' in it) is just the key string itself, the
# same string already held in $key elsewhere in this script.
#
sub hashdirlower
{
	my ($key) = @_;
	my $h = md5_hex($key);
	(substr($h, 0, 3), substr($h, 3, 3));
}

#
# The branch-relative path of a key's remote content-identifier log,
# per remoteContentIdentifierLogFile (Logs.hs): branchHashDir key </>
# keyFile key <> ".log.cid".  keyFile of an ordinary key is the key
# string itself (see hashdirlower's comment above).
#
sub cid_log_path
{
	my ($key) = @_;
	my ($h1, $h2) = hashdirlower($key);
	"$h1/$h2/$key.log.cid";
}

#
# showInodeCache (Utility/InodeCache.hs):
#   showInodeCache (InodeCache (InodeCachePrim inode size (MTimeHighRes mtime))) =
#     let (t, d) = separate (== '.') (takeWhile (/= 's') (show mtime))
#     in unwords [ show inode, show size, t, d ]
#
# `mtime :: POSIXTime` is `Data.Fixed.Pico` under the hood: picosecond
# resolution, backed by an arbitrary-precision Integer -- exact, no
# float involved on the Haskell side.  Its Show instance (by way of
# NominalDiffTime's, which is what POSIXTime really is) appends a
# literal "s" (stripped above by takeWhile) after formatting the
# number via Data.Fixed's showFixed logic, which:
#   - if the picosecond fraction is exactly 0, shows ONLY the integer
#     seconds, with NO decimal point at all (not even ".0");
#   - otherwise, zero-pads the fraction on the LEFT to 12 digits (Pico's
#     resolution is 10^12), then strips trailing zeros from the right
#     (at least one nonzero digit always remains in this branch).
#
# Consequence for the exact-zero-fraction case: `separate (== '.')`
# finds no '.' in the string, so d = "" (empty).  `unwords [inode,
# size, t, ""]` still inserts the separating space before that empty
# 4th field, i.e. Haskell's `unwords` is a plain `intercalate " "`
# with no special-casing of empty elements -- so the result has a
# TRAILING SPACE.  We replicate that exactly below (via Perl's join,
# which has the identical no-special-casing behaviour), since
# Remote/Directory.hs's checkExportContent compares these strings for
# exact equality.
#
# CONFIDENCE NOTE (please read before relying on this in anger):
# I do not have a working GHC/runghc on this system, so the trimming
# semantics above are derived from documentation/memory of `base`'s
# Fixed/Pico Show instance, NOT verified by actually running GHC.
# They ARE, however, cross-checked against real .log.cid entries
# pulled read-only from the user's live git-annex branch this session
# (e.g. fractions with preserved leading zeros and variable trimmed
# width, such as "07200864" and "055087484"), which matches this
# model and rules out several plausible alternative behaviours (e.g.
# "always 12 digits" or "leading zeros stripped too").
#
sub format_inode_cache
{
	my ($inode, $size, $sec, $ps) = @_;   # 0 <= $ps < 10**12
	my $frac = '';
	if ($ps != 0) {
		$frac = sprintf('%012d', $ps);
		$frac =~ s/0+$//;
	}
	join(' ', $inode, $size, $sec, $frac);
}

#
# Split a Time::HiRes::stat() hi-res mtime (a float: whole seconds
# plus a best-effort fractional part) into (integer seconds, integer
# picoseconds).
#
# This is the FALLBACK path, used when precise_stat() (see above --
# Inline::C, BSD/Darwin only for now) isn't available: no C compiler,
# platform not yet supported (Linux, Windows, ...), or --nono (which
# skips setting up Inline::C at all).  import_file() warns once, the
# first time it actually falls back to this, so it can't silently
# become "the normal path" on some platform without anyone noticing.
#
# BIG CAVEAT, empirically confirmed this session (see conversation):
# Perl's Time::HiRes::stat on this system returns a plain IEEE double
# (nvsize=8, no long double) for the combined "seconds.fraction"
# value.  At current epoch magnitudes (~1.7-1.8 billion seconds), a
# double's ULP there is ~2^-22s =~ 238 NANOSECONDS -- coarser than the
# nanosecond-resolution timestamps real filesystems like APFS actually
# store.  Concretely: for a file with true raw mtime
# 1787419732.234662555 (verified via GNU `stat --format='%.9Y'`,
# which reads the raw stat(2) tv_nsec integer directly, no float
# involved), Time::HiRes::stat returned 1787419732.23466253280639648,
# i.e. WRONG starting at the 8th fractional digit -- not just "extra
# noise past the true precision", an actually incorrect value at that
# position.  perldoc Time::HiRes says as much itself: "do not expect
# nanosecond resolution, or even a microsecond resolution."
#
# This is a fundamental limitation of combining a large epoch integer
# and a tiny fraction into one IEEE double, not something fixable by
# reformatting after the fact -- the bits are simply gone by the time
# Perl sees the value.  Since Remote/Directory.hs's checkExportContent
# does exact string equality against what git-annex will *later*
# independently (and exactly, via Haskell's arbitrary-precision Pico)
# recompute from the same file, a mismatched low-order digit here
# means that particular recorded CID silently fails to validate later
# -- exactly the class of bug this whole feature exists to fix.
#
# On the user's actual import target (an APFS volume, confirmed
# nanosecond-resolution) this is now only a fallback: precise_stat()
# above (Inline::C, reading st_mtimespec.tv_nsec directly as an
# integer, no float involved) gives an exact match instead -- see its
# comment and the final report for the empirical before/after. This
# function remains correct on its own terms for filesystems with
# <= ~microsecond mtime resolution, and as the least-bad fallback
# everywhere precise_stat() isn't available.
#
sub mtime_to_sec_ps
{
	my ($mtime) = @_;
	my $sec = int($mtime);
	my $frac = $mtime - $sec;
	$frac = 0 if $frac < 0;   # paranoia; shouldn't happen
	my $ps = int($frac * 1_000_000_000_000 + 0.5);
	if ($ps >= 1_000_000_000_000) {
		$ps -= 1_000_000_000_000;
		$sec += 1;
	}
	($sec, $ps);
}

# As for "." and "..": they're special, even on MSDOS.
#  Please, if any one uses it for file name, i will
#  personally slam them with a sledgehammer.
#
# And while technically not a constraint for Unix paths...
# Git itself hates ".git"; it's probably best to not
#  fight it.  (If we could "escape" the dot, it'd be
#  best, but for now we just pretend we don't see it.)
#
my %nono = map { $_ => 1 } qw( . .. .git );

sub sane_unix_path
{
	my ($fb) = @_;
	# Canonicalize... (on a real Unix where filenames
	# are produced by, say find(1), we may see ".".)
	$fb = File::Spec->canonpath($fb);
	# Volume should be safe to discard even on the
	# big scary MSDOS, since this is relative path
	my (undef, $dir, $file) = File::Spec->splitpath($fb);
	my @path = File::Spec->splitdir($dir);
	push @path, $file;
	# Empty path components might be legit though;
	# this happens for Unix directories, which can and
	# *will* end in a "/" when produced by splitpath,
	# that is effectively a trailing segment with an
	# empty component.
	@path = grep { length } @path;
	# Invalidate funny names
	any { $_ =~ m([\0\/]) || $nono{$_} } @path and return;
	join '/', @path;
}

# Parent path length
sub pplen
{
	my ($p) = @_;
	scalar @{[ $p =~ m([^\/]+)g ]};
}

sub set_by_path
{
	my ($tree, $path, $mode, $type, $oid) = @_;
	my @path = split '/', $path;
	my $name;

	foreach my $i (0 .. $#path-1) {
		$name = $path[$i];
		unless (exists $tree->{$name}) {
			$tree->{$name} = {};
		}
		unless (ref($tree->{$name}) eq 'HASH') {
			my $inpath = join '/', @path[0 .. $i];
			warn "warning: mode change at interior node ",
				"\`$inpath': ", $tree->{$name}->[0],
				" -> directory\n";
			$tree->{$name} = {};
		}
		$tree = $tree->{$name};
	}

	$name = $path[$#path];
	if (exists $tree->{$name}) {
		if (ref($tree->{$name}) eq 'HASH') {
			warn "warning: mode change at leaf node ",
				"\`$path': directory -> $mode\n";
		} elsif ($tree->{$name}->[0] != $mode) {
			warn "warning: mode change at leaf node \`$path': ",
				$tree->{$name}->[0], " -> $mode\n";
		}
	}
	if (all { defined } $mode, $type, $oid) {
		$tree->{$path[$#path]} = [ $mode, $type, $oid ];
	} else {
		#
		# pretty low-level operation; it doesn't
		# prune parent directories when they become
		# empty indirectly after this deletion.
		#
		# Also, since we are not the ultimate wire
		# format (and also in that we will be later
		# used to represent deltas), we are allowed
		# to be impure with the types here.
		#
		$tree->{$path[$#path]} = undef;
	}
}

#
# Interactive y/N prompt over an explicit controlling TTY (--ask
# $(tty)), NOT stdin/stdout: our stdout is the key/path batch protocol
# (piped onward to `git mktree --batch`, etc.), and stderr may well be
# /dev/null, so neither is a safe place to surface a question to a
# human -- the TTY passed via --ask is the only reliable channel back
# to whoever's driving this run.
#
# Opens $ask fresh on every call (no long-lived handle to fumble
# across retries), writes the prompt, reads one line back.  Returns
# true only for a bare "y"/"Y" answer -- anything else (blank Enter
# included) is "no", matching the (y/N) default shown.  If the tty
# can't be opened, or hits EOF before answering, warns once and
# returns false -- nothing further to ask, so treat it as "no".
#
sub ask_yaNA
{
	chomp (my ($prompt) = @_);
	my $tty;

	unless (open $tty, '+>', $ask) {
		warn "warn: unable to open tty \`$ask'\n";
		return;
	}

	print $tty $prompt;
	print $tty " (y/N) ";

	my $answer = <$tty>;
	unless (defined $answer) {
		# Distinguish a clean EOF (tty closed at the other end) from
		# an actual read error ($!) -- checked here, before close()
		# has a chance to clobber $!.
		warn "warn: unable to open tty \`$ask': " .
			"@{[eof($tty) ? 'EOF' : qq($!)]}\n";
		close $tty;
		return;
	}
	close $tty;

	chomp $answer;
	$answer =~ /^y$/i;
}

#
# --touch's per-file worker.  Unlike import_file(), this never hashes
# file content: the key is already known -- it's sitting right there
# as the final path component of whatever a prior import wrote as the
# git file's content (an annex symlink target, or the equivalent
# pointer-file text; both end in ".../<key>/<key>"), exactly the same
# "basename() of a .../key/key-shaped string" trick write_key() above
# already relies on.  We just read that back with git-cat-file, then
# refresh the (key, this remote)'s CID journal entry from a fresh
# stat() of the actual on-disk file -- the same stat/precise_stat/
# format_inode_cache/write_maplog_entry pipeline import_file() uses,
# just without any of the hashing/tree-building around it.
#
# $base is already the resolved tree at refs/heads/$branch:$topath
# (see run_touch() below) -- NOT the branch's root tree -- so paths
# are looked up directly under it, with no further $topath prefixing.
# Passed in explicitly (rather than closed over) so this plain
# top-level sub has no dependency on run_touch()'s own scope.
#
# Returns true on success; on any per-file problem (missing from the
# tree, missing/unreadable on disk, ...) warns and returns false --
# never dies, so one bad file doesn't abort the whole batch.
#
sub touch_file
{
	my ($fb, $base) = @_;

	if (File::Spec->file_name_is_absolute($fb)) {
		warn "touch_file: \`$fb': absolute path\n";
		return 0;
	}

	my $path = sane_unix_path($fb);
	unless (defined $path) {
		warn "touch_file: \`$fb': not representable as a sane Unix path\n";
		return 0;
	}

	my $content;
	{
		#
		# Deliberately not batched (-p, not --batch): --touch is not
		# the hot path the main import loop is, so a plain per-file
		# git-cat-file is fine.  Also deliberately not silencing
		# stderr -- same philosophy as the "Sanity check" block above:
		# git's own "fatal: ..." on a missing path is useful noise,
		# not something to hide.
		#
		open my $cf, '-|', qw(git cat-file -p), "$base:$path"
			or die "exec git cat-file: $!\n";
		local $/;
		$content = <$cf>;
		unless (close $cf) {
			warn "touch_file: \`$fb': not found at ".
				"\`$branch:$topath/$path'\n";
			return 0;
		}
	}
	unless (defined $content && length $content) {
		warn "touch_file: \`$fb': empty git file at ".
			"\`$branch:$topath/$path'\n";
		return 0;
	}
	chomp $content;
	my $key = basename($content);
	unless (length $key) {
		warn "touch_file: \`$fb': could not derive a key from \`$content'\n";
		return 0;
	}

	my $fn = File::Spec->join($root, $fb);
	my @st = Time::HiRes::stat($fn);
	unless (@st) {
		warn "touch_file: \`$fb': does not exist\n";
		return 0;
	}
	unless (-f _) {
		warn "touch_file: \`$fb': not a file\n";
		return 0;
	}
	#
	# A real access(2), not -r _: on FUSE-backed emulated storage
	# (e.g. Android's scoped-storage daemon), the stat mode/uid/gid
	# -r bases its answer on are a fixed compatibility fiction --
	# the daemon's own access() check is the actual authority and
	# can disagree with them in either direction.
	#
	unless (access($fn, R_OK)) {
		warn "touch_file: \`$fb': file not readable\n";
		return 0;
	}

	my ($inode, $size, $sec, $ps) = precise_stat($fn);
	unless (defined $ps) {
		unless ($warned_imprecise_stat) {
			warn "warning: no precise sub-second stat() available " .
				"on this platform (\$^O=$^O) -- content-identifier " .
				"mtimes will use Time::HiRes's imprecise double, " .
				"which may not exactly match what a later fsck " .
				"recomputes on nanosecond-resolution filesystems\n";
			$warned_imprecise_stat = 1;
		}
		($inode, $size) = @st[1, 7];
		($sec, $ps) = mtime_to_sec_ps($st[9]);
	}
	write_maplog_entry(
		cid_log_path($key), $urid,
		format_inode_cache($inode, $size, $sec, $ps),
	);

	1;
}

#
# --touch's whole run: read-only against refs/heads/$branch (no
# update-ref, no graft dance, no tree/commit at all -- the branch
# named in the second argument is used solely to read back the
# already-imported tree).  Lenient about that tree-ish: a single
# "does $orig:$topath exist" check, rather than separately requiring
# $topath to exist as its own additional step -- if it parses, we use
# it, whatever it turns out to be.
#
# $orig -- refs/heads/$branch's commit -- is passed in already
# resolved by our caller (it needed it anyway, to pin the base tree
# for the normal, non-touch import machinery this call sits between);
# no need to re-resolve $branch from scratch here.  Reusing that one
# frozen commit for the tree lookup (and everything downstream: every
# touch_file() call and the export.log write) rather than re-deriving
# it from $branch again means a concurrent commit landing on the
# branch mid-run can't produce inconsistent results across this run's
# own file lookups.
#
# Refreshes each requested file's CID journal entry via touch_file()
# above, and unconditionally refreshes export.log's own entry for this
# remote to match (same vector-clock journal machinery as the CID
# entries) -- export.log is written to, never read as a precondition:
# we don't care whether it already has an entry for this remote or
# not, since --touch doesn't treat it as authoritative.
#
# Finally folds the journal with a plain `git annex merge` (no `-c`
# overrides, so regular git config -- e.g. whatever the user has set
# for annex.* -- fully applies) and exits.  Never returns.
#
sub run_touch
{
	my ($orig) = @_;
	defined $orig or die "E: \`$branch' does not exist\n";

	chomp (my $base = `git rev-parse --verify --quiet "$orig:$topath"`);
	length $base or die "E: \`$branch:$topath' does not exist\n";
	chomp (my $type = `git cat-file -t "$base"`);
	$type eq 'tree' or die "E: \`$branch:$topath' is a $type, not a tree\n";

	my $ok = 1;
	if (@path) {
		foreach (@path) {
			touch_file($_, $base) or $ok = 0;
		}
	} else {
		local $/ = "\0" if $NULmode;
		while (<STDIN>) {
			chomp;
			unquote() if /^"/ && !$NULmode;
			touch_file($_, $base) or $ok = 0;
		}
	}

	write_maplog_entry("export.log", "$myid:$urid", $base);

	if (my $err = system qw(git annex merge)) {
		die "exec git annex merge: $!\n" if $err == -1;
		die "git annex merge died of signal @{[$err & 127]}\n" if $err & 127;
		die "git annex merge exited with code @{[$err >> 8]}\n" if $err >> 8;
	}

	exit ($ok ? 0 : 1);
}

sub import_file
{
	my ($fb, $fn, $key, $link, $oid);

	($fb) = @_;
	if (File::Spec->file_name_is_absolute($fb)) {
		warn "import_file: \`$fb': absolute path\n";
		return 0;
	}

	$fn = File::Spec->join($root, $fb);
	#
	# One atomic stat(), reused below for the content-identifier log
	# (inode/size/mtime) -- also avoids a TOCTOU race between separate
	# existence/type/inode/size/mtime lookups on the same file.
	#
	my @st = Time::HiRes::stat($fn);
	unless (@st) {
		warn "import_file: \`$fb': does not exist\n";
		return 0;
	}
	unless (-f _) {
		warn "import_file: \`$fb': not a file\n";
		return 0;
	}
	unless (access($fn, R_OK)) {
		warn "import_file: \`$fb': file not readable\n";
		return 0;
	}

	my $path = sane_unix_path($fb);
	unless (defined $path) {
		warn "import_file: \`$fb': not representable as a sane Unix path\n";
	}

	{
		$key = file_hash($fn);
		unless (length $key) {
			# file_hash() already warned about the specific failure
			# (e.g. an I/O error reading a flaky mount).  With --ask,
			# give a human at the other end of that tty a chance to
			# fix the underlying problem (remount, etc.) and retry
			# before giving up on this file -- otherwise (or if they
			# decline) treat it the same as the does-not-exist/
			# not-readable checks above and skip this file, rather
			# than pressing on with an empty key that'll corrupt the
			# setpresentkey batch stream downstream.
			if ($ask && ask_yaNA(<<TRYAGAIN))
File \`$fb' is OFFLINE.
Would you like to redo?
TRYAGAIN
			{
				redo;
			}
			else {
				return 0;
			}
		}
	}
	print "$key\t$path\n";

	{
		my @link;
		#
		# The symlink resolves relative to ITS OWN parent directory,
		# i.e. dirname("$topath/$path") -- NOT $topath plus one more
		# level for $key, which is what this used to compute.  $key
		# is always exactly one path component (no slashes), so using
		# it here as a stand-in for $path's own trailing filename
		# happened to only be off by one for a flat import (no
		# subdirectories in $path) -- and was flat-out wrong for a
		# nested one, since it ignored $path's own nesting entirely.
		# pplen("$topath/$path") counts $path's trailing filename
		# too, so subtract 1 for that to get the parent directory's
		# depth -- correct for both flat and nested $path.
		#
		push @link, ('..') x (pplen("$topath/$path") - 1);
		push @link, split '/', '.git/annex/objects';
		push @link, hashdirmixed($key), $key, $key;
		$link = join '/', @link;
	}

	$oid = write_key($link);
	setpresentkey($key) unless $nono;
	unless ($nono) {
		my ($inode, $size, $sec, $ps) = precise_stat($fn);
		unless (defined $ps) {
			#
			# No precise (BSD/Darwin Inline::C) stat available or it
			# failed for this file -- fall back to the already-in-hand
			# Time::HiRes::stat() data from above.  Warn once so this
			# can't silently become "the normal path".
			#
			unless ($warned_imprecise_stat) {
				warn "warning: no precise sub-second stat() available " .
					"on this platform (\$^O=$^O) -- content-identifier " .
					"mtimes will use Time::HiRes's imprecise double, " .
					"which may not exactly match what a later fsck " .
					"recomputes on nanosecond-resolution filesystems\n";
				$warned_imprecise_stat = 1;
			}
			($inode, $size) = @st[1, 7];
			($sec, $ps) = mtime_to_sec_ps($st[9]);
		}
		write_maplog_entry(
			cid_log_path($key), $urid,
			format_inode_cache($inode, $size, $sec, $ps),
		);
	}
	set_by_path(\%tree, $path, OS_IFLNK, 'blob', $oid);

	1;
}

#
# Based on: https://gist.github.com/giomasce/a7802bda1417521c5b30
# See also: http://git-annex.branchable.com/internals/hashing/
#

my @alphabet = split //, "0123456789zqjxkmvwgpfZQJXKMVWGPF";

sub hashdirmixed
{
	my ($key) = @_;
	my ($digest, $word, @digits);

	$digest = Digest::MD5->new->add($key)->digest;
	#
	# base-32 digits, except they are skipped six bits...
	#
	# OCTET 0 ------] OCTET 1 ------] OCTET 2 ------] OCTET 3 ------]
	# 0 1 2 3 4 5 6 7 0 1 2 3 4 5 6 7 0 1 2 3 4 5 6 7 0 1 2 3 4 5 6 7
	# <------->                                                        %(1)s
	#             <--+---->                                            %(0)s
	#                         <------+>                                %(3)s
	#                                     <------->                    %(2)s
	#
	# note how bits 05, 13, 21, 27 (decimal 5, 11, 17, 23) are discarded.
	#
	# using little-endian is kind of smart, tbh...
	#
	#
	# "<I" is little-endian 32-bit unsigned; also don't need to slice,
	# as unpack here won't scream at us with trailing data. (yay perl!)
	# 
	($word) = unpack "V", $digest;
	@digits = map { $alphabet[$word >> (6 * $_) & 31] } 0..3;
	# Different from the source, we're leaving to join '/' for the slashes.
	"$digits[1]$digits[0]", "$digits[3]$digits[2]";
}

my %unesc = (
	"\\a" => "\a",
	"\\b" => "\b",
	"\\t" => "\t",
	"\\n" => "\n",
	"\\f" => "\f",
	"\\r" => "\r",
	"\\e" => "\e",
);

sub unquote
{
	s/^"//;
	s/"$//;
	s/\\(["\\abtnrfe]|[0-7]{1,3})/
		my $grp = $1;
		if ($unesc{$&}) {
			$unesc{$&};
		} elsif ($grp =~ m{^[0-7]}) {
			chr (oct $grp);
		} else {
			$grp;
		}
	/eg;
}

my $ok = 1;

if (@path) {
	foreach (@path) {
		import_file($_) or $ok = 0;
	}
} else {
	local $/ = "\0" if $NULmode;
	while (<STDIN>) {
		chomp;
		unquote if /^"/ && !$NULmode;
		import_file($_) or $ok = 0;
	}
}

# Done with this phase.
# N.B. need SIG_DFL because we want zombies.
# SIG_IGN would result in a deadlock as we
# wait for a (non-zombie, completely discarded)
# child process.
#
$SIG{CHLD} = "DEFAULT";

close $hi or warn "close annex-hash-object STDOUT: $!\n";
close $ho or warn "close annex-hash-object STDIN: $!\n";
close $wi or warn "close hash-object --stdin-paths STDOUT: $!\n";
close $wo or warn "close hash-object --stdin-paths STDIN: $!\n";
unless ($nono) {
	close $si or warn "close setpresentkey STDOUT: $!\n";
	close $so or warn "close setpresentkey STDIN: $!\n";
}
reap 0;
undef $tmp;

exit if $nono;

adopt my $md = open2 my ($mi, $mo), qw(git mktree --batch -z);
select(( select($mo), $| = 1 )[0]);

$SIG{CHLD} = sub {
	my $bad;
	while ((my $child = reap) > 0) {
		my $proc = $child == $md ? "git mktree" : next;
		my $code = $? & 127 ? "signal @{[$? & 127]}" : "code @{[$? >> 8]}";
		print STDERR "[$proc exited with $code]\n";
		$bad = 1;
	}
	if ($bad) {
		$SIG{CHLD} = "IGNORE";
		# mktree is fatal too.
		exit 255;
	}
};

#
# Normally git does this thing that collapses empty trees.
# Today i will be a good player and help with the same!
#
sub useful {
	foreach my $tv (values %{$_[0]}) {
		if (ref($tv) eq 'HASH') {
			return 1 if useful($tv);
		} else {
			return 1 if defined $tv;
		}
	}
	0;  # useless
}

sub hash_tree
{
	local ($., $/);
	my ($tree, @line, $toid);

	($tree) = @_;
	while (my ($tk, $tv) = each %$tree) {
		my ($mode, $type, $oid);
		if (ref($tv) eq 'ARRAY') {
			($mode, $type, $oid) = @$tv;
			push @line, "$mode $type $oid\t$tk";
		} elsif (ref($tv) eq 'HASH' and useful($tv)) {
			$mode = OS_IFDIR;
			$type = 'tree';
			$oid = hash_tree($tv);
			push @line, "$mode $type $oid\t$tk";
		}
		# undef entries ignored
	}

	$/ = "\0";
	print $mo map { "$_$/" } @line and print $mo $/
		or die "write mktree: $!\n";

	$/ = "\n";
	$toid = <$mi>;
	defined $toid or die "read mktree: @{[eof($mi) ? 'EOF' : qq($!)]}\n";
	chomp $toid;

	$toid;
}

# set entry in a tree (the entry is not necessarily a blob).
sub set_tree
{
	my ($tish, @edit, %edit) = @_;

	while (@edit >= 2) {
		my ($path, $info) = splice(@edit, 0, 2);
		my @info = $info ? @$info : ();
		set_by_path(\%edit, $path, @info);
	}

	set_tree_by_path($tish, \%edit);
}

sub set_tree_by_path
{
	local ($?, $!, $., $/);
	my ($tish, $edit) = @_;
	my (@line, $toid);

	open my $ls, '-|', qw(git ls-tree --full-tree -z), $tish
		or die "exec ls-tree --full-tree -z $tish: $!\n";

	# Round-trip other tree entries

	my %oldie;

	$/ = "\0";
	while (<$ls>) {
		chomp;
		my ($info, $name) = split /\t/, $_, 2;
		unless (exists $edit->{$name}) {
			push @line, "$info\t$name";
		} else {
			my ($mode, $type, $oid) = split " ", $info, 3;
			$oldie{$name} = {
				mode => $mode,
				type => $type,
				oid => $oid,
			};
		}
	}

	unless ($! = 0, close $ls) {
		my $why = $! ? "due to error: $!"
			: $? & 127 ? "with signal @{[$? & 127]}"
			: "with code @{[$? >> 8]}";
		die "ls-tree --full-tree -z exited $why\n";
	}

	while (my ($tk, $tv) = each %$edit) {
		my ($mode, $type, $oid);
		if (ref($tv) eq 'ARRAY') {
			($mode, $type, $oid) = @$tv;
		} elsif (ref($tv) eq 'HASH' and useful($tv)) {
			my $old = exists $oldie{$tk}
				&& $oldie{$tk}->{type} eq 'tree'
				&& OS_ISDIR($oldie{$tk}->{mode})
				? $oldie{$tk}->{oid} : EMPTY;
			$mode = OS_IFDIR;
			$type = 'tree';
			$oid = set_tree_by_path($old, $tv);
		} else {
			next;
		}
		push @line, "$mode $type $oid\t$tk";
	}

	# Same stuff
	print $mo map { "$_$/" } @line and print $mo $/
		or die "write mktree: $!\n";

	$/ = "\012";
	$toid = <$mi>;
	defined $toid or die "read mktree: @{[eof($mi) ? 'EOF' : qq($!)]}\n";
	chomp $toid;

	$toid;
}

sub commit
{
	my ($branch, $oldoid, $mesg, $tree) = @_;

	open my $ct, '-|', qw(git commit-tree),
		-p => $oldoid,
		-m => $mesg, $tree
			or die "exec git commit-tree: $!\n";
	my $newoid = <$ct>;
	close $ct;
	defined $newoid or die "git commit-tree failed\n";
	chomp $newoid;

	system qw(git update-ref), $branch, $newoid, $oldoid
		and exit ($? >> 8 || $! || 255);
	$newoid;
}

my $etree = hash_tree \%tree;
my $witness = time;
my $myannex = commit (
	"refs/remotes/$remote/git-annex",
	$annex,
	"graft\n", set_tree (
		$annex,
		"export.tree" => [ OS_IFDIR, 'tree', $etree ],
	)
);
$myannex = commit (
	"refs/remotes/$remote/git-annex",
	$myannex,
	"un-graft\n", set_tree (
		$myannex,
		"export.tree" => undef,
	)
);

if (system qw(git update-ref), 'refs/heads/git-annex', $myannex, $annex) {
	warn (
		"warning: Failed to update refs/heads/git-annex ",
		"(possible race condition?)\n"
	);
} else {
	$annex = $myannex;
}

#
# export.log's field is "$myid:$urid" (the pair of local + remote
# UUID), value is the bare export tree oid -- both exactly as before;
# this is now just a call into the shared MapLog journal machinery
# (see write_maplog_entry() and friends, defined earlier), which
# locks/unlocks only around this one read-modify-write instead of
# holding $jour_lock for the whole script run.
#
my $ouid = "$myid:$urid";
write_maplog_entry("export.log", $ouid, $etree, $witness);

if (my $err = system qw(git annex merge)) {
	die "exec git annex merge: $!\n" if $err == -1;
	die "git annex merge died of signal" if & 127;
}

if (length $branch) {
	commit (
		"refs/remotes/$remote/$branch",
		$orig,
		"Import tree $urid into \`$topath'\n", set_tree (
			$orig,
			$topath => [ OS_IFDIR, 'tree', $etree ],
		)
	);
}

$SIG{CHLD} = "DEFAULT";
close $mi or warn "close mktree STDOUT: $!\n";
close $mo or warn "close mktree STDIN: $!\n";
