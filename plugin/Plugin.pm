package Plugins::NatAmbioAlpha::Plugin;

use strict;
use warnings;
use base qw(Slim::Plugin::Base);
use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use Fcntl qw(S_ISDIR);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec::Functions qw(catdir catfile);
use File::Temp qw(tempfile);
use JSON::XS qw(decode_json);
use POSIX ();
use Time::HiRes qw(time);
use Slim::Control::Request;
use Slim::Player::CapabilitiesHelper;
use Slim::Player::Client;
use Slim::Player::Song;
use Slim::Player::TranscodingHelper;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::OSDetect;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Web::Pages;

my $prefs = preferences('plugin.natambioalpha');
my $log = Slim::Utils::Log->addLogCategory({
    category => 'plugin.natambioalpha',
    defaultLevel => 'WARN',
    description => 'PLUGIN_NATAMBIO_ALPHA',
});
my $page = 'plugins/NatAmbioAlpha/index.html';
my ($root, $helper, $ready, $active, $inMemory);
my %epoch;
my %revision;
my %streams;
my %viewers;
my ($originalSongOpen, $songOpenHook);
my ($originalConvert, $convertHook);
our $opening; # Details of the Song::open call in progress.
my $streamSequence = int(time() * 1000);
my $viewerSequence = $streamSequence;
use constant VIEWER_LEASE_SECONDS => 3;
use constant IO_LOG_SECONDS => 60;
our $proc = '/proc';
my %ioSamples;
my %liveAudioControl = map { $_ => 1 } qw(
    bypass nae_bypass xtc_bypass front ambience preamp trim azimuth itd ild alpha slope algorithm
);
my %controls = (
    enabled => [0, 0, 1], reset => [0, 0, 1], bypass => [0, 0, 1],
    nae_bypass => [0, 0, 1], xtc_bypass => [0, 0, 1],
    front => [0, -6, 6], ambience => [0, -6, 6], preamp => [0, -18, 0],
    window => [5, 1, 20], trim => [-3, -12, 6],
    azimuth => [30, 10, 30], itd => [260, 80, 300], ild => [14, 3, 20],
    alpha => [1.8, 1, 2.5], slope => [200, 60, 500], algorithm => [1, 0, 1],
    response => [100, 0, 600],
);

# How to decode each Lyrion content type. "sox" is an input SoX reads itself.
# "wav" is a decoder that writes WAV to stdout. Modes follow convert.conf: F is
# a local file, I is stdin (every proxied remote stream), R is a remote URL.
my $faad = '[faad] -q -w -f 1 $START$ $END$ $FILE$';
my $wavpack = '[wvunpack] $FILE$ -wq $START$ $END$ -o -';
my %faadSeek = (T => 'START=-j %s', U => 'END=-e %u');
my %wavpackSeek = (T => 'START=--skip=%t', U => 'END=--until=%v');
my %wmaPath = (F => 'PATH=%f', R => 'PATH=%F');
my %decoders = (
    (map { $_->[0] => { sox => $_->[1], modes => 'IF' } }
        [flc => 'flac'], [wav => 'wav'], [aif => 'aiff'], [mp3 => 'mp3'],
        [ogg => 'ogg'], [ops => 'opus'], [dsf => 'dsf'], [dff => 'dff']),
    # SpotOn's own type names: Ogg passthrough, and 16-bit PCM at 44.1 kHz.
    son => { sox => 'ogg', modes => 'I' },
    soc => { raw => 1, modes => 'I' },
    sof => { raw => 1, modes => 'I' },
    pcm => { raw => 1, modes => 'IF' },
    aac => { wav => '[faad] -q -w -f 1 $FILE$', modes => 'IF' },
    ogf => { wav => '[flac] --ogg -dcs -- $FILE$', modes => 'IF' },
    (map { $_ => { wav => $faad, modes => 'F', caps => \%faadSeek } } qw(mp4 mp4x alc alcx)),
    (map { $_ => { wav => $wavpack, modes => 'F', caps => \%wavpackSeek } } qw(wvp wvpx)),
    (map { $_ => { wav => '[wmadec] -w $PATH$', modes => 'FR', caps => \%wmaPath } } qw(wma wmal wmap)),
    ape => { wav => '[mac] $FILE$ - -d', modes => 'F' },
    mpc => { wav => '[mppdec] --silent --prev --gain 2 - -', modes => 'I' },
);
use constant MAX_DSP_RATE => 192000;

