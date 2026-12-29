package Plugins::UPnPPlayer::ContentDirectory;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# UPnP content directory of the media server: lets controllers browse and search LMS's music library.
# Lists folders, albums, artists, album artists, genres, composers and years, and builds the DIDL-Lite for them.

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::UPnPPlayer::Util qw(xmlEscape soapFault);
use Plugins::UPnPPlayer::Library;

my $log   = logger('plugin.upnpplayer');
my $prefs = preferences('plugin.upnpplayer');

# object ids: 0 root, F folders, F:<path> a folder, A albums, A:<album>, R:<artist>, R:<artist>:<album>, T:<track>
my @VIEWS = (
	[ A => 'Albums' ], [ R => 'Artists' ], [ P => 'Album Artists' ],
	[ G => 'Genres' ], [ C => 'Composers' ], [ Y => 'Years' ],
);
my %TITLE = map { $_->[0] => $_->[1] } @VIEWS;

my $FOLDER = 'object.container.storageFolder';
my %CLASS = (
	G => 'object.container.genre.musicGenre',
	Y => $FOLDER,
	map { $_ => 'object.container.person.musicArtist' } qw(R P C),
);

my $OPEN = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/"'
	. ' xmlns:dc="http://purl.org/dc/elements/1.1/"'
	. ' xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"'
	. ' xmlns:dlna="urn:schemas-dlna-org:metadata-1-0/">';

my %DISPATCH = (
	Browse                => \&_browse,
	Search                => \&_search,
	GetSystemUpdateID     => sub { { Id => Plugins::UPnPPlayer::MediaServer::updateId() } },
	GetSearchCapabilities => sub { { SearchCaps => 'upnp:class,dc:title,dc:creator,upnp:artist,upnp:album,upnp:genre,upnp:author' } },
	GetSortCapabilities   => sub { { SortCaps => '' } },
);

# answers ContentDirectory actions; ctx has the address the controller used and its own
sub handle {
	my ($action, $args, $ctx) = @_;
	my $fn = $DISPATCH{$action} or soapFault(401, 'Invalid Action');
	return $fn->($args, $ctx);
}

# text for XML, without the control characters XML does not allow
sub _xml {
	my $s = shift;
	$s =~ tr/\x00-\x08\x0B\x0C\x0E-\x1F//d if defined $s;
	return xmlEscape($s);
}

# an element, or nothing when it has no value
sub _el {
	my ($name, $value, $attr) = @_;
	return '' unless defined $value && length $value;
	(my $end = $name) =~ s/\s.*//;
	return "<$name" . ($attr || '') . '>' . _xml($value) . "</$end>";
}

# cover address in LMS
sub _art {
	my ($ctx, $coverId) = @_;
	return '' unless $coverId;
	return "<upnp:albumArtURI>http://$ctx->{ip}:$ctx->{lmsPort}/music/$coverId/cover.jpg</upnp:albumArtURI>";
}

# a year as a full date
sub _date { return $_[0] ? _el('dc:date', sprintf('%04d-01-01', $_[0])) : '' }

