#!/usr/bin/env perl

use strict;
use warnings;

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

($stdin or @ARGV) or die "missing --batch or argv\n";
($stdin xor @ARGV) or die "--batch mode and argv are mutually exclusive\n";