sub getDisplayName { 'PLUGIN_NATAMBIO_ALPHA' }

sub runtimeDirectory {
    my ($cache) = @_;
    my $shared = '/dev/shm';
    return unless system({$helper} $helper, '--is-tmpfs', $shared) == 0;

    # Separate Lyrion instances and protect settings from other users.
    my $id = sha256_hex(abs_path($cache) // $cache);
    my $path = catdir($shared, "natambio-alpha-$>-$id");
    mkdir $path, 0700;
    my (undef, undef, $mode, undef, $owner) = lstat($path);
    return unless defined $mode && S_ISDIR($mode) && $owner == $>
        && ($mode & 0777) == 0700 && -w $path && -x $path
        && system({$helper} $helper, '--is-tmpfs', $path) == 0;
    return $path;
}

sub initPlugin {
    my $class = shift;
    $class->SUPER::initPlugin(@_);
    $active = 1;
    $helper = catfile(dirname(__FILE__), 'Bin', 'natambio-alpha');
    # LMS's ZIP installer can remove the executable mode.
    chmod 0755, $helper if -f $helper && !-x $helper;
    $ready = 0;
    if (-x $helper && Slim::Utils::Misc::findbin('sox')
        && open(my $version, '-|', $helper, '--version')) {
        my $banner = <$version> // '';
        $ready = 1 if close($version) && $banner =~ /\A NatAmbio[ ]Alpha[ ]/x;
    }

    my $cache = Slim::Utils::OSDetect::dirsFor('cache');
    $root = $ready && runtimeDirectory($cache);
    $inMemory = $root ? 1 : 0;
    unless ($root) {
        $root = catdir($cache, 'NatAmbioAlpha');
        warn "NatAmbio Alpha: writable tmpfs unavailable, using $root for runtime files\n" if $ready;
        make_path($root, { mode => 0700 }) unless -d $root;
    }
    if (opendir my $dir, $root) {
        for my $file (readdir $dir) {
            unlink catfile($root, $file) if $file =~
                /\A[\da-f-]{17}\.(?:\d{1,18}\.(?:timeline|rendering)|viewing|telemetry)\z/;
        }
        closedir $dir;
    }

    Slim::Control::Request::subscribe(\&clientConnected, [['client'], ['new', 'reconnect']]);
    Slim::Control::Request::subscribe(\&playbackStopped, [['playlist'], ['stop']]);
    Slim::Control::Request::addDispatch(['natambioalpha', 'state', '?'], [1, 1, 0, \&getState]);
    Slim::Control::Request::addDispatch(['natambioalpha', 'io', '?'], [1, 1, 0, \&getIo]);
    Slim::Control::Request::addDispatch(['natambioalpha', 'set', '_key', '_value'], [1, 0, 0, \&setControl]);
    installRouting() if $ready;
    Slim::Utils::Timers::setTimer(undef, time() + IO_LOG_SECONDS, \&logIo) if $ready;
    Slim::Web::Pages->addPageLinks('plugins', { PLUGIN_NATAMBIO_ALPHA => $page });
    Slim::Web::Pages->addPageFunction(qr{^plugins/NatAmbioAlpha/index\.html$}, \&dashboardPage);

    for my $client (Slim::Player::Client::clients()) {
        configurePlayer($client);
    }
}

sub dashboardPage {
    my (undef, undef, undef, undef, $response) = @_;
    $response->header('Cache-Control' => 'no-store');
    # This page is static. Reading it directly avoids serving a compiled
    # Template Toolkit page from an older installed plugin ZIP.
    my $path = catfile(dirname(__FILE__), 'HTML', 'EN', split m{/}, $page);
    if (open my $fh, '<:raw', $path) {
        local $/;
        my $html = <$fh>;
        return \$html if defined $html;
    }
    $response->code(404);
    my $error = 'NatAmbio Alpha dashboard is missing.';
    return \$error;
}

sub shutdownPlugin {
    $active = 0;
    Slim::Utils::Timers::killTimers(undef, \&logIo);
    %ioSamples = ();
    unlink "$_.viewing" for keys %viewers;
    %viewers = ();
    if ($songOpenHook && Slim::Player::Song->can('open') == $songOpenHook) {
        no warnings 'redefine';
        *Slim::Player::Song::open = $originalSongOpen;
    }
    if ($convertHook && Slim::Player::TranscodingHelper->can('getConvertCommand2') == $convertHook) {
        no warnings 'redefine';
        *Slim::Player::TranscodingHelper::getConvertCommand2 = $originalConvert;
    }
    Slim::Control::Request::unsubscribe(\&clientConnected);
    Slim::Control::Request::unsubscribe(\&playbackStopped);
    Slim::Web::Pages->addPageLinks('plugins', { PLUGIN_NATAMBIO_ALPHA => undef });
}

sub clientConnected { configurePlayer($_[0]->client) }
sub playbackStopped {
    my $client = $_[0]->client or return;
    my $base = statePath($client) or return;
    return unless -d $root && $ready && settings($client)->{enabled};
    ++$epoch{$base};
    unlink "$base.history", "$base.telemetry";
    for my $stream (@{delete($streams{$base}) || []}) {
        unlink "$base.$stream.timeline", "$base.$stream.rendering";
    }
    writeSettings($client, $base);
}

sub statePath {
    my $client = shift or return;
    my $id = lc($client->id);
    return unless $id =~ /\A[\da-f]{2}(?::[\da-f]{2}){5}\z/;
    $id =~ tr/:/-/;
    return catfile($root, $id);
}

sub settings {
    my $client = shift;
    my $cp = $prefs->client($client);
    my %settings;
    for my $key (keys %controls) {
        my $value = $cp->get($key);
        $settings{$key} = defined $value ? $value + 0 : $controls{$key}[0];
    }
    return \%settings;
}

sub writeSettings {
    my ($client, $base) = @_;
    my $settings = settings($client);
    my $contents = "epoch " . ($epoch{$base} //= int(time() * 1000)) . "\n"
        . "revision " . ($revision{$base} || 0) . "\n"
        . join('', map { "$_ $settings->{$_}\n" } sort keys %$settings);
    if (open my $existing, '<', "$base.settings") {
        local $/;
        my $current = <$existing>;
        return 1 if defined $current && $current eq $contents;
    }
    my ($fh, $tmp) = eval { tempfile('settings-XXXXXX', DIR => $root, UNLINK => 0) };
    return unless $fh;
    my $written = print {$fh} $contents;
    return 1 if close($fh) && $written && rename($tmp, "$base.settings");
    unlink $tmp;
    return;
}

sub shellQuote {
    my $value = shift;
    $value =~ s/'/'"'"'/g;
    return "'$value'";
}

sub routingEnabled {
    my $client = shift;
    return $active && $ready && $client && statePath($client) && settings($client)->{enabled};
}

sub configurePlayer {
    my $client = shift;
    writeSettings($client, statePath($client)) if routingEnabled($client);
}

sub installRouting {
    $originalSongOpen = Slim::Player::Song->can('open');
    $originalConvert = Slim::Player::TranscodingHelper->can('getConvertCommand2');
    my $open = $originalSongOpen;
    my $convert = $originalConvert;

    $songOpenHook = sub {
        my $song = $_[0];
        my $client = $song->master;
        return $open->(@_) unless routingEnabled($client);

        # Lyrion creates a separate conversion command per song open, including
        # seeks and gapless prefetch. Scope our stream identifier to that call.
        my $stream = ++$streamSequence;
        local $opening = {
            stream => $stream, seek => ($song->seekdata || $song->startOffset) ? 1 : 0,
        };
        my @result = $open->(@_);
        if ($result[0] && $opening->{routed}) {
            $song->pluginData('natambioalpha.stream', $stream);
            my $base = statePath($client);
            my $entries = $streams{$base} ||= [];
            push @$entries, $stream;
            while (@$entries > 4) {
                my $expired = shift @$entries;
                unlink "$base.$expired.timeline", "$base.$expired.rendering";
            }
        } elsif ($result[0]) {
            $song->pluginData('natambioalpha.stream', undef);
            my $type = $opening->{type} // 'unknown';
            $log->warn('Playing without NatAmbio on ' . $client->id
                . ": no FLAC route for content type $type");
        }
        return wantarray ? @result : $result[-1];
    };

    # Every route Lyrion picks, including its seek checks, comes through this
    # function. Offering our rules here keeps them independent of the shared
    # conversion table, which other DSP plugins prune, and of the player's
    # preferred format order.
    $convertHook = sub {
        my ($song, $type, undef, undef, undef, $format) = @_;
        if (ref $song eq 'Slim::Player::Song' && !$format && routingEnabled($song->master)) {
            my $track = $song->currentTrack;
            $type ||= Slim::Music::Info::contentType($track);
            my $route = natAmbioRoute($convert, $song, $type, @_[2 .. 4], $_[6]);
            if ($opening) {
                $opening->{type} = $type;
                $opening->{routed} = $route ? 1 : 0;
            }
            return wantarray ? ($route, undef) : $route if $route;
            # Lyrion can unpack some remote streams, such as AAC in MP4, and asks
            # again with the inner type once the container type has no route.
            if ($opening && $track->can('processors')
                    && $type eq Slim::Music::Info::contentType($track)) {
                for my $inner (grep { $_ ne $type } keys %{$track->processors || {}}) {
                    return if natAmbioRoute($convert, $song, $inner, @_[2 .. 4], $_[6]);
                }
            }
        }
        return $convert->(@_);
    };
    no warnings 'redefine';
    *Slim::Player::Song::open = $songOpenHook;
    *Slim::Player::TranscodingHelper::getConvertCommand2 = $convertHook;
}

sub natAmbioRoute {
    my ($convert, $song, $type, $modes, $need, $want, $rate) = @_;
    my $client = $song->master;
    return unless grep { $_ eq 'flc' } Slim::Player::CapabilitiesHelper::supportedFormats($client);

    my $select = sub {
        return scalar $convert->($song, $type, $modes, [@{$need || []}], [@{$want || []}], 'flc', $rate);
    };
    if (my $decoder = $decoders{$type}) {
        my $key = "$type-flc-*-" . $client->id;
        my %caps = (
            ($decoder->{sox} ? (T => 'START=trim %s', U => 'START=trim %s =%u') : ()),
            (map { $_ => 'noArgs' } split //, $decoder->{modes}),
            %{$decoder->{caps} || {}},
            D => 'RESAMPLE=rate %d', E => { NOSTART => 'I' },
        );
        my $route;
        {
            local $Slim::Player::TranscodingHelper::commandTable{$key} =
                decodeCommand($song, $type, 'F');
            local $Slim::Player::TranscodingHelper::capabilities{$key} = \%caps;
            $route = $select->();
        }
        if ($route && $route->{profile} eq $key) {
            # Lyrion reads the capabilities again when it fills in the command.
            $route->{profile} = "natambioalpha-$type";
            $Slim::Player::TranscodingHelper::capabilities{$route->{profile}} = \%caps;
            my $mode = $route->{streamMode};
            $route->{command} = decodeCommand($song, $type, $mode, $route)
                . helperCommand($song, $type, $mode);
            return $route;
        }
    }

    # Formats that another plugin or Lyrion itself can convert to FLAC.
    my $route = $select->();
    return unless $route && $route->{command} ne '-';
    $route->{command} .= ' | [sox] -q -t flac - -t au -b 24 -c 2 -'
        . rateLimit($song, $type, $route) . helperCommand($song, $type, 'I');
    return $route;
}

# The DSP accepts up to 192 kHz. DSD and higher PCM rates are resampled first.
sub rateLimit {
    my ($song, $type, $route) = @_;
    my $rate = $song->currentTrack->samplerate || 0;
    if ($route && grep { $_ eq 'D' } @{$route->{usedCapabilities} || []}) {
        $rate = $route->{samplerateLimit};
        return ' $RESAMPLE$' if $rate <= MAX_DSP_RATE;
    } elsif ($rate <= MAX_DSP_RATE && $type !~ /\A(?:dsf|dff|wvpx)\z/) {
        return '';
    }
    return ' rate ' . ($rate % 11025 ? MAX_DSP_RATE : 176400);
}

sub decodeCommand {
    my ($song, $type, $mode, $route) = @_;
    my $decoder = $decoders{$type};
    my $trim = $decoder->{sox} && $mode eq 'F' ? ' $START$' : '';
    my $input;
    if ($decoder->{raw}) {
        my $track = $song->currentTrack;
        my $spotOn = $type ne 'pcm';
        $input = '[sox] -q -t raw --encoding signed-integer --bits $SAMPLESIZE$ --endian '
            . (!$spotOn && $track->endian ? 'big' : 'little')
            . ($spotOn ? ' -r 44100 -c 2 -' : ' -r $SAMPLERATE$ -c $CHANNELS$ $FILE$');
    } elsif ($decoder->{sox}) {
        # Live WAV and AIFF streams carry placeholder lengths in their headers.
        # Trust the header when the source is seekable, as trailing chunks may follow.
        my $handler = $song->currentTrackHandler;
        my $live = $mode eq 'I' && !($handler && $handler->can('canSeek')
            && $handler->canSeek($song->master, $song));
        $input = '[sox] -q ' . ($live ? '--ignore-length ' : '') . "-t $decoder->{sox} " . '$FILE$';
    } else {
        $input = "$decoder->{wav} | [sox] -q --ignore-length -t wav -";
    }
    return "$input -t au -b 24 -c 2 -$trim" . rateLimit($song, $type, $route);
}

sub helperCommand {
    my ($song, $type, $mode) = @_;
    my $stream = $opening ? $opening->{stream} : 0;
    my $seek = $mode eq 'F' ? ' $START$'
        : $song->seekdata || ($opening && $opening->{seek}) ? ' --seek' : '';
    # A stream can end before the length its header gives, for example after a seek.
    my $live = $mode eq 'F' ? '' : ' --live';
    my $output = $type eq 'sof' || $type eq 'soc' ? '-t flac -C 0 -b 16 -D -' : '-t flac -C 0 -';
    return ' | ' . shellQuote($helper) . ' ' . shellQuote(statePath($song->master))
        . "$seek$live --stream=$stream | [sox] -q -t au - $output";
}

sub timelineRecord {
    my ($fh, $index) = @_;
    return unless seek($fh, $index * 512, 0);
    return unless read($fh, my $raw, 512) == 512;
    my $record = eval { decode_json($raw) };
    return ref $record eq 'HASH' ? $record : undef;
}

sub renewViewer {
    my ($base) = @_;
    my $now = time();
    my $viewer = $viewers{$base};
    return $viewer->{session} if $viewer && $now < $viewer->{renew};
    my $session = $viewer && $now < $viewer->{expires} ? $viewer->{session} : ++$viewerSequence;
    my $expires = $now + VIEWER_LEASE_SECONDS;
    my ($fh, $tmp) = eval { tempfile('viewer-XXXXXX', DIR => $root, UNLINK => 0) };
    return unless $fh;
    print {$fh} "$session $expires\n";
    unless (close($fh) && rename($tmp, "$base.viewing")) {
        unlink $tmp;
        return;
    }
    $viewers{$base} = { session => $session, expires => $expires, renew => $now + 1 };
    return $session;
}

sub playbackTelemetry {
    my ($client, $base, $session) = @_;
    my $controller = $client->controller or return;
    return unless $controller->isPlaying(1) || $controller->isPaused;
    my $song = $controller->playingSong or return;
    my $stream = $song->pluginData('natambioalpha.stream') or return;
    return unless open my $fh, '<:raw', "$base.$stream.timeline";
    my $latest = timelineRecord($fh, 0) or return;
    return unless ($latest->{viewerSession} || 0) == $session;
    my $rate = $latest->{rate} or return;
    my $start = $song->startOffset || 0;
    my $elapsed = ($controller->playingSongElapsed || 0) - $start;
    my $frames = int(($elapsed > 0 ? $elapsed : 0) * $rate);
    my $interval = int(($rate + 29) / 30);
    my $slot = int($frames / $interval);
    $slot = $latest->{slot} if $slot > $latest->{slot};
    my $telemetry = timelineRecord($fh, 1 + ($slot % 5400));
    if ($telemetry && $telemetry->{frames} > $frames && $slot > 0) {
        --$slot;
        $telemetry = timelineRecord($fh, 1 + ($slot % 5400));
    }
    return unless $telemetry && $telemetry->{slot} == $slot
        && ($telemetry->{viewerSession} || 0) == $session && $telemetry->{frames} <= $frames;
    $telemetry->{bufferAhead} = $latest->{frames} > $frames ? ($latest->{frames} - $frames) / $rate : 0;
    $telemetry->{settingsPending} = ($revision{$base} || 0) != $telemetry->{revision} ? 1 : 0;
    if (!$telemetry->{settingsPending} && $telemetry->{revision} && defined $telemetry->{appliedFrame}) {
        $telemetry->{settingsAppliedAt} = $start + $telemetry->{appliedFrame} / $rate;
    }
    # Cached dashboards from before playhead alignment expect a freshness field.
    $telemetry->{age} = 0;
    return $telemetry;
}

sub getState {
    my $request = shift;
    my $client = $request->client;
    my $base = $active && statePath($client);
    unless ($base) { $request->setStatusBadParams(); return; }
    my $settings = settings($client);
    $request->addResult('settings', $settings);
    $request->addResult('available', $ready);
    if ($ready && $settings->{enabled}) {
        my $song = $client->controller && $client->controller->playingSong;
        my $stream = $song && $song->pluginData('natambioalpha.stream');
        $request->addResult('rendering', 1) if $stream && -f "$base.$stream.rendering";
        my $session = renewViewer($base);
        my $telemetry = $session && playbackTelemetry($client, $base, $session);
        $request->addResult('telemetry', $telemetry) if $telemetry;
    }
    $request->setStatusDone();
}

# Linux counts the bytes each process causes to be sent to storage. Writes to
# tmpfs and pipes are not included, so this is the real load on the disk.
sub processStats {
    my ($pid) = @_;
    open my $stat, '<', "$proc/$pid/stat" or return;
    my ($name, $rest) = (<$stat> // '') =~ /\((.*)\)\s+(.*)/s or return;
    my @field = split ' ', $rest;
    return unless @field > 21;
    my %process = (
        pid => $pid + 0, name => $name, parent => $field[1] + 0,
        cpuSeconds => ($field[11] + $field[12]) / (POSIX::sysconf(POSIX::_SC_CLK_TCK()) || 100),
        memoryBytes => $field[21] * (POSIX::sysconf(POSIX::_SC_PAGESIZE()) || 4096),
    );
    if (open my $io, '<', "$proc/$pid/io") {
        while (<$io>) {
            $process{diskRead} = $1 + 0 if /\Aread_bytes:\s*(\d+)/;
            $process{diskWritten} = $1 + 0 if /\Awrite_bytes:\s*(\d+)/;
        }
    }
    return \%process;
}

# The player's helpers, with the decoders and encoders that share their pipelines.
sub pipelineStats {
    my ($base) = @_;
    opendir my $dir, $proc or return [];
    my @pids = grep { /\A\d+\z/ } readdir $dir;
    closedir $dir;
    my %pipelines;
    my %processes;
    for my $pid (@pids) {
        open my $fh, '<', "$proc/$pid/cmdline" or next;
        my $line = do { local $/; <$fh> } // '';
        my ($command, $state) = split /\0/, $line;
        next unless defined $state && $command eq $helper && $state eq $base;
        my $process = processStats($pid) or next;
        $processes{$pid} = $process;
        $pipelines{$process->{parent}} = 1 if $process->{parent} != $$;
    }
    if (%pipelines) {
        for my $pid (@pids) {
            my $process = $processes{$pid} || processStats($pid) or next;
            $processes{$pid} = $process if $pipelines{$pid} || $pipelines{$process->{parent}};
        }
    }
    return [map { $processes{$_} } sort { $a <=> $b } keys %processes];
}

sub ioStats {
    my ($base) = @_;
    my ($files, $bytes) = (0, 0);
    for my $file (glob "\Q$base\E.*") {
        my @stat = stat $file or next;
        ++$files;
        $bytes += ($stat[12] || 0) * 512;
    }
    return {
        runtimeDirectory => $root, runtimeInMemory => $inMemory,
        runtimeFiles => $files, runtimeBytes => $bytes,
        pipeline => pipelineStats($base), server => processStats($$),
    };
}

sub getIo {
    my $request = shift;
    my $base = $active && $ready && statePath($request->client);
    unless ($base) { $request->setStatusBadParams(); return; }
    my $stats = ioStats($base);
    $request->addResult($_, $stats->{$_}) for grep { defined $stats->{$_} } sort keys %$stats;
    $request->setStatusDone();
}

# Change since the last sample. A process that started since then counts in full.
sub ioChange {
    my ($previous, $field, @processes) = @_;
    my $total;
    for my $process (@processes) {
        next unless defined $process->{$field};
        my $before = $previous->{$process->{pid}};
        $total += $process->{$field} - ($before ? $before->{$field} // 0 : 0);
    }
    return $total;
}

# Set the plugin.natambioalpha log category to INFO to record this.
sub logIo {
    return unless $active;
    Slim::Utils::Timers::setTimer(undef, time() + IO_LOG_SECONDS, \&logIo);
    unless ($log->is_info) { %ioSamples = (); return; }
    for my $client (Slim::Player::Client::clients()) {
        next unless routingEnabled($client);
        my $base = statePath($client);
        my $stats = ioStats($base);
        my @pipeline = @{$stats->{pipeline}};
        unless (@pipeline) { delete $ioSamples{$base}; next; }
        my $server = $stats->{server};
        my $now = time();
        my $sample = $ioSamples{$base};
        $ioSamples{$base} = {
            time => $now, processes => { map { $_->{pid} => $_ } @pipeline, $server || () },
        };
        next unless $sample; # The first sample only sets the starting point.
        my $seconds = $now - $sample->{time};
        next unless $seconds > 0;
        my $kb = sub { defined $_[0] ? sprintf('%.1f KB', $_[0] / 1024) : 'unknown' };
        $log->info(sprintf
            '%s last %.0f s: NatAmbio pipeline wrote %s to disk and used %.1f%% CPU; '
            . 'the Lyrion server process wrote %s to disk; %d runtime files use %s in %s',
            $client->id, $seconds,
            $kb->(ioChange($sample->{processes}, 'diskWritten', @pipeline)),
            100 * (ioChange($sample->{processes}, 'cpuSeconds', @pipeline) || 0) / $seconds,
            $kb->(ioChange($sample->{processes}, 'diskWritten', $server || ())),
            $stats->{runtimeFiles}, $kb->($stats->{runtimeBytes}),
            $inMemory ? 'memory' : "$root on disk");
    }
}

sub refreshPlayback {
    my ($client, $base) = @_;
    return if $client->isSynced;
    my $controller = $client->controller or return;
    my $buffering = $controller->buffering;
    return unless $controller->isPlaying(1) || $controller->isPaused
        || ($buffering && ($controller->isStreaming || $controller->isStreamout));
    my $song = $controller->playingSong or return;
    my $stream = $song->pluginData('natambioalpha.stream') or return;
    # Wait until the helper confirms that it is processing this stream.
    return unless -f "$base.$stream.rendering";
    my $duration = $song->duration;
    return unless $duration && $song->canSeek;
    my $position = $buffering ? ($song->startOffset || 0) : $controller->playingSongElapsed;
    return unless defined $position && $position >= 0 && $position < $duration;

    # Lyrion closes the old stream and clears queued audio as part of a seek.
    $controller->jumpToTime($position);
}

sub setControl {
    my $request = shift;
    my $client = $request->client;
    my $base = $active && statePath($client);
    my $key = $request->getParam('_key');
    my $value = $request->getParam('_value');
    unless ($base && $ready && defined $key && exists $controls{$key}
            && defined $value && $value =~ /\A-?\d{1,4}(?:\.\d{1,3})?\z/
            && $value >= $controls{$key}[1] && $value <= $controls{$key}[2]) {
        $request->setStatusBadParams();
        return;
    }
    my $cp = $prefs->client($client);
    my $previous = $cp->get($key);
    my $changed = $value != ($previous // $controls{$key}[0]);
    my $audioChanged = $changed && $liveAudioControl{$key};
    my $historyChanged = $changed && ($key eq 'enabled' || $key eq 'reset');
    my $previousEpoch = $epoch{$base};
    ++$revision{$base} if $audioChanged;
    ++$epoch{$base} if $historyChanged;
    $cp->set($key, $value + 0) if $changed;
    unless (writeSettings($client, $base)) {
        --$revision{$base} if $audioChanged;
        $epoch{$base} = $previousEpoch;
        $cp->set($key, $previous) if $changed;
        $request->setStatusBadConfig();
        return;
    }
    unlink "$base.history", "$base.telemetry" if $historyChanged;
    if ($key eq 'enabled' && !$value) {
        delete $viewers{$base};
        unlink "$base.viewing";
    }
    refreshPlayback($client, $base) if $audioChanged && settings($client)->{enabled};
    $request->setStatusDone();
}

1;