# a container
sub _container {
	my ($id, $parent, $title, $n, $class, $extra) = @_;
	return '<container id="' . _xml($id) . '" parentID="' . _xml($parent) . qq{" restricted="1" searchable="0" childCount="$n">}
		. '<dc:title>' . _xml($title) . '</dc:title><upnp:class>' . ($class || $FOLDER) . '</upnp:class>' . ($extra || '') . '</container>';
}

# an album
sub _album {
	my ($ctx, $a, $parent, $n) = @_;
	return _container("$parent:$a->{key}", $parent, $a->{title}, $n, 'object.container.album.musicAlbum',
		_el('upnp:artist', $a->{artist}) . _el('dc:creator', $a->{artist}) . _date($a->{year}) . _art($ctx, $a->{artwork}));
}

# an artist, genre, composer or year
sub _value {
	my ($kind, $v) = @_;
	return _container("$kind:$v->{key}", $kind, $v->{name}, $v->{n}, $CLASS{$kind});
}

# object id of a folder, from its address
sub _folderId {
	my $url = shift;
	my $roots = Plugins::UPnPPlayer::Library::roots();
	return 'F' if @$roots == 1 && $roots->[0] eq $url;
	return 'F:' . substr($url, 8, -1);
}

# object id of the folder a folder or track is in
sub _parentId {
	my $url = shift;
	return 'F' if grep { $_ eq $url } @{ Plugins::UPnPPlayer::Library::roots() };
	(my $up = $url) =~ s{[^/]+/?$}{};
	return length($up) > 8 ? _folderId($up) : 'F';
}

# a folder
sub _folder {
	my ($ctx, $url) = @_;
	my $f = Plugins::UPnPPlayer::Library::folder($url);
	return _container(_folderId($url), _parentId($url), Plugins::UPnPPlayer::Library::nameOf($url),
		@{ $f->{dirs} } + @{ $f->{files} }, undef, _art($ctx, $f->{cover}));
}

# seconds as H:MM:SS.mmm
sub _duration {
	my $ms = int($_[0] * 1000 + 0.5);
	return sprintf('%d:%02d:%02d.%03d', int($ms / 3600000), int($ms / 60000) % 60, int($ms / 1000) % 60, $ms % 1000);
}

# a track with its tags, cover and address
sub _track {
	my ($ctx, $t, $parent) = @_;

	my $artists = $t->{artists} || [];
	my $album   = $t->{albumartists} || [];

	my $x = _el('dc:creator', join('; ', @$artists ? @$artists : @$album))
		. join('', map { _el('upnp:artist', $_) } @$artists)
		. join('', map { _el('upnp:artist', $_, ' role="AlbumArtist"') } @$album)
		. _el('upnp:album', $t->{albumtitle})
		. ($t->{tracknum} ? _el('upnp:originalTrackNumber', $t->{tracknum}) : '')
		. join('', map { _el('upnp:genre', $_) } @{ $t->{genres} || [] })
		. _date($t->{year})
		. join('', map { _el('upnp:author', $_, ' role="Composer"') } @{ $t->{composers} || [] });

	# format details, each only when LMS knows it
	my $res = '<res protocolInfo="' . _xml(Plugins::UPnPPlayer::MediaServer::protocolInfo($t->{url}, $t->{content_type})) . '"';
	$res .= qq{ size="$t->{filesize}"} if $t->{filesize};
	$res .= ' duration="' . _duration($t->{secs}) . '"' if $t->{secs};
	$res .= ' bitrate="' . int($t->{bitrate} / 8) . '"' if $t->{bitrate};
	$res .= qq{ sampleFrequency="$t->{samplerate}"} if $t->{samplerate};
	$res .= qq{ bitsPerSample="$t->{samplesize}"} if $t->{samplesize};
	$res .= qq{ nrAudioChannels="$t->{channels}"} if $t->{channels};
	$res .= '>' . _xml(Plugins::UPnPPlayer::MediaServer::link($ctx->{ip}, $t->{url}, $t->{urlmd5})) . '</res>';

	return "<item id=\"T:$t->{urlmd5}\" parentID=\"" . _xml($parent // _parentId($t->{url})) . '" restricted="1">'
		. '<dc:title>' . _xml($t->{title}) . '</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class>'
		. $x . _art($ctx, $t->{coverid}) . $res . '</item>';
}

# whole number from an argument
sub _number {
	my $v = shift;
	return 0 unless defined $v && length $v;
	soapFault(402, 'Invalid Args') unless $v =~ /^\s*(\d+)\s*$/;
	return $1 + 0;
}

# the reply: the objects, how many, and how many there are in all
sub _reply {
	my ($objects, $total) = @_;
	return {
		Result         => $OPEN . join('', @$objects) . '</DIDL-Lite>',
		NumberReturned => scalar @$objects,
		TotalMatches   => $total,
		UpdateID       => Plugins::UPnPPlayer::MediaServer::updateId(),
	};
}

# part of a list, each entry turned into an object
sub _part {
	my ($list, $start, $count, $make) = @_;
	my $end = $start + $count - 1;
	$end = $#$list if $end > $#$list;
	return _reply([ map { $make->($_) } @$list[ $start .. $end ] ], scalar @$list);
}

# number of items to send for a request; 0 asks for all
sub _count { return $_[0] || 2**31 }

# Browse: one object, or part of what it contains
sub _browse {
	my ($args, $ctx) = @_;

	my $id    = $args->{ObjectID} // '';
	my $flag  = $args->{BrowseFlag} // '';
	my $start = _number($args->{StartingIndex});
	my $count = _count(_number($args->{RequestedCount}));
	soapFault(402, 'Invalid Args') unless $flag eq 'BrowseMetadata' || $flag eq 'BrowseDirectChildren';

	my $res = _object($ctx, $id, $flag eq 'BrowseMetadata', $start, $count) or soapFault(701, 'No such object');

	main::DEBUGLOG && $log->is_debug && $log->debug("Browse $id $flag $start+$count -> $res->{NumberReturned} of $res->{TotalMatches} (from $ctx->{peer})");
	return $res;
}

# finds an object by its id: itself, or part of what it contains
sub _object {
	my ($ctx, $id, $meta, $start, $count) = @_;
	my $L = 'Plugins::UPnPPlayer::Library';

	# root: the folders, then the views if they are switched on
	if ($id eq '0') {
		my @kids = ('F', $prefs->get('mediaServerViews') ? map { $_->[0] } @VIEWS : ());
		return _reply([ _container('0', '-1', 'root', scalar @kids) ], 1) if $meta;
		return _part(\@kids, $start, $count, sub { _view($_[0]) });
	}

	# all folders: with one music folder its contents are shown at once
	if ($id eq 'F') {
		return _reply([ _view('F') ], 1) if $meta;
		my $roots = $L->can('roots')->();
		return @$roots == 1 ? _folderPart($ctx, $roots->[0], $start, $count) : _part($roots, $start, $count, sub { _folder($ctx, $_[0]) });
	}

	# a folder
	if ($id =~ /^F:(.+)$/) {
		my $url = "file:///$1/";
		utf8::encode($url) if utf8::is_utf8($url);
		my $f = $L->can('folder')->($url);
		return undef unless @{ $f->{dirs} } || @{ $f->{files} } || grep { $_ eq $url } @{ $L->can('roots')->() };
		return $meta ? _reply([ _folder($ctx, $url) ], 1) : _folderPart($ctx, $url, $start, $count);
	}

	# a track
	if ($id =~ /^T:([0-9a-f]{32})$/) {
		my $t = $L->can('tracks')->($1)->[0] or return undef;
		soapFault(710, 'Not a container') unless $meta;
		return _reply([ _track($ctx, $t) ], 1);
	}

	# a view, one of its values, an album
	my ($kind, @keys) = split /:/, $id;
	return undef unless defined $kind && $TITLE{$kind} && @keys <= ($kind eq 'A' ? 1 : 2);

	if (!@keys) {
		return _reply([ _view($kind) ], 1) if $meta;
		return _part($L->can('albums')->(), $start, $count, sub { _album($ctx, $_[0], 'A', $_[0]{n}) }) if $kind eq 'A';
		return _part($L->can('values')->($kind), $start, $count, sub { _value($kind, $_[0]) });
	}

	my $value;
	if ($kind ne 'A') {
		my $key = shift @keys;
		$value = $L->can('value')->($kind, $key) or return undef;
		if (!@keys) {
			return _reply([ _value($kind, $value) ], 1) if $meta;
			return _part($L->can('valueAlbums')->($kind, $value), $start, $count, sub { _album($ctx, $_[0][0], "$kind:$key", $_[0][1]) });
		}
	}

	# an album: all its tracks, or only those with the value it was opened from
	my $album = $L->can('album')->($keys[0]) or return undef;
	my @only = $value ? ($kind, $value) : ();
	my $n = $L->can('albumCount')->($album, @only) or return undef;
	return _reply([ _album($ctx, $album, $value ? "$kind:$value->{key}" : 'A', $n) ], 1) if $meta;
	return _reply([ map { _track($ctx, $_, $id) } @{ $L->can('albumTracks')->($album, $start, $count, @only) } ], $n);
}

# one of the root's containers
sub _view {
	my $kind = shift;
	if ($kind eq 'F') {
		my $roots = Plugins::UPnPPlayer::Library::roots();
		my $f = @$roots == 1 && Plugins::UPnPPlayer::Library::folder($roots->[0]);
		return _container('F', '0', 'Folders', $f ? @{ $f->{dirs} } + @{ $f->{files} } : scalar @$roots);
	}
	my $list = $kind eq 'A' ? Plugins::UPnPPlayer::Library::albums() : Plugins::UPnPPlayer::Library::values($kind);
	return _container($kind, '0', $TITLE{$kind}, scalar @$list);
}

# part of a folder: subfolders first, then tracks
sub _folderPart {
	my ($ctx, $url, $start, $count) = @_;
	my $f = Plugins::UPnPPlayer::Library::folder($url);
	my @all = (@{ $f->{dirs} }, map { [$_] } @{ $f->{files} });
	my @page = splice @{ [@all] }, $start < @all ? $start : scalar @all, $count;

	my %track = map { $_->{urlmd5} => $_ } @{ Plugins::UPnPPlayer::Library::tracks(map { $_->[0] } grep { ref } @page) };
	return _reply([ map { ref $_ ? ($track{ $_->[0] } ? _track($ctx, $track{ $_->[0] }) : ()) : _folder($ctx, $_) } @page ], scalar @all);
}

# Search: a kind of object, a text, or the tracks in a container
sub _search {
	my ($args, $ctx) = @_;

	my $in       = length($args->{ContainerID} // '') ? $args->{ContainerID} : '0';
	my $criteria = $args->{SearchCriteria} // '';
	my $start    = _number($args->{StartingIndex});
	my $count    = _count(_number($args->{RequestedCount}));

	my ($class) = $criteria =~ /upnp:class\s*(?:derivedfrom|=)\s*"([^"]+)"/i;
	$class = '' unless defined $class;

	# texts to look for, in whichever field
	my @text;
	while ($criteria =~ /(?:dc:title|dc:creator|upnp:artist|upnp:album|upnp:genre|upnp:author)(?:\s+contains\s+|\s*=\s*)"((?:[^"\\]|\\.)*)"/ig) {
		(my $t = $1) =~ s/\\(.)/$1/g;
		push @text, $t if length $t && !grep { $_ eq $t } @text;
	}

	my $res = _find($ctx, $in, $class, \@text, $start, $count) or soapFault(710, 'No such container');

	main::DEBUGLOG && $log->is_debug && $log->debug("Search $in [$criteria] $start+$count -> $res->{NumberReturned} of $res->{TotalMatches} (from $ctx->{peer})");
	return $res;
}

