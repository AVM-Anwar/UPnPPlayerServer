package Plugins::UPnPPlayer::SSDP;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Discovery: answers controllers' searches for the renderer and media server and announces them (alive and byebye).
# Announcements last a day and are repeated every 12 hours, not while playing unless about to expire.

use strict;
use warnings;

use IO::Socket::INET;
use Time::HiRes ();
use Socket qw(inet_aton inet_ntoa pack_sockaddr_in unpack_sockaddr_in);

use Slim::Networking::IO::Select;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::UPnPPlayer::Util qw(isWindows);
use Plugins::UPnPPlayer::Descriptions;
use Plugins::UPnPPlayer::State;

my $BSDISH = isWindows() || $^O =~ /^(?:darwin|freebsd|openbsd|netbsd|dragonfly)$/;
my $IP_ADD_MEMBERSHIP = eval { Socket::IP_ADD_MEMBERSHIP() } // ($BSDISH ? 12 : $^O eq 'solaris' ? 19 : 35);
my $IP_MULTICAST_IF   = eval { Socket::IP_MULTICAST_IF()   } // ($BSDISH ? 9  : $^O eq 'solaris' ? 16 : 32);

my $log   = logger('plugin.upnpplayer');
my $prefs = preferences('plugin.upnpplayer');

my $ADDR     = '239.255.255.250';
my $PORT     = 1900;
my $MAX_AGE  = 86400;
my $ALIVE    = $MAX_AGE / 2;
my $MARGIN   = 600;
my $SERVER   = 'LMS UPnPPlayer/0.3.4 UPnP/1.0';

my ($sock, $ip, $httpPort);
my @DEVICES;
my %seen;
my ($lastAlive, $overdue) = (0, 0);

# opens the UDP socket on port 1900
sub _open {
	my %o = (LocalPort => $PORT, Proto => 'udp', ReuseAddr => 1);

	if (!isWindows()) {
		my $s = eval { IO::Socket::INET->new(%o, ReusePort => 1) };
		return $s if $s;
	}
	return IO::Socket::INET->new(%o);
}

# the renderer: unique id, device type, description and services
sub _renderer {
	my $openHome = shift;
	return {
		udn      => $prefs->get('udn'),
		type     => 'urn:schemas-upnp-org:device:MediaRenderer:1',
		path     => 'description.xml',
		services => [ @Plugins::UPnPPlayer::Descriptions::AV_SERVICES, ($openHome ? @Plugins::UPnPPlayer::Descriptions::OH_SERVICES : ()) ],
	};
}

# the same for the media server
sub _mediaServer {
	return {
		udn      => $prefs->get('mediaServerUdn'),
		type     => 'urn:schemas-upnp-org:device:MediaServer:1',
		path     => 'server.xml',
		services => [qw(ContentDirectory ServerConnectionManager)],
	};
}

# the target player has connected while the media server was already running: announce the renderer too
sub addRenderer {
	my ($class, %a) = @_;
	return unless $sock;
	push @DEVICES, _renderer($a{openHome});
	_notify('ssdp:alive', $DEVICES[-1]);
}

# joins the multicast group, answers searches and announces the devices
sub start {
	my ($class, %a) = @_;
	return 1 if $sock;

	$ip       = $a{ip};
	$PORT     = $a{port} || 1900;
	$httpPort = $a{httpPort};
	%seen     = ();
	@DEVICES  = (($a{serverOnly} ? () : _renderer($a{openHome})), ($a{mediaServer} ? _mediaServer() : ()));

	# open the socket on port 1900
	$sock = _open() or do {
		$log->error("Could not open SSDP socket on UDP $PORT: $! (another UPnP responder in the way?)");
		return 0;
	};
	$sock->blocking(0);

	# join the multicast group and send multicast from the LAN address
	my $lan = inet_aton($ip);

	my $joined = setsockopt($sock, 0, $IP_ADD_MEMBERSHIP, inet_aton($ADDR) . $lan)
		|| setsockopt($sock, 0, $IP_ADD_MEMBERSHIP, inet_aton($ADDR) . inet_aton('0.0.0.0'));
	$log->warn("Could not join SSDP multicast group: $! -- discovery may not work") unless $joined;

	setsockopt($sock, 0, $IP_MULTICAST_IF, $lan)
		or $log->warn("Could not pin outbound multicast to $ip: $!");

	# answer searches as they arrive
	Slim::Networking::IO::Select::addRead($sock, \&_onData);

	$log->info("SSDP responder on $ADDR:$PORT, advertising LAN IP $ip");

	# first announcement; the next one is timed by _alive
	_notify('ssdp:alive');
	$lastAlive = Time::HiRes::time();
	$overdue   = 0;
	Slim::Utils::Timers::setTimer(__PACKAGE__, $lastAlive + $ALIVE, \&_alive);

	return 1;
}

# announces byebye and closes the socket
sub stop {
	return unless $sock;

	Slim::Utils::Timers::killTimers(__PACKAGE__, \&_alive);
	_notify('ssdp:byebye');

	Slim::Networking::IO::Select::removeRead($sock);
	close($sock);
	undef $sock;
}

