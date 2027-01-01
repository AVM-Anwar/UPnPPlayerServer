package Plugins::UPnPPlayer::MediaServer;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# UPnP media server: track links, file formats and connection manager, and the update number that tells controllers
# the library has changed. Recognises its own links, so SqueezeLite on this computer plays the file from disk.

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);

use Slim::Control::Request;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Network;
use Slim::Utils::Prefs;
use Slim::Utils::Unicode;

use Plugins::UPnPPlayer::Util qw(isWindows soapFault);
use Plugins::UPnPPlayer::Library;

my $log   = logger('plugin.upnpplayer');
my $prefs = preferences('plugin.upnpplayer');

our @SERVICES = qw(ContentDirectory ServerConnectionManager);
my %IS_SERVER = map { $_ => 1 } @SERVICES;

my %MIME = (
	flac => 'audio/x-flac', wav => 'audio/wav', aif => 'audio/x-aiff', aiff => 'audio/x-aiff', aifc => 'audio/x-aiff',
	dsf  => 'audio/x-dsf', dff => 'audio/x-dff', mp3 => 'audio/mpeg', m4a => 'audio/mp4', m4b => 'audio/mp4', mp4 => 'audio/mp4',
	aac  => 'audio/aac', ogg => 'audio/ogg', oga => 'audio/ogg', opus => 'audio/ogg', wma => 'audio/x-ms-wma',
	ape  => 'audio/x-ape', wv => 'audio/x-wavpack',
);
# LMS format names, for a file whose name does not tell
my %EXT = (flc => 'flac', aif => 'aif', alc => 'm4a', mp4 => 'm4a', ops => 'opus', wmal => 'wma', wvp => 'wv', map { $_ => $_ } qw(wav dsf dff mp3 aac ogg wma ape));

my $DLNA = 'DLNA.ORG_OP=01;DLNA.ORG_FLAGS=01700000000000000000000000000000';

my $subscribed;

