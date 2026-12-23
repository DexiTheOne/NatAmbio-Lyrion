#!/usr/bin/env perl
# Checks NatAmbio's stream routing against Lyrion's own TranscodingHelper.
# Usage: routing.pl LMS_ROOT HELPER [BIN_DIR [MEDIA_DIR]]
# LMS_ROOT is a slimserver checkout. With BIN_DIR, or with SoX on the path, the
# generated pipelines are run on generated audio and any files in MEDIA_DIR.
use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);

my ($lms, $helper, $bin, $media) = @ARGV;
die "Usage: $0 LMS_ROOT HELPER [BIN_DIR [MEDIA_DIR]]\n" unless $helper && -x $helper;
my $root = dirname(dirname(abs_path(__FILE__)));
my $tmp = tempdir(CLEANUP => 1);
my $mac = '80:0a:80:00:00:01';
our (%clientPrefs, %serverPrefs, @formats, $maxRate, @warnings, @infos, $logInfo, %dispatch, @timers);
@formats = qw(pcm wav aif flc mp3 ogg aac);
%clientPrefs = (enabled => 1);
%serverPrefs = (disabledformats => [], prioritizeNative => 1);

BEGIN {
    package main;
    no strict 'refs';
    *{"main::$_"} = sub () { 0 } for qw(INFOLOG DEBUGLOG ISWINDOWS);
    $INC{"$_.pm"} = 1 for qw(
        Slim/Plugin/Base Slim/Control/Request Slim/Player/CapabilitiesHelper Slim/Player/Client
        Slim/Player/Song Slim/Player/Sync Slim/Music/Info Slim/Utils/Log Slim/Utils/Misc
        Slim/Utils/OSDetect Slim/Utils/Prefs Slim/Utils/DateTime Slim/Web/Pages JSON/XS
        Slim/Utils/Unicode Slim/Utils/Timers
    );
    package Slim::Plugin::Base; sub initPlugin {}
    package Slim::Control::Request; sub subscribe {} sub unsubscribe {} sub addDispatch { $main::dispatch{"@{$_[0]}"} = $_[1][3] }
    package TestRequest; sub client { bless {}, 'TestClient' } sub addResult { $_[0]{$_[1]} = $_[2] }
    sub setStatusDone { $_[0]{status} = 'done' } sub setStatusBadParams { $_[0]{status} = 'bad' }
    package Slim::Utils::Timers; sub setTimer { push @main::timers, $_[2] } sub killTimers { @main::timers = () }
    package Slim::Web::Pages; sub addPageLinks {} sub addPageFunction {}
    package JSON::XS; sub import { *{caller() . '::decode_json'} = sub { {} } }
    package Slim::Utils::Log; sub import { *{caller() . '::logger'} = sub { bless {} } }
    sub addLogCategory { bless {} } sub warn { push @main::warnings, $_[1] }
    sub is_info { $main::logInfo } sub is_debug { 0 } sub info { push @main::infos, $_[1] } sub debug {} sub error { die $_[1] }
    package Slim::Utils::Misc; sub findbin {
        for my $dir (grep { defined } $bin, split /:/, $ENV{PATH}) {
            return "$dir/$_[0]" if -x "$dir/$_[0]";
        }
        # Selection does not depend on which decoders this machine has.
        return "/missing/$_[0]";
    }
    package Slim::Utils::OSDetect; sub dirsFor { $_[0] eq 'cache' || $_[1] && $_[1] eq 'cache' ? $tmp : $lms }
    package Slim::Utils::Prefs; sub import { *{caller() . '::preferences'} = sub { bless { ns => $_[0] } } }
    sub client { bless { ns => $_[0]{ns}, client => 1 } }
    sub get { ($_[0]{client} ? \%main::clientPrefs : \%main::serverPrefs)->{$_[1]} } sub set {}
    package Slim::Utils::PluginManager; sub dirsFor { () }
    package Slim::Utils::DateTime; sub fracSecToMinSec { sprintf '%d:%05.2f', int($_[0] / 60), $_[0] - 60 * int($_[0] / 60) }
    package Slim::Music::Info; sub contentType { $_[0]{type} }
    package Slim::Player::CapabilitiesHelper; sub supportedFormats { @main::formats }
    sub samplerateLimit { my $r = $_[0]->currentTrack->samplerate; $main::maxRate && $r && $r > $main::maxRate ? $main::maxRate : undef }
    package Slim::Player::Client; sub clients { bless {}, 'TestClient' }
    package TestClient; sub id { $mac } sub model { 'squeezelite' } sub name { 'Test' }
    sub formats { @main::formats } sub syncGroupActiveMembers { $_[0] }
    package TestTrack; sub processors { $_[0]{processors} || {} } sub DESTROY {} sub AUTOLOAD { our $AUTOLOAD =~ /(\w+)\z/; $_[0]{$1} }
    package TestHandler; sub canSeek { $_[2]->currentTrack->{seekable} }
    package Slim::Player::Song;
    sub currentTrack { $_[0]{track} } sub master { bless {}, 'TestClient' }
    sub currentTrackHandler { 'TestHandler' } sub seekdata { $_[0]{seek} } sub startOffset { 0 }
    sub pluginData { @_ > 2 ? $_[0]{data}{$_[1]} = $_[2] : $_[0]{data}{$_[1]} }
    # The parts of Song::open that choose and build the command.
    sub open {
        my $self = shift;
        my $t = $self->{track};
        my $seeks = $self->{seek} && !$t->{remote};
        my $r;
        for my $type ($t->{type}, grep { $_ ne $t->{type} } keys %{$t->processors}) {
            ($r) = Slim::Player::TranscodingHelper::getConvertCommand2($self, $type,
                [$seeks ? () : 'I', $t->{remote} ? 'R' : 'F'], [], [$seeks ? 'T' : ()]);
            last if $r;
        }
        $self->{route} = $r or return;
        $r->{start} = $self->{seek} if $seeks;
        # Lyrion lists I first; a local file has no handler socket in this harness.
        $self->{command} = Slim::Player::TranscodingHelper::tokenizeConvertCommand2(
            $r, $r->{streamMode} eq 'I' ? '-' : $t->{path}, $t->{url}, 1, 5);
        return 1;
    }
    package main;
}
{ no warnings "once"; *Slim::Utils::Prefs::maxRate = sub { 0 }; }
unshift @INC, $lms;
require Slim::Player::TranscodingHelper;
Slim::Player::TranscodingHelper::loadConversionTables();

