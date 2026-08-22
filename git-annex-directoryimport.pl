#!/usr/bin/env perl

use strict;
use warnings;

use Data::Dumper; # DEBUG :P

use Digest::MD5;  # hashdirmixed
use Fcntl qw(:flock);  # LOCK_EX
use File::Basename;
use File::Temp qw(tempdir);
use File::Spec;
use Getopt::Long;
use List::Util qw(any all);
use IPC::Open2;
use POSIX qw(:sys_wait_h);  # WNOHANG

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
	. "[--batch [-z]] [--nono] <hash-object args...> "
	. "remote [branch:]path\n"
);
my $status = 0;

GetOptions(
	'h|help' => \my $dohelp,
	'batch' => \my $stdin, '0|z' => \my $NULmode,
	'nono|n' => \my $nono,
	'b|backend=s' => \my $backend, 'rekey' => \my $rekey,
	'f|filter=s' => \my $sniffr,
	'm|mimedb=s' => \my $mimedb,
) or die $usage;

if ($dohelp) {
	print $usage;
	exit $status;
}

@ARGV >= 2 or die $usage;
my ($remote, $target, @path) = @ARGV;

($stdin or @path) or die "missing --batch and import paths\n";
($stdin xor @path) or die "--batch mode and import paths are mutually exclusive\n";

my $GIT_DIR = `git rev-parse --git-dir`;
defined $GIT_DIR or die "cannot haz GIT_DIR (Not in a git repository?)\n";
chomp $GIT_DIR;
my $JOUR_LOCK = File::Spec->catfile($GIT_DIR, "annex", "journal.lck");
my $JOUR_ROOT = File::Spec->catfile($GIT_DIR, "annex", "journal");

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
	system "git update-ref refs/remotes/$remote/$branch $orig"
		and exit ($? || $! || 255);
	$base = `git rev-parse --verify $orig^{tree}`;
	defined $base or exit ($? >> 8 || $! || 255);
	chomp $base;
} else {
	$base = EMPTY;
}

my %tree;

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
adopt my $hd = open2 my ($hi, $ho), 'git', -C => $root,
	'annex-hash-object', qw(-u --batch -z), @hash_ob_argv;
adopt my $wd = open2 my ($wi, $wo), qw(git
	hash-object --stdin-paths --no-filters),
	('-w') x !$nono;
# Keep location logs in a jar(journal)
adopt my $sd = open2 my ($si, $so), qw(git
	-c annex.alwayscommit=false
	annex setpresentkey --batch) unless $nono;

$SIG{CHLD} = sub {
	while ((my $child = reap) > 0) {
		my $proc = $child == $hd ? "git-annex-hash-object"
			: $child == $wd ? "git hash-object"
			: $child == $sd ? "git annex setpresentkey"
			: "process $child";
		my $code = $? & 127 ? "signal @{[$? & 127]}" : "code @{[$? >> 8]}";
		print STDERR "[$proc exited with $code]\n";
	}
	# Delete ourselves.
	$SIG{CHLD} = "IGNORE";
	# Can't really continue without any of these children.
	exit 255;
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

sub import_file
{
	my ($fb, $fn, $key, $link, $oid);

	($fb) = @_;
	if (File::Spec->file_name_is_absolute($fb)) {
		warn "import_file: \`$fb': absolute path\n";
		return 0;
	}

	$fn = File::Spec->join($root, $fb);
	unless (-e $fn) {
		warn "import_file: \`$fb': does not exist\n";
		return 0;
	}
	unless (-f _) {
		warn "import_file: \`$fb': not a file\n";
		return 0;
	}
	unless (-r _) {
		warn "import_file: \`$fb': file not readable\n";
		return 0;
	}

	my $path = sane_unix_path($fb);
	unless (defined $path) {
		warn "import_file: \`$fb': not representable as a sane Unix path\n";
	}

	$key = file_hash($fb);
	print "$key\t$path\n";

	{
		my @link;
		push @link, ('..') x pplen("$topath/$key");
		push @link, split '/', '.git/annex/objects';
		push @link, hashdirmixed($key), $key, $key;
		$link = join '/', @link;
	}

	$oid = write_key($link);
	setpresentkey($key) unless $nono;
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

	open my $ls, '-|', qw(git ls-tree -z), $tish
		or die "exec ls-tree -z $tish: $!\n";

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
		die "ls-tree -z exited $why\n";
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
	"undo graft\n", set_tree (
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

sub read_jour {
	# MapLog format:
	# clock <> sp <> field <> sp <> value <> nl

	my %jour;

	# Copy only!  We want to round-trip.
	chomp (my @lines = @_);

	foreach (@lines) {
		my ($clock, $field, $value) = split ' ', $_, 3;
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

open my $lock, '>>', $JOUR_LOCK or die "open $JOUR_LOCK: $!\n";
flock $lock, LOCK_EX or die "flock LOCK_EX: $!\n";
my $jour_elog = File::Spec->catfile($JOUR_ROOT, "export.log");

my (@jour, %jour);  # JoJo

if (-f $jour_elog) {
	open my $jour_elog, '<', $jour_elog or die "journal open export.log: $!\n";
	@jour = <$jour_elog>;
	close $jour_elog;
} else {
	@jour = `git cat-file blob refs/heads/git-annex:export.log 2>/dev/null`;
}
%jour = read_jour(@jour);

my $ouid = "$myid:$urid";
unless (!( exists $jour{$ouid} ) or $witness > $jour{$ouid}->{clock}) {
	#
	# Lie about our clock, shhhhhh...
	# (Git annex calls this thing "vector clock"; i have
	# no idea what that is... perhaps vector = monotonic?)
	#
	$witness = $jour{$ouid}->{clock} + 1;
}

open my $elog, '>', $jour_elog
	or die "journal open export.log: $!\n";
print $elog @jour, "${witness}s $ouid $etree\n" and close $elog
	or die "journal close export.log: $!\n";

flock $lock, LOCK_UN;
close $lock;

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
