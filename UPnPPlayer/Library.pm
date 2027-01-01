package Plugins::UPnPPlayer::Library;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Reads LMS's music library for the media server: folders, albums, artists, genres, composers, years and tracks.
# Only reads the database, never writes to it; lists are kept in memory until the library changes.

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);

use Slim::Music::Info;
use Slim::Schema;
use Slim::Utils::Misc;
use Slim::Utils::OSDetect;
use Slim::Utils::Text;

use constant FOLDERS_KEPT => 256;
use constant IDS_PER_QUERY => 500;

# music files on this computer (tracks inside a cue sheet have no file of their own)
my $AUDIO = q{+t.audio = 1 AND t.url LIKE 'file://%' AND t.url NOT LIKE '%#%'}
	. q{ AND t.content_type NOT IN ('cpl', 'src', 'ssp', 'dir')};

# contributor roles: 1 artist, 2 composer, 5 album artist, 6 track artist
my $HAS = 'SELECT 1 FROM contributor_track x WHERE x.track = ct.track AND x.role';
my %ROLE = (
	R => "(ct.role IN (1, 6) OR (ct.role = 5 AND NOT EXISTS ($HAS IN (1, 6))))",
	P => "(ct.role = 5 OR (ct.role IN (1, 6) AND NOT EXISTS ($HAS = 5)))",
	C => 'ct.role = 2',
);

my $COLUMNS = 't.id, t.urlmd5, t.url, t.title, t.tracknum, t.year, t.secs, t.filesize, t.bitrate, '
	. 't.samplerate, t.samplesize, t.channels, t.content_type, t.coverid, t.album, a.title AS albumtitle';

my $ORDER = 'COALESCE(NULLIF(t.disc, 0), 1), t.tracknum, t.url';

my %CACHE;
my %FOLDER;
my %NAME;

# drops the lists kept in memory
sub forget { %CACHE = (); %FOLDER = (); %NAME = () }

# runs a query, returns its rows
sub _rows {
	my ($sql, @bind) = @_;
	my $sth = Slim::Schema->dbh->prepare($sql);
	$sth->execute(@bind);
	return $sth->fetchall_arrayref({});
}

# text from the database as characters
sub _text {
	my $s = shift;
	return '' unless defined $s;
	utf8::decode($s);
	return $s;
}

# LMS's own sort order for names
sub _collate { return Slim::Utils::OSDetect->getOS()->sqlHelperClass()->collate() }