make_path("$tmp/Plugins/NatAmbioAlpha/Bin");
copy("$root/plugin/Plugin.pm", "$tmp/Plugins/NatAmbioAlpha/Plugin.pm") or die $!;
copy($helper, "$tmp/Plugins/NatAmbioAlpha/Bin/natambio-alpha") or die $!;
chmod 0755, "$tmp/Plugins/NatAmbioAlpha/Bin/natambio-alpha";
unshift @INC, $tmp;
require Plugins::NatAmbioAlpha::Plugin;
my %originals = map { $_ => \&{"Slim::Player::$_"} } qw(Song::open TranscodingHelper::getConvertCommand2);
Plugins::NatAmbioAlpha::Plugin->initPlugin;

my ($checks, $failed) = (0, 0);
sub ok { my ($ok, $name) = @_; ++$checks; return 1 if $ok; ++$failed; print "FAIL $name\n"; return }
sub song {
    my ($type, %t) = @_;
    my $seek = delete $t{seek};
    return bless { seek => $seek, track => bless { type => $type, remote => 1, samplerate => 44100,
        samplesize => 16, channels => 2, url => "test://host/stream", path => '/music/a file', %t }, 'TestTrack' },
        'Slim::Player::Song';
}
sub routed { my $s = shift; return $s->open && $s->{command} =~ /natambio-alpha'.*-t flac -C 0/ && $s->{route}{streamformat} eq 'flc' }

# SqueezeDSP deletes every other plugin's rules and Lyrion's own whenever a player
# connects, then adds MP3 or FLAC rules for each player.
sub squeezeDSP {
    my $table = \%Slim::Player::TranscodingHelper::commandTable;
    my $caps = \%Slim::Player::TranscodingHelper::capabilities;
    for (keys %$table) {
        delete $table->{$_}, delete $caps->{$_}
            if /\A(?:aac|aif|alc|alcx|ape|dsf|dff|flc|mp3|mp4|mp4x|mpc|ogg|ogf|ops|wav|wma|wmal|wmap|wvp)-(\w+)-/
                && ($table->{$_} eq '-' || $1 =~ /flc|mp3|wav/);
    }
    for (qw(wav flc mp3 aac)) {
        $table->{"$_-mp3-*-$mac"} = '[SqueezeDSP] --input $FILE$ --formatout=MP3';
        $caps->{"$_-mp3-*-$mac"} = { I => 'noArgs', F => 'noArgs', D => 'noArgs', E => {} };
    }
}

my @stream = qw(flc wav aif mp3 ogg ops aac ogf pcm mpc wma wmal wmap son soc sof dsf dff);
my @file = qw(flc wav aif mp3 ogg ops aac ogf mp4 mp4x alc alcx wvp wvpx ape wma wmal wmap dsf dff);
for my $table ('stock', 'SqueezeDSP') {
    squeezeDSP() if $table eq 'SqueezeDSP';
    for my $order ([qw(pcm wav aif flc mp3 ogg aac)], [qw(flc mp3)], [qw(mp3 aac ogg flc)]) {
        @formats = @$order;
        ok(routed(song($_)), "$table: remote $_ with player formats @$order") for @stream;
        ok(routed(song($_, remote => 0)), "$table: local $_ with player formats @$order") for @file;
    }
    ok(!grep(/natambio/, values %Slim::Player::TranscodingHelper::commandTable), "$table: shared table is untouched");
}
@formats = qw(pcm flc);

my $s = song('flc', remote => 0, seek => 12.5);
ok(routed($s) && $s->{command} =~ /trim 12\.5 .*trim 12\.5/, "local seek: $s->{command}");
$s = song('mp3', remote => 1, seekable => 1, seek => { timeOffset => 9 });
ok(routed($s) && $s->{command} =~ /--seek --live/ && $s->{command} !~ /ignore-length/, "remote seek: $s->{command}");
$s = song('wav');
ok(routed($s) && $s->{command} =~ /--ignore-length -t wav - /, "AirPlay WAV: $s->{command}");
ok($s->pluginData('natambioalpha.stream'), 'stream identifier is recorded');
$s = song('flc', remote => 0, url => 'file:///a.flac#10-20');
ok(routed($s) && $s->{command} =~ /trim 10 =20/, "cue sheet: $s->{command}");
for ([384000, 0, 'rate 192000'], [352800, 0, 'rate 176400'], [384000, 96000, 'rate 96000'], [384000, 384000, 'rate 192000'], [96000, 48000, 'rate 48000']) {
    (my $rate, $maxRate, my $want) = @$_;
    $s = song('flc', samplerate => $rate);
    my @rates = routed($s) ? $s->{command} =~ /(rate \d+)/g : ();
    ok("@rates" eq $want, "$rate Hz with player limit $maxRate: @rates");
}
$maxRate = 0;

# Remote MP4 plays as AAC even when the player could take the container itself.
$Slim::Player::TranscodingHelper::commandTable{'mp4-aac-*-*'} = '-';
$Slim::Player::TranscodingHelper::capabilities{'mp4-aac-*-*'} = { I => 'noArgs', F => 'noArgs', E => {} };
@formats = qw(aac flc);
$s = song('mp4', processors => { aac => {} });
ok(routed($s) && $s->{command} =~ /faad" -q -w -f 1 - /, 'remote MP4: ' . ($s->{command} // ''));
$s = song('mp4');
ok($s->open && $s->{command} eq '-', 'remote MP4 without a parser plays natively');
@formats = qw(pcm flc);

# A plugin's own type is wrapped after its FLAC conversion.
$Slim::Player::TranscodingHelper::commandTable{'zzz-flc-*-*'} = '[flac] -cs $FILE$';
$Slim::Player::TranscodingHelper::capabilities{'zzz-flc-*-*'} = { I => 'noArgs', E => {} };
$s = song('zzz');
ok(routed($s) && $s->{command} =~ /flac" -cs - \| .*natambio/, "wrapped plugin type: " . ($s->{command} // ''));

# Leave other players, players without FLAC, and unknown formats to Lyrion.
@warnings = ();
$Slim::Player::TranscodingHelper::commandTable{'spdr-spdr-*-*'} //= '-';
@formats = qw(spdr flc);
$s = song('spdr');
ok($s->open && $s->{command} eq '-' && !$s->pluginData('natambioalpha.stream'), 'unroutable type plays natively');
ok("@warnings" =~ /spdr/, 'unroutable type is logged');
@formats = qw(mp3);
$s = song('mp3');
ok($s->open && $s->{command} !~ /natambio/, 'player without FLAC');
@formats = qw(flc mp3);
$clientPrefs{enabled} = 0;
$s = song('wav');
ok($s->open && $s->{command} =~ /SqueezeDSP/, 'routing switched off');
$clientPrefs{enabled} = 1;

# Disk accounting, against a made-up /proc with one pipeline and one unrelated process.
{
    my $proc = "$tmp/proc";
    my $process = sub {
        my ($pid, $parent, $name, $ticks, $written, @command) = @_;
        make_path("$proc/$pid");
        my %file = (stat => "$pid ($name) S $parent " . join(' ', (0) x 9, $ticks, 0, (0) x 8, 10, 0) . "\n",
            io => "rchar: 9\nwchar: 9\nread_bytes: 5\nwrite_bytes: $written\ncancelled_write_bytes: 0\n",
            cmdline => join("\0", @command, ''));
        for (keys %file) { open my $fh, '>', "$proc/$pid/$_" or die $!; print $fh $file{$_}; close $fh }
    };
    my $probe = song('wav');
    my ($exe, $base) = $probe->open && $probe->{command} =~ /'([^']+natambio-alpha)' '([^']+)'/ or die 'not routed';
    my $fill = sub {
        my ($helperWrites, $serverWrites, $ticks) = @_;
        $process->($$, 1, 'perl', 0, $serverWrites, 'slimserver.pl');
        $process->(900001, $$, 'sh', 0, 0, 'sh', '-c', "sox | '$exe' '$base' | sox");
        $process->(900002, 900001, 'sox', 0, 0, 'sox', '-q');
        $process->(900003, 900001, 'natambio-alpha', $ticks, $helperWrites, $exe, $base, '--live');
        $process->(900004, 1, 'other (x) y', 0, 777, 'other', $base);
    };
    no warnings 'once';
    local $Plugins::NatAmbioAlpha::Plugin::proc = $proc;
    $fill->(4096, 1000, 0);
    my $request = bless {}, 'TestRequest';
    $dispatch{'natambioalpha io ?'}->($request);
    ok($request->{status} eq 'done', 'io query completes');
    ok("@{[map { $_->{pid} } @{$request->{pipeline}}]}" eq '900001 900002 900003', 'io query finds the pipeline only');
    ok($request->{pipeline}[2]{diskWritten} == 4096 && $request->{server}{diskWritten} == 1000, 'io query reads disk writes');
    my $tick = \&Plugins::NatAmbioAlpha::Plugin::logIo;
    $tick->();
    ok(!@infos, 'nothing is logged at the default level');
    $logInfo = 1;
    $tick->();
    ok(!@infos, 'the first sample is a starting point');
    $fill->(4096 + 2048, 1000 + 10240, 50);
    select undef, undef, undef, .05;
    $tick->();
    ok(@infos == 1 && $infos[0] =~ /pipeline wrote 2\.0 KB .*server process wrote 10\.0 KB/, "io log: @infos");
    $logInfo = 0;
    ok(@timers > 1, 'the log timer repeats');
}

# On Linux, check a real pipeline: runtime files in tmpfs must cause no disk writes.
if (-r "/proc/$$/io") {
    my $probe = song('wav');
    my ($exe, $base) = $probe->open && $probe->{command} =~ /'([^']+natambio-alpha)' '([^']+)'/ or die 'not routed';
    my $pid = open my $in, '|-', "'$exe' '$base' --live --stream=1 >/dev/null" or die $!;
    binmode $in;
    { my $old = select $in; $| = 1; select $old }
    print {$in} pack('N6', 0x2e736e64, 24, 0xffffffff, 3, 44100, 2), "\1\2\3\4" x 441000;
    sleep 1;
    my $request = bless {}, 'TestRequest';
    $dispatch{'natambioalpha io ?'}->($request);
    my ($process) = grep { $_->{name} eq 'natambio-alpha' } @{$request->{pipeline}};
    ok($process && defined $process->{diskWritten} && $process->{cpuSeconds} > 0, 'real helper is measured');
    ok($process && !$process->{diskWritten}, 'helper writes nothing to disk') if $request->{runtimeInMemory};
    close $in;
}

# Run the pipelines. Bypass is bit-exact, so lossless formats must round trip.
my $sox = Slim::Utils::Misc::findbin('sox');
if (-x $sox) {
    my $probe = song('wav');
    my ($base) = $probe->open && $probe->{command} =~ /natambio-alpha' '([^']+)'/
        or die "WAV streams are not routed\n";
    open my $settings, '>', "$base.settings" or die $!;
    print $settings "bypass 1\nreset 1\n";
    close $settings;
    my $pcm = sub { my $x = `$_[0]`; $x };
    my $run = sub { my ($s, $in) = @_; $s->open or return ''; my $c = $s->{command};
        return $pcm->(($s->{route}{streamMode} eq 'I' ? "cat '$in' | " : '') . "$c 2>'$tmp/err' | '$sox' -q -t flac - -t raw -e signed -b 16 -D -") };
    system("'$sox' -q -n -r 44100 -c 2 -b 16 '$tmp/src.wav' synth 3 sine 440 sine 660 vol 0.4") == 0 or die 'sox';
    my $reference = $pcm->("'$sox' -q '$tmp/src.wav' -t raw -e signed -b 16 -");
    for ([wav => 'wav'], [flc => 'flac'], [aif => 'aiff'], [ogg => 'ogg'], [ops => 'opus'], [mp3 => 'mp3']) {
        my ($type, $ext) = @$_;
        my $file = "$tmp/src.$ext";
        if (!-f $file && system("'$sox' -q '$tmp/src.wav' '$file' 2>/dev/null")) { print "skip $type audio: SoX cannot encode it\n"; next }
        for my $remote (0, 1) {
            my $out = $run->(song($type, remote => $remote, path => $file), $file);
            my $exact = $type =~ /wav|flc|aif/ ? $out eq $reference : abs(length($out) - length($reference)) < 44100 && length $out;
            ok($exact, "$type audio, remote=$remote: " . length($out) . ' bytes');
        }
    }
    # ShairTunes2 sends an endless WAV whose header length means nothing.
    open my $in, '<:raw', "$tmp/src.wav" or die $!;
    my $wav = do { local $/; <$in> };
    for my $length (0, 44, 0x7fffffff, 0xffffffff) {
        open my $live, '>:raw', "$tmp/live.wav" or die $!;
        my $at = index($wav, 'data');
        print {$live} substr($wav, 0, $at + 4), pack('V', $length), substr($wav, $at + 8);
        close $live;
        ok($run->(song('wav'), "$tmp/live.wav") eq $reference, sprintf 'live WAV with header length %#x', $length);
    }
    open my $raw, '>:raw', "$tmp/src.raw" or die $!; print {$raw} $reference; close $raw;
    ok($run->(song($_), "$tmp/src.raw") eq $reference, "$_ raw audio") for qw(sof soc pcm);
    # A stream that stops early still delivers everything it sent.
    open my $cut, '>:raw', "$tmp/cut.wav" or die $!; print {$cut} substr($wav, 0, 200_044); close $cut;
    ok(length($run->(song('wav', seekable => 1), "$tmp/cut.wav")) == 200_000, 'shortened stream');
    system("'$sox' -q '$tmp/src.wav' -r 384000 -b 24 '$tmp/hi.flac'");
    ok(abs(length($run->(song('flc', samplerate => 384000), "$tmp/hi.flac")) - 3 * 192000 * 4) < 64, '384 kHz FLAC');
    if ($media) {
        for my $file (glob "$media/*") {
            my ($type, $rate) = $file =~ m{/(\w+)-(\d+)\.\w+\z} or next;
            for my $remote (0, 1) {
                next if $remote && !grep { $_ eq $type } @stream;
                my $out = $run->(song($type, remote => $remote, path => $file, samplerate => $rate), $file);
                ok(length $out > 300_000, "$type media, remote=$remote: " . length($out) . ' bytes');
            }
        }
    }
} else {
    print "SoX is unavailable: pipelines were not run\n";
}
Plugins::NatAmbioAlpha::Plugin->shutdownPlugin;
ok(!@timers, 'the log timer is stopped');
ok(\&{"Slim::Player::$_"} == $originals{$_}, "$_ is restored") for keys %originals;
print "$checks checks, $failed failed\n";
exit($failed ? 1 : 0);
