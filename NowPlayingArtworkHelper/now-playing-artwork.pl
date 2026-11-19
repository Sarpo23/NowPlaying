#!/usr/bin/perl
# Loads NowPlaying's artwork helper library into perl and runs it once. perl is a platform
# binary, so the system's Now Playing service answers it (macOS 15.4+ no longer answers apps).
use strict;
use warnings;
use DynaLoader;
$| = 1;
my ($library) = @ARGV;
die "usage: now-playing-artwork.pl <library>\n" unless defined $library && -f $library;
my $handle = DynaLoader::dl_load_file($library, 0) or die "cannot load: " . DynaLoader::dl_error() . "\n";
my $symbol = DynaLoader::dl_find_symbol($handle, "nowplaying_artwork_get") or die "missing entry point\n";
DynaLoader::dl_install_xsub("main::nowplaying_artwork_get", $symbol);
nowplaying_artwork_get();