# a value that changes when the library does
sub signature {
	my $r = _rows('SELECT COUNT(*) AS n, MAX(id) AS i, MAX(updated_time) AS u, MAX(timestamp) AS m FROM tracks WHERE audio = 1')->[0];
	return join '/', map { $_ // 0 } @$r{qw(n i u m)};
}

# short id made from text; the same after a rescan
sub _key {
	my ($taken, $bytes) = @_;
	my $key = substr(md5_hex($bytes), 0, 16);
	$key = substr(md5_hex($key), 0, 16) while $taken->{$key};
	return $key;
}

# all albums in LMS's order, and by id and key
sub _albums {
	return $CACHE{albums} ||= do {
		my $c = _collate();
		my $rows = _rows('SELECT a.id, a.title, a.year, a.artwork, c.name AS artist, COUNT(t.id) AS n, MIN(t.url) AS url'
			. ' FROM tracks t JOIN albums a ON a.id = t.album LEFT JOIN contributors c ON c.id = a.contributor'
			. " WHERE $AUDIO GROUP BY a.id ORDER BY a.titlesort $c, c.namesort $c, a.id");

		my (%id, %key);
		my ($pos, $first) = (0, 0);
		for my $a (@$rows) {
			(my $folder = delete $a->{url}) =~ s{[^/]*$}{};
			$a->{key}   = _key(\%key, join "\x1F", $a->{title} // '', $folder, $a->{artist} // '');
			$a->{pos}   = $pos++;
			$a->{first} = $first;
			$first += $a->{n};
			$a->{$_} = _text($a->{$_}) for qw(title artist);
			$id{ $a->{id} } = $key{ $a->{key} } = $a;
		}
		{ list => $rows, id => \%id, key => \%key, tracks => $first };
	};
}

# list of all albums
sub albums { return _albums()->{list} }
# album with this key
sub album { return _albums()->{key}{ $_[0] } }
# number of tracks in all albums
sub trackCount { return _albums()->{tracks} }

# all values of a view (R artists, P album artists, G genres, C composers, Y years) with their album counts
sub _values {
	my $kind = shift;
	return $CACHE{"v$kind"} ||= do {
		my ($from, $order) = $kind eq 'Y' ? (undef, undef)
			: $kind eq 'G' ? ('genres v JOIN genre_track gt ON gt.genre = v.id JOIN tracks t ON t.id = gt.track', 1)
			: ("contributors v JOIN contributor_track ct ON ct.contributor = v.id AND $ROLE{$kind} JOIN tracks t ON t.id = ct.track", 1);

		my $rows = $from
			? _rows("SELECT v.id, v.name, COUNT(DISTINCT t.album) AS n FROM $from WHERE $AUDIO GROUP BY v.id ORDER BY v.namesort " . _collate() . ', v.id')
			: _rows("SELECT t.year AS id, t.year AS name, COUNT(DISTINCT t.album) AS n FROM tracks t WHERE $AUDIO AND t.year > 0 GROUP BY t.year ORDER BY t.year DESC");

		my (%id, %key);
		for my $v (@$rows) {
			$v->{key}  = $kind eq 'Y' ? $v->{id} : _key(\%key, $v->{name} // '');
			$v->{name} = _text($v->{name});
			$id{ $v->{id} } = $key{ $v->{key} } = $v;
		}
		{ list => $rows, id => \%id, key => \%key };
	};
}

# list of a view's values
sub values { return _values($_[0])->{list} }
# value with this key
sub value { return _values($_[0])->{key}{ $_[1] } }

# condition for the tracks that have a value
sub _having {
	my ($kind, $value) = @_;
	return ('', ()) unless $kind;
	return (' AND t.year = ?', $value->{id}) if $kind eq 'Y';
	return (' AND EXISTS (SELECT 1 FROM genre_track gt WHERE gt.track = t.id AND gt.genre = ?)', $value->{id}) if $kind eq 'G';
	return (" AND EXISTS (SELECT 1 FROM contributor_track ct WHERE ct.track = t.id AND ct.contributor = ? AND $ROLE{$kind})", $value->{id});
}

# albums that have a value, each with its number of matching tracks
sub valueAlbums {
	my ($kind, $value) = @_;

	my $sql = $kind eq 'Y' ? "SELECT t.album, COUNT(*) AS n FROM tracks t WHERE $AUDIO AND t.year = ? GROUP BY t.album"
		: $kind eq 'G' ? "SELECT t.album, COUNT(*) AS n FROM genre_track gt JOIN tracks t ON t.id = gt.track WHERE gt.genre = ? AND $AUDIO GROUP BY t.album"
		: "SELECT t.album, COUNT(DISTINCT t.id) AS n FROM contributor_track ct JOIN tracks t ON t.id = ct.track WHERE ct.contributor = ? AND $ROLE{$kind} AND $AUDIO GROUP BY t.album";

	my $byId = _albums()->{id};
	return [ sort { $a->[0]{pos} <=> $b->[0]{pos} }
		map { my $al = $byId->{ $_->{album} // '' }; $al ? [ $al, $_->{n} ] : () } @{ _rows($sql, $value->{id}) } ];
}

# number of an album's tracks that have a value
sub albumCount {
	my ($album, $kind, $value) = @_;
	return $album->{n} unless $kind;
	my ($cond, @bind) = _having($kind, $value);
	return _rows("SELECT COUNT(*) AS n FROM tracks t WHERE t.album = ? AND $AUDIO$cond", $album->{id}, @bind)->[0]{n};
}

# part of an album's tracks, all or only those with a value
sub albumTracks {
	my ($album, $start, $count, $kind, $value) = @_;
	my ($cond, @bind) = _having($kind, $value);
	return _people(_rows("SELECT $COLUMNS FROM tracks t LEFT JOIN albums a ON a.id = t.album"
		. " WHERE t.album = ? AND $AUDIO$cond ORDER BY $ORDER LIMIT ? OFFSET ?", $album->{id}, @bind, $count, $start));
}

# part of all tracks, album by album; only the albums needed are read
sub allTracks {
	my ($start, $count) = @_;

	my @in = grep { $_->{first} + $_->{n} > $start && $_->{first} < $start + $count } @{ albums() };
	return [] unless @in;

	my $byId = _albums()->{id};
	my $rows = _rows("SELECT $COLUMNS FROM tracks t LEFT JOIN albums a ON a.id = t.album"
		. ' WHERE t.album IN (' . join(',', map { $_->{id} } @in) . ") AND $AUDIO ORDER BY $ORDER");
	my @sorted = sort { $byId->{ $a->{album} }{pos} <=> $byId->{ $b->{album} }{pos} } @$rows;

	return _people([ splice @sorted, $start - $in[0]{first}, $count ]);
}

# tracks by their link ids, in the order given
sub tracks {
	my @md5 = grep { /^[0-9a-f]{32}$/ } @_;
	return [] unless @md5;
	my %row;
	for my $in (_lists(map { "'$_'" } @md5)) {
		$row{ $_->{urlmd5} } = $_ for @{ _rows("SELECT $COLUMNS FROM tracks t LEFT JOIN albums a ON a.id = t.album"
			. " WHERE t.urlmd5 IN ($in) AND $AUDIO") };
	}
	return _people([ grep { $_ } map { $row{$_} } @md5 ]);
}

# file address and format of a track, by its link id
sub trackFile {
	my $r = _rows("SELECT t.url, t.content_type FROM tracks t WHERE t.urlmd5 = ? AND $AUDIO", $_[0])->[0] or return;
	return ($r->{url}, $r->{content_type});
}

# ids as comma lists of limited length, for queries
sub _lists {
	my @lists;
	push @lists, join ',', splice(@_, 0, IDS_PER_QUERY) while @_;
	return @lists;
}

# adds artists, album artists, composers and genres to tracks
sub _people {
	my $rows = shift;
	my %track = map { $_->{id} => $_ } @$rows;
	_addPeople(\%track, $_) for _lists(keys %track);
	for my $t (@$rows) { $t->{$_} = _text($t->{$_}) for qw(title albumtitle) }
	return $rows;
}

# the same for one list of ids: one query for the people, one for the genres
sub _addPeople {
	my ($track, $in) = @_;
	for my $r (@{ _rows('SELECT ct.track, ct.role, c.name FROM contributor_track ct JOIN contributors c ON c.id = ct.contributor'
		. " WHERE ct.track IN ($in) AND ct.role IN (1, 2, 5, 6) ORDER BY ct.rowid") })
	{
		my $to = $r->{role} == 5 ? 'albumartists' : $r->{role} == 2 ? 'composers' : 'artists';
		my $list = $track->{ $r->{track} }{$to} ||= [];
		my $name = _text($r->{name});
		push @$list, $name unless grep { $_ eq $name } @$list;
	}
	for my $r (@{ _rows("SELECT gt.track, g.name FROM genre_track gt JOIN genres g ON g.id = gt.genre WHERE gt.track IN ($in) ORDER BY g.namesort") }) {
		push @{ $track->{ $r->{track} }{genres} }, _text($r->{name});
	}
}

# LMS's music folders as addresses ending in a slash
sub roots {
	return $CACHE{roots} ||= [ map {
		my $url = Slim::Utils::Misc::fileURLFromPath($_);
		$url =~ m{/$} ? $url : "$url/";
	} grep { defined && length } @{ Slim::Utils::Misc::getAudioDirs() || [] } ];
}

# name of a folder from its address, as LMS shows it
sub nameOf {
	(my $url = $_[0]) =~ s{/$}{};
	return $NAME{$url} //= Slim::Music::Info::fileName($url);
}

# name of a file from its address, for sorting
sub _fileName {
	my ($name) = $_[0] =~ m{([^/]*)$};
	$name =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
	return $name;
}

# sort key: capitals ignored, numbers by value
sub _natural {
	my $s = lc $_[0];
	$s =~ s/(\d+)/sprintf('%010s', $1)/ge;
	return $s;
}

# subfolders and tracks directly in a folder; the address index is used to step over each subfolder
sub folder {
	my $url = shift;
	return $FOLDER{$url} if $FOLDER{$url};

	my $sth = Slim::Schema->dbh->prepare_cached("SELECT t.url, t.urlmd5, t.coverid FROM tracks t WHERE t.url >= ? AND t.url < ? AND $AUDIO ORDER BY t.url");
	(my $end = $url) =~ s{/$}{0};
	my ($from, $len) = ($url, length $url);
	my (@dirs, @files, $cover);

	while (defined $from) {
		$sth->execute($from, $end);
		undef $from;
		while (my $r = $sth->fetchrow_arrayref) {
			my $rest = substr($r->[0], $len);
			my $slash = index($rest, '/');
			# in a subfolder: note it and go on after it
			if ($slash >= 0) {
				my $dir = $url . substr($rest, 0, $slash);
				push @dirs, "$dir/";
				$from = "${dir}0";
				last;
			}
			push @files, [ $r->[0], $r->[1] ];
			$cover ||= $r->[2];
		}
	}
	$sth->finish;

	my %n = ((map { ($_ => _natural(nameOf($_))) } @dirs), (map { ($_->[0] => _natural(_fileName($_->[0]))) } @files));
	%FOLDER = () if keys %FOLDER >= FOLDERS_KEPT;
	return $FOLDER{$url} = {
		dirs  => [ sort { $n{$a} cmp $n{$b} } @dirs ],
		files => [ map { $_->[1] } sort { $n{ $a->[0] } cmp $n{ $b->[0] } } @files ],
		cover => $cover,
	};
}

# search text as LMS keeps it for searching
sub _like {
	my $s = Slim::Utils::Text::ignoreCase($_[0], 1);
	utf8::encode($s) if utf8::is_utf8($s);
	return "%$s%";
}

# albums whose title or artist contains any of the texts
sub searchAlbums {
	my @like = map { _like($_) } @_;
	my $byId = _albums()->{id};
	my $rows = _rows('SELECT a.id FROM albums a LEFT JOIN contributors c ON c.id = a.contributor WHERE '
		. join(' OR ', map { '(a.titlesearch LIKE ? OR c.namesearch LIKE ?)' } @like), map { ($_, $_) } @like);
	return [ sort { $a->{pos} <=> $b->{pos} } grep { $_ } map { $byId->{ $_->{id} } } @$rows ];
}

# artists whose name contains any of the texts
sub searchArtists {
	my @like = map { _like($_) } @_;
	my %hit = map { $_->{id} => 1 } @{ _rows('SELECT id FROM contributors WHERE ' . join(' OR ', map { 'namesearch LIKE ?' } @like), @like) };
	return [ grep { $hit{ $_->{id} } } @{ Plugins::UPnPPlayer::Library::values('R') } ];
}

# link ids of tracks whose title, album, artist, composer or genre contains any of the texts, album by album
sub searchTracks {
	my @like = map { _like($_) } @_;
	my $one = '(t.titlesearch LIKE ? OR t.album IN (SELECT id FROM albums WHERE titlesearch LIKE ?)'
		. ' OR t.id IN (SELECT ct.track FROM contributor_track ct JOIN contributors c ON c.id = ct.contributor WHERE c.namesearch LIKE ? AND ct.role IN (1, 2, 5, 6))'
		. ' OR t.id IN (SELECT gt.track FROM genre_track gt JOIN genres g ON g.id = gt.genre WHERE g.namesearch LIKE ?))';

	my $byId = _albums()->{id};
	my $rows = _rows("SELECT t.urlmd5, t.album FROM tracks t WHERE $AUDIO AND (" . join(' OR ', ($one) x @like) . ") ORDER BY $ORDER",
		map { ($_) x 4 } @like);
	return [ map { $_->{urlmd5} } sort { $byId->{ $a->{album} }{pos} <=> $byId->{ $b->{album} }{pos} } grep { $byId->{ $_->{album} // '' } } @$rows ];
}

1;