# answers a search
sub _find {
	my ($ctx, $in, $class, $text, $start, $count) = @_;
	my $tracks = $class eq '' || $class =~ /^object\.item/;

	# a text
	if (@$text) {
		return _part(Plugins::UPnPPlayer::Library::searchAlbums(@$text), $start, $count, sub { _album($ctx, $_[0], 'A', $_[0]{n}) })
			if $class =~ /^object\.container\.album/;
		return _part(Plugins::UPnPPlayer::Library::searchArtists(@$text), $start, $count, sub { _value('R', $_[0]) })
			if $class =~ /^object\.container\.person/;
		return _reply([], 0) unless $tracks;
		my $hits = Plugins::UPnPPlayer::Library::searchTracks(@$text);
		my @page = splice @{ [@$hits] }, $start < @$hits ? $start : scalar @$hits, $count;
		return _reply([ map { _track($ctx, $_) } @{ Plugins::UPnPPlayer::Library::tracks(@page) } ], scalar @$hits);
	}

	# every object of a kind
	return _object($ctx, 'A', 0, $start, $count) if $class =~ /^object\.container\.album/;
	return _object($ctx, 'R', 0, $start, $count) if $class =~ /^object\.container\.person/;
	return _object($ctx, 'G', 0, $start, $count) if $class =~ /^object\.container\.genre/;
	return _object($ctx, 'F', 0, $start, $count) if $class =~ /^object\.container\.storageFolder/;
	return _reply([], 0) if $class =~ /^object\.container\.playlistContainer/;

	# every track, album by album
	return _reply([ map { _track($ctx, $_) } @{ Plugins::UPnPPlayer::Library::allTracks($start, $count) } ],
		Plugins::UPnPPlayer::Library::trackCount()) if $tracks && $in eq '0';

	# what the container holds
	return _object($ctx, $in, 0, $start, $count);
}

1;
