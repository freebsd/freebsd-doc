#!/usr/local/bin/perl -T
#
# SPDX-License-Identifier: BSD-2-Clause
# Copyright (c) 2009-2026 Wolfram Schneider <wosch@FreeBSD.ORG>
#
# ports-autocomplete.cgi - autocomplete/suggestion service for FreeBSD ports
#
# For the OpenSearch protocol, please read https://en.wikipedia.org/wiki/OpenSearch
#
# expected run time on a modern CPU: ca. 16ms (10ms for perl, 6ms for GNU grep)

use lib qw(. ../../lib);
use MyCgiSimple;
use JSON;

use strict;
use warnings;

$ENV{PATH}   = "/usr/local/bin:/bin:/usr/bin";
$ENV{'LANG'} = 'C';
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};

my $debug = 0;
binmode( \*STDIN,  ":bytes" );
binmode( \*STDOUT, ":bytes" );
binmode( \*STDERR, ":bytes" );

sub suggestion {
    my %args = @_;

    my $database = $args{'database'};
    my $icase    = $args{'icase'};
    my $query    = $args{'query'};
    my $limit    = $args{'limit'};

    if ( !-e $database ) {
        warn "$!: $database\n";
        return;
    }

    # GNU grep, ripgrep, agrep, BSD grep etc.
    my @command = ('grep');

    # read more lines than needed, so prefix matches can be sorted first
    my $limit_factor = 8;

    push @command, ( '-m', $limit * $limit_factor );
    push @command, '-i' if $icase == 1;

    # fixed string search, not a regular expression
    push @command, '-F';
    push @command, ( '--', $query, $database );

    warn join( " ", @command ), "\n" if $debug >= 2;
    open( my $in, '-|', @command ) or do {
        warn "@command: $!\n";
        return;
    };
    binmode( $in, ":bytes" );

    my @data = ();
    while (<$in>) {
        chomp;
        s,["],,g;
        push @data, $_;
    }

    close $in;

    # a sorted list, but prefix matches first
    # e.g. 'vim' is before 'gvim' if you searched for 'vi'
    my $lc_query   = $icase ? lc($query) : $query;
    my @prefix     = grep { index( $icase ? lc($_) : $_, $lc_query ) == 0 } @data;
    my @non_prefix = grep { index( $icase ? lc($_) : $_, $lc_query ) != 0 } @data;

    # prefix first & real limit
    @data = ( @prefix, @non_prefix );
    @data = splice( @data, 0, $limit );

    # XXX: workaround for Firefox which ignores entries with "::" or "." inside a string
    # Note: we have to undo this in ports.cgi
    # Do this after the prefix sort, which compares with the original query
    foreach (@data) {
        s/::/: :/g;
        s/\./ \./g;
    }

    warn "data: ", join( " ", @data ), "\n" if $debug >= 2;
    return @data;
}

# JSON encoder for byte strings: input is UTF-8, pass the bytes through
my $json = JSON->new->utf8(0);

# create devbridge autocomplete response JSON object
sub devbridge_autocomplete {
    my $query      = shift;
    my $suggestion = shift;

    my @suggestion = @$suggestion;

    print $json->encode( { query => $query, suggestions => \@suggestion } ),
      "\n";

    warn "query '$query', suggestions: ", join( ", ", @suggestion ), "\n"
      if $debug >= 1;
}

# create opensearch autocomplete response JSON object
sub opensearch_autocomplete {
    my $query      = shift;
    my $suggestion = shift;

    my @suggestion = @$suggestion;

    print $json->encode( [ $query, \@suggestion ] ), "\n";

    warn "query '$query', suggestions: ", join( ", ", @suggestion ), "\n"
      if $debug >= 1;
}

sub check_query {
    my $query = shift;

    # XXX: Firefox opensearch autocomplete workarounds
    # remove space before a dot
    $query =~ s/ \././g;

    # remove space between double colon
    $query =~ s/: :/::/g;

    return $query;
}

######################################################################
# param alias: query, q:   search query
#              stype, s:   name or name + description
#              icase, i:   case-insensitive (1) or case-sensitive (0)
#              debug, d:   debug level (command line only)

my $max_suggestions      = 24;
my $database_name        = '/usr/local/www/ports/etc/autocomplete/autocomplete-name.txt';
my $database_description = '/usr/local/www/ports/etc/autocomplete/autocomplete-description.txt';

my $q = MyCgiSimple->new;

my $query = $q->param('query') // $q->param('q') // "";
my $stype = $q->param('stype') // $q->param('s') // "";

# no debug output for web requests
my $d =
  defined $ENV{'REQUEST_METHOD'}
  ? $debug
  : $q->param('debug') // $q->param('d') // $debug;

# we always use case-insensitive search for autocomplete
my $icase = $q->param('icase') // $q->param('i') // 1;

$query = ( $query =~ /^(.{1,64})$/  ? $1 : "" );
$stype = ( $stype =~ /^([a-z\-]+)$/ ? $1 : "" );
$icase = ( $icase =~ /^([01])$/     ? $1 : 0 );
$debug = ( $d     =~ /^([0-3])$/    ? $1 : $debug );

my $database =
    $stype eq 'name'
  ? $database_name
  : $database_description;

my $expire = $debug >= 2 ? '+1s' : '+1h';
print $q->header(
    -type    => 'application/x-suggestions+json',
    -charset => 'utf-8',
    -expires => $expire,
);

my $query_original = $query;
$query = &check_query($query);

my @suggestion = ();
if ( length($query) >= 2 ) {
    @suggestion = &suggestion(
        'database' => $database,
        'limit'    => $max_suggestions,
        'query'    => $query,
        'icase'    => $icase,
    );
}

# ns=devbridge, for jQuery devbridge plugin
# &devbridge_autocomplete( $query, \@suggestion );

# ns=opensearch (Firefox etc.)
&opensearch_autocomplete( $query_original, \@suggestion );

#EOF
