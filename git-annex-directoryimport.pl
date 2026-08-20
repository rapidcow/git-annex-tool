#!/usr/bin/env perl

use strict;
use warnings;

use Data::Dumper; # DEBUG :P

use Digest::MD5;  # hashdirmixed
use File::Basename;
use File::Temp qw(tempdir);
use File::Spec;
use Getopt::Long;
use List::Util qw(any);
use IPC::Open2;
use POSIX qw(:sys_wait_h);  # WNOHANG

# Octal stat (OS) constants
use constant OS_IFLNK => '120000';
use constant OS_IFDIR => '040000';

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

my $uuid = `git config remote.$remote.annex-uuid`;
defined $uuid and length $uuid or die "bad remote \`$remote': missing annex-uuid\n";
chomp $uuid;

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
my $base;
if (length $branch) {
	my $head = `git rev-parse refs/heads/$branch`;
	defined $head or exit ($? || $! || 255);
	chomp $head;
	system "git update-ref refs/remotes/$remote/$branch $head"
		and exit ($? || $! || 255);
	$base = `git rev-parse $head^{tree}`;
	defined $base or exit ($? || $! || 255);
	chomp $base;
} else {
	$base = `git hash-object -t tree --stdin </dev/null`;
	chomp $base;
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
{
	my $head = `git rev-parse refs/heads/git-annex`;
	defined $head or exit ($? || $! || 255);
	chomp $head;
	system "git update-ref refs/remotes/$remote/git-annex $head"
		and exit ($? || $! || 255);
}

my @hash_ob_argv;
push @hash_ob_argv, '--backend' => $backend  if defined $backend;
push @hash_ob_argv, '--filter'  => $sniffr   if defined $sniffr;
push @hash_ob_argv, '--mimedb'  => $mimedb   if defined $mimedb;
push @hash_ob_argv, '--rekey'                if defined $rekey;

my $tmp = tempdir( CLEANUP => 1 );
my $hd = open2 my $hi, my $ho, 'git', -C => $root,
	'annex-hash-object', qw(-u --batch -z), @hash_ob_argv;
my $wd = open2 my $wi, my $wo, qw(git hash-object --stdin-paths --no-filters), ('-w') x !$nono;
my $sd = open2 my $si, my $so, qw(git annex setpresentkey --batch) unless $nono;

$SIG{CHLD} = sub {
	while ((my $child = waitpid(-1, WNOHANG)) > 0) {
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
	print $so "$key $uuid 1$/";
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

sub get_path
{
	my ($mode, $path, $blob) = @_;
	my @path = split '/', $path;
	my $tree = \%tree;

	foreach my $name (@path[0 .. $#path-1]) {
		return unless exists $tree->{$name};
		return unless ref($tree->{$name}) eq 'HASH';
		$tree = $tree->{$name};
	}
	$tree->{$path[$#path]};
}

sub set_path
{
	my ($mode, $path, $blob) = @_;
	my @path = split '/', $path;
	my $tree = \%tree;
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
	} $tree->{$path[$#path]} = [ $mode, $blob ];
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
		push @link, ('..') x ( pplen("$topath/") + pplen($key) );
		push @link, split '/', '.git/annex/objects';
		push @link, hashdirmixed($key), $key;
		$link = join '/', @link;
	}

	$oid = write_key($link);
	setpresentkey($key) unless $nono;
	set_path(OS_IFLNK, $path, $oid);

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

print STDERR Dumper \%tree;

# We are done, so children are expected to die
$SIG{CHLD} = "IGNORE";

close $hi if $hi; close $ho if $ho; waitpid $hd, 0 if $hd;
close $wi if $wi; close $wo if $wo; waitpid $wd, 0 if $wd;
close $si if $si; close $so if $so; waitpid $sd, 0 if $sd;
undef $tmp;
