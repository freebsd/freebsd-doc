#!/usr/local/bin/perl
#
# People of FreeBSD - Developer Home Pages Index Generator
#
# Usage:
# generate-index.pl > index.html.new && mv index.html.new index.html
#
use strict;
use warnings;
use utf8;

use Encode qw(encode);
use FindBin qw($RealBin);
use POSIX qw(strftime);

my $homepagedir = 'public_html';
my $noindex = '.noindex';
my %pages;	# login => display name

sub fail {
	print STDERR "$_[0]\n";
	exit 1;
}

sub esc {
	my $s = shift;
	$s =~ s/&/&amp;/g;
	$s =~ s/</&lt;/g;
	$s =~ s/>/&gt;/g;
	$s =~ s/"/&quot;/g;
	return $s;
}

# Requires a non-empty, readable index.html, or executable index.cgi.
sub has_homepage {
	my $p = shift;
	return 0 if -e "$p/$noindex";
	return 1 if -f "$p/index.html" && -r _ && -s _;
	return 1 if -f "$p/index.cgi" && -r _ && -x _ && -s _;
	return 0;
}

while (my ($login, undef, $uid, undef, undef, undef, $gcos, $home,
    $shell) = getpwent()) {
	next if $uid < 500;
	next if $login eq 'nobody';
	next if $login =~ /^U/;
	next if $shell =~ m%/(pppd|sliplogin|nologin|nonexistent)$%;
	next unless has_homepage("$home/$homepagedir");

	$gcos =~ s/,.*//;
	utf8::decode($gcos);
	$pages{$login} = $gcos;
}
endpwent();

# An empty list means something is wrong (e.g. NIS/LDAP down);
# fail rather than publish an empty page.
fail("$0: no home pages found") unless %pages;

my $generated = strftime('%Y-%m-%dT%H:%M:%SZ', gmtime);

my $items = '';
my $sec = '';
foreach my $login (sort keys %pages) {
	# Start a new section at each first letter of the login.
	my $s = uc(substr($login, 0, 1));
	$s = '#' unless $s =~ /[A-Z]/;
	if ($s ne $sec) {
		$items .= "</ul>\n" if $sec;
		$items .= qq{<h2 id="$s">$s</h2>\n<ul>\n};
		$sec = $s;
	}
	my $l = esc($login);
	$items .= qq{<li><a href="https://people.freebsd.org/~$l/">$l</a> - }
	    . esc($pages{$login}) . "</li>\n";
}
$items .= "</ul>\n";

# The page itself lives in a template next to this script;
# only the list and the generation time are filled in here.
my $template = "$RealBin/index.html.in";
open(my $tfh, '<:encoding(UTF-8)', $template) or fail("$template: $!");
my $page = do { local $/; <$tfh> };
close($tfh);
$page =~ s/%%ITEMS%%/$items/ or fail("$template: no %%ITEMS%% marker");
$page =~ s/%%DATE%%/$generated/g;

# Encode ourselves rather than using an :encoding layer, which can
# swallow write errors. Fail loudly (e.g. full disk) so "&& mv" in
# cron does not install a truncated page.
print encode('UTF-8', $page) or fail("$0: write failed: $!");
close(STDOUT) or fail("$0: write failed: $!");