# re-announced every 12 hours, not while playing unless the last announcement is about to expire
sub _alive {
	return unless $sock;
	Slim::Utils::Timers::killTimers(__PACKAGE__, \&_alive);
	return if Plugins::UPnPPlayer::Renderer::refreshAddress();

	my $now      = Time::HiRes::time();
	my $since    = $now - $lastAlive;
	my $playing  = _playing();
	my $expiring = $since >= $MAX_AGE - $MARGIN;

	# announce when due and not playing, or when the last one is about to expire
	if (($since >= $ALIVE && !$playing) || $expiring) {
		$log->info('announcing while playing: the last announcement is about to expire') if $expiring && $playing;
		_notify('ssdp:alive');
		$lastAlive = $now;
		$since     = 0;
	}
	$overdue = $since >= $ALIVE ? 1 : 0;

	# next check: at the due time, or near expiry while playing
	my $wait = ($playing ? $MAX_AGE - $MARGIN : $ALIVE) - $since;
	$wait = 1 if $wait < 1;
	Slim::Utils::Timers::setTimer(__PACKAGE__, $now + $wait, \&_alive);
}

# an announcement that fell due during playback goes out once playback stops or pauses
sub playbackChanged {
	_alive() if $overdue && $sock && !_playing();
}

# address of a device's description
sub _location { return "http://$ip:$httpPort/upnpplayer/$_[0]{path}" }

# root device, UDN and device type
sub _announced { return ('upnp:rootdevice', $_[0]{udn}, $_[0]{type}) }

# targets a device answers for a search
sub _matches {
	my ($st, $dev) = @_;
	return _announced($dev) if $st eq 'ssdp:all';
	return ($st) if $st eq 'upnp:rootdevice' || $st eq $dev->{udn} || $st eq $dev->{type};

	for my $name (@{ $dev->{services} }) {
		return ($st) if $st eq Plugins::UPnPPlayer::Descriptions::serviceUrn($name);
	}
	return ();
}

# true while the target player is playing
sub _playing {
	my $client = Plugins::UPnPPlayer::State::targetClient() or return 0;
	return Plugins::UPnPPlayer::State::liveMode($client) eq 'play' ? 1 : 0;
}

# answers M-SEARCH requests
sub _onData {
	my $fh = shift;

	# up to 16 searches per wake-up
	for (1 .. 16) {
		my $data;
		my $peer = $fh->recv($data, 4096) or last;
		next unless defined $data && $data =~ /^M-SEARCH/i;

		my ($st) = $data =~ /^ST:\s*(.+?)\s*$/mi;
		next unless defined $st && length $st;

		# one reply per matching target of each device
		my $answered = 0;
		for my $dev (@DEVICES) {
			for my $target (_matches($st, $dev)) {
				_reply($peer, $target, $dev);
				$answered++;
			}
		}
		next unless $answered;

		# log each sender and target at most once a minute
		if (main::INFOLOG && $log->is_info) {
			my ($port, $addr) = unpack_sockaddr_in($peer);
			my $key = "$addr $st";
			my $now = time();
			if (($seen{$key} || 0) + 60 <= $now) {
				%seen = () if keys %seen > 256;
				$seen{$key} = $now;
				$log->info('M-SEARCH from ' . inet_ntoa($addr) . ":$port ST=$st -- answered");
			}
		}
	}
}

# sends one search reply
sub _reply {
	my ($peer, $st, $dev) = @_;
	my $udn = $dev->{udn};

	my $usn = $st eq $udn ? $udn : $udn . '::' . $st;

	send($sock, join("\r\n",
		'HTTP/1.1 200 OK',
		"CACHE-CONTROL: max-age=$MAX_AGE",
		'EXT:',
		'LOCATION: ' . _location($dev),
		"SERVER: $SERVER",
		"ST: $st",
		"USN: $usn",
		'', ''
	), 0, $peer);
}

# sends alive or byebye announcements, for all devices or one
sub _notify {
	my ($nts, $only) = @_;
	return unless $sock;
	_notifyDevice($nts, $_) for $only || @DEVICES;
}

# sends one device's announcements
sub _notifyDevice {
	my ($nts, $dev) = @_;

	my $udn  = $dev->{udn};
	my $dest = pack_sockaddr_in($PORT, inet_aton($ADDR));

	for my $nt (_announced($dev)) {
		my $usn = $nt eq $udn ? $udn : $udn . '::' . $nt;

		my @lines = (
			'NOTIFY * HTTP/1.1',
			"HOST: $ADDR:$PORT",
			"CACHE-CONTROL: max-age=$MAX_AGE",
			"NT: $nt",
			"NTS: $nts",
			"USN: $usn",
			"SERVER: $SERVER",
		);
		push @lines, 'LOCATION: ' . _location($dev) if $nts eq 'ssdp:alive';

		send($sock, join("\r\n", @lines, '', ''), 0, $dest);
	}
}

1;
