#!/usr/bin/env perl

use strict;
use warnings;

# SHA256E must be available, being the default backend
use Digest::SHA;

use File::Basename;
use Getopt::Long;
use IPC::Open2;

my $prog = basename($0);
my $usage = "$prog [-b backend | --rekey] [--batch [-z]] file ...\n";

GetOptions(
	'b=s' => \my $backend,
	'rekey' => \my $rekey,
	'batch' => \my $stdin,
	'z' => \my $NULmode,
) or die $usage;

my @files = @ARGV;
($stdin or @files) or die "missing --batch or argv\n";
($stdin xor @files) or die "--batch mode and argv are mutually exclusive\n";

(not $NULmode) or ($stdin) or die "-z is meaningless without --batch\n";

sub size_hash
{
	my ($cls, $file) = @_;
	open my $fh, '<', $file or die "size_hash: open $file: $!\n";
	binmode($fh);

	my $size = 0;
	my $dgst = $cls->new();

	local $/ = \8192;
	while (my $cnk = <$fh>) {
		last unless my $len = length($cnk);
		$dgst->add($cnk);
		$size += $len;
	}
	eof($fh) and close $fh or die "size_hash: read $file: $!\n";
	($dgst->hexdigest, $size);
}

my %backend = ();
$backend{'SHA256'} = sub {
	my ($size, $hash) = size_hash(Digest::SHA->new(256), $_[0]);
	"SHA256-s${size}--${hash}";
};
$backend{'SHA256E'} = sub {
	my ($size, $hash) = size_hash(Digest::SHA->new(256), $_[0]);
	my $tail = get_extension($_[0]);
	"SHA256E-s${size}--${hash}${tail}";
};