# true for a media server service
sub isService { return $IS_SERVER{ $_[0] // '' } ? 1 : 0 }

# true when the media server is switched on
sub enabled { return $prefs->get('mediaServer') ? 1 : 0 }

# follows library scans while the media server is on
sub start {
	return unless enabled();
	Slim::Control::Request::subscribe(\&_onRescan, [[ 'rescan' ], [ 'done' ]]) unless $subscribed++;
	Plugins::UPnPPlayer::Library::forget();
	_checkLibrary();
}

# stops following library scans
sub stop {
	return unless $subscribed;
	Slim::Control::Request::unsubscribe(\&_onRescan);
	$subscribed = 0;
	Plugins::UPnPPlayer::Library::forget();
}

# a library scan has finished
sub _onRescan {
	Plugins::UPnPPlayer::Library::forget();
	Plugins::UPnPPlayer::GENA::notifyServer() if _checkLibrary();
}

# raises the update number if the library has changed; true if it did
sub _checkLibrary {
	my $now = eval { Plugins::UPnPPlayer::Library::signature() };
	if (!defined $now) {
		$log->warn("could not read the LMS library: $@");
		return 0;
	}
	return 0 if $now eq ($prefs->get('mediaServerLibrary') // '');
	$prefs->set('mediaServerLibrary', $now);
	_raise();
	$log->info('media server: the library has changed, update number ' . updateId());
	return 1;
}

# raises the update number
sub _raise { $prefs->set('mediaServerUpdateId', (updateId() % 4294967295) + 1) }

# update number controllers compare to see whether the library has changed
sub updateId { return $prefs->get('mediaServerUpdateId') || 1 }

# local file links or views switched on or off: controllers are told to browse again
sub optionChanged {
	return unless $subscribed;
	_raise();
	Plugins::UPnPPlayer::GENA::notifyServer();
	$log->info('media server: tracks are offered as ' . ($prefs->get('mediaServerLocalFiles') ? 'file:/// paths' : 'http:// links')
		. ', views ' . ($prefs->get('mediaServerViews') ? 'on' : 'off'));
}

# file name extension of a track
sub _ext {
	my ($url, $type) = @_;
	my ($ext) = $url =~ /\.(\w+)$/;
	$ext = lc($ext // '');
	return $MIME{$ext} ? $ext : $EXT{ $type // '' } || $ext || 'bin';
}

# MIME type of a track
sub mime { return $MIME{ _ext(@_) } || 'application/octet-stream' }

# DLNA features of a track: seeking by bytes; MP3 has a DLNA profile name
sub features { return (mime(@_) eq 'audio/mpeg' ? 'DLNA.ORG_PN=MP3;' : '') . $DLNA }

# protocolInfo of a track
sub protocolInfo { return 'http-get:*:' . mime(@_) . ':' . features(@_) }

# protocolInfo of every format served
sub _allProtocolInfo {
	return join ',', map { protocolInfo("x.$_") } qw(flac wav aif dsf dff mp3 m4a aac ogg wma ape wv);
}

# Windows: LMS keeps accented file names in the Windows character set, other programs expect UTF-8
sub _convert {
	my ($url, $toLms) = @_;
	return $url unless isWindows();
	$url =~ s/((?:%[89A-Fa-f][0-9A-Fa-f])+)/_convertPart($1, $toLms)/ge;
	return $url;
}

# the same for one run of accented letters in an address
sub _convertPart {
	my ($part, $toLms) = @_;
	(my $bytes = $part) =~ s/%(..)/chr(hex($1))/ge;

	my $chars = $bytes;
	my $isUtf8 = utf8::decode($chars);
	return $part if $toLms ? !$isUtf8 : $isUtf8;

	if ($toLms) {
		$bytes = Slim::Utils::Unicode::encode_locale($chars);
	}
	else {
		$bytes = Slim::Utils::Unicode::utf8decode_locale($bytes);
		utf8::encode($bytes);
	}
	return join '', map { sprintf '%%%02X', ord } split //, $bytes;
}

# address given to controllers: an http link, or the file itself when local files are switched on
sub link {
	my ($ip, $url, $md5) = @_;
	return _convert($url) if $prefs->get('mediaServerLocalFiles');
	return "http://$ip:" . Plugins::UPnPPlayer::HTTPServer::httpPort() . "/upnpplayer/media/$md5." . _ext($url);
}

# path, MIME type and DLNA features of the file behind a link
sub file {
	my ($url, $type) = Plugins::UPnPPlayer::Library::trackFile($_[0]) or return;
	return (Slim::Utils::Misc::pathFromFileURL($url), mime($url, $type), features($url, $type));
}

# file address in LMS behind one of this server's own links, undef for any other address
sub localFile {
	my $uri = shift;
	return undef unless enabled() && defined $uri;

	# a file link whose name LMS keeps in the Windows character set
	if ($uri =~ m{^file://}i) {
		my $url = _convert($uri, 1);
		return $url ne $uri && Plugins::UPnPPlayer::Library::trackFile(md5_hex($url)) ? $url : undef;
	}

	my ($host, $port, $md5) = $uri =~ m{^http://([^/:]+):(\d+)/upnpplayer/media/([0-9a-f]{32})\.\w+$} or return undef;
	return undef unless $port == (Plugins::UPnPPlayer::HTTPServer::httpPort() || 0);
	return undef unless grep { defined && $_ eq $host } '127.0.0.1', Plugins::UPnPPlayer::HTTPServer::ip(), Slim::Utils::Network::serverAddr();

	# LMS does not start local files while it scans: then the link itself is played
	return undef if eval { Slim::Music::Import->stillScanning };

	my ($url) = Plugins::UPnPPlayer::Library::trackFile($md5) or return undef;
	return -e Slim::Utils::Misc::pathFromFileURL($url) ? $url : undef;
}

my %CONNECTION = (
	GetProtocolInfo          => sub { { Source => _allProtocolInfo(), Sink => '' } },
	GetCurrentConnectionIDs  => sub { { ConnectionIDs => '0' } },
	GetCurrentConnectionInfo => sub {
		soapFault(706, 'Invalid connection reference') if ($_[0]{ConnectionID} // 0) ne '0';
		return {
			RcsID                 => -1,
			AVTransportID         => -1,
			ProtocolInfo          => '',
			PeerConnectionManager => '',
			PeerConnectionID      => -1,
			Direction             => 'Output',
			Status                => 'OK',
		};
	},
);

# answers the media server's ConnectionManager actions
sub handleConnection {
	my ($action, $args) = @_;
	my $fn = $CONNECTION{$action} or soapFault(401, 'Invalid Action');
	return $fn->($args);
}

# state variables of a media server service, for events
sub stateForEventing {
	return [ SystemUpdateID => updateId(), ContainerUpdateIDs => '' ] if $_[0] eq 'ContentDirectory';
	return [ SourceProtocolInfo => _allProtocolInfo(), SinkProtocolInfo => '', CurrentConnectionIDs => '0' ];
}

1;
