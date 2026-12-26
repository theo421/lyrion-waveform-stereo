package Plugins::WaveformStereo::Plugin;

# WaveformStereo: the waveform of every track in the local library measured in stereo, at the file's own sample
# rate, in the background, next to the Waveform (or WaveformTigo) plugin. Based on Waveform by nas963.
#
# One pass over the decoded stereo PCM (Stereo.pm) measures the dynamic range (DR.pm, the DR Meter algorithm)
# and, per point, the peak (from all samples) and the RMS of the left and the right channel and their
# correlation (Levels.pm). There is no mono mix, low-pass or lower sample rate as for the waveform of Waveform,
# so the peaks and the dynamics are not too low. The results are kept in <cachedir>/waveform-stereo.db.
# This plugin does not change Material: WaveformTigo asks for these waveforms (wavestereo get) when they are there.
# Computed in separate low priority processes (nice, ionice) with the LMS sox; the audio is not touched.
#
# CLI (JSON-RPC):
#   wavestereo get url:<url> | track_id:<id> -> points, peak[], rms[] (0..1000; the louder channel's peak, the RMS of
#                                              both channels), peak_l[], peak_r[], rms_l[], rms_r[] (0..1000), corr[]
#                                              (correlation of L and R, 0..1000 for -1..1), stereo (1), loud (average
#                                              dBFS)[, album_loud, album_crest [10%, 90%] (when every track of the
#                                              album has a waveform)][, dr, dr_peak (dBFS), album_dr (when every track
#                                              of the album is measured)], or error:not_ready
#   wavestereo status                        -> done, failed, total, dr, scan, running, jobs, halted
#                                              (halted: background scan paused after many failures, see Worker)
#   wavestereo ready <url>                   (notification when a waveform is stored)
#
# prefs plugin.wavestereo: scan  1 = scan the library in the background
#                          jobs  0 = automatic (half the cores), otherwise the number of jobs at the same time

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use feature 'state';

use File::Path ();
use List::Util ();
use File::Spec ();
use Scalar::Util ();
use Time::HiRes ();

use Slim::Control::Request;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::WaveformStereo::Command;
use Plugins::WaveformStereo::Runner;
use Plugins::WaveformStereo::Store;
use Plugins::WaveformStereo::Worker;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.wavestereo',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_WAVESTEREO',
});

my $prefs = preferences('plugin.wavestereo');

# Root for the helper process's -I: the folder that holds Plugins/WaveformStereo.
my $PLUGIN_ROOT = do {
	my $f = File::Spec->rel2abs($INC{'Plugins/WaveformStereo/Plugin.pm'} // __FILE__);
	$f =~ s{/Plugins/WaveformStereo/Plugin\.pm\z}{};
	$f;
};

my ($STORE, $WORKER, $SOX, $TMP, %DEC);
my %TIMERS;

sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);

	$prefs->init({ scan => 1, jobs => 1 });

	if (main::WEBUI) {
		require Plugins::WaveformStereo::Settings;
		Plugins::WaveformStereo::Settings->new;
	}

	my $cache = preferences('server')->get('cachedir');
	$TMP = File::Spec->catdir($cache, 'waveform-stereo-tmp');
	File::Path::mkpath($TMP) unless -d $TMP;
	unlink glob("$TMP/job-*"), File::Spec->catfile($TMP, 'last-error.log');    # last-error.log: up to 0.5
	$STORE = eval { Plugins::WaveformStereo::Store->new(File::Spec->catfile($cache, 'waveform-stereo.db')) };
	if (!$STORE) {
		$log->error("waveform database: $@");
		return;
	}
	$SOX = Slim::Utils::Misc::findbin('sox');
	$log->error('sox not found: no waveforms are computed') unless $SOX;
	for my $p (qw(faad mac wvunpack)) {
		my $bin = Slim::Utils::Misc::findbin($p);
		if ($bin) { $DEC{$p} = $bin } else { $log->warn("$p not found: those formats are skipped") }
	}

	if (my $flac = _flac14()) { $DEC{flac} = $flac; $log->info("32-bit FLAC: $flac") }
	else { $log->warn('no flac 1.4 or newer: 32-bit FLAC files are skipped (the sox in LMS cannot read them)') }


	my @nice = ('nice', '-n', '15');
	push @nice, 'ionice', '-c3' if Slim::Utils::Misc::findbin('ionice') || -x '/usr/bin/ionice';
	my $perl = defined $^X && -x $^X ? $^X : '/usr/bin/perl';

	# Windows: fork there is a thread inside the server process, and there is no /bin/sh, so nothing is computed
	if (_windows()) {
		$log->error('Waveform does not compute waveforms on Windows: it runs sox in separate processes (fork and /bin/sh), '
			. 'which Windows does not have. The plugin stays idle.');
	}

	$WORKER = _windows() ? undef : Plugins::WaveformStereo::Worker->new(
		store   => $STORE,
		tmpdir  => $TMP,
		scan    => $prefs->get('scan') && $SOX ? 1 : 0,
		jobs    => jobs(),
		spawn   => sub {
			my (%a) = @_;
			return undef unless $SOX;
			my $cb = $a{on_exit};
			my $err = "$a{out}.err";
			$log->info("waveform: $a{cmd}");
			return Plugins::WaveformStereo::Runner->spawn(cmd => $a{cmd}, timer => \&_timer, errfile => $err, on_exit => sub {
				my ($st) = @_;
				my $e;
				if (-s $err && open my $fh, '<', $err) {
					local $/;
					$e = substr(<$fh> // '', 0, 500);
					$log->info("sox/perl: $e");
				}
				unlink $err;
				$cb->($st, $e);    # Worker: the error text is logged when the track fails (_on_fail)
			});
		},
		command => sub {
			my ($it, $out) = @_;
			Plugins::WaveformStereo::Command::build(item => $it, out => $out, sox => $SOX, perl => $perl, root => $PLUGIN_ROOT,
				nice => \@nice, decoders => \%DEC);
		},
		library      => \&_library,
		timer        => \&_timer,
		cancel_timer => \&_cancel_timer,
		on_ready     => \&_ready,
		on_fail      => \&_on_fail,
		on_halt      => \&_on_halt,
		paused       => sub { Slim::Music::Import->stillScanning ? 1 : 0 },
		on_scan_done => \&_prune,
	);

	Slim::Control::Request::addDispatch([ 'wavestereo', 'get' ],    [ 0, 1, 1, \&_cli_get ]);
	Slim::Control::Request::addDispatch([ 'wavestereo', 'status' ], [ 0, 1, 0, \&_cli_status ]);
	Slim::Control::Request::addDispatch([ 'wavestereo', 'ready', '_url' ], [ 0, 0, 0, undef ]);

	Slim::Control::Request::subscribe(\&_on_newsong, [ ['playlist'], ['newsong'] ]);
	Slim::Control::Request::subscribe(\&_on_rescan,  [ ['rescan'], ['done'] ]);

	# the first step only once LMS has settled after the start
	_timer(30, sub { $WORKER->rescan if $WORKER });
}

sub shutdownPlugin {
	Slim::Control::Request::unsubscribe(\&_on_newsong);
	Slim::Control::Request::unsubscribe(\&_on_rescan);
	$WORKER->stop if $WORKER;
	Slim::Utils::Timers::killSpecific($_) for values %TIMERS;
	%TIMERS = ();
	$STORE->close if $STORE;
	undef $WORKER;
	undef $STORE;
}

sub getDisplayName { 'PLUGIN_WAVESTEREO' }

# ---------------------------------------------------------------- cores

# number of cores (Linux: /proc/cpuinfo, macOS: sysctl)
sub cores {
	state $n;
	return $n if $n;
	if (open my $fh, '<', '/proc/cpuinfo') {
		$n = grep { /^processor\s*:/ } <$fh>;
		close $fh;
	}
	if (!$n) {
		my $s = eval { `sysctl -n hw.ncpu 2>/dev/null` } // '';
		$n = $s =~ /^(\d+)/ ? $1 : 0;
	}
	$n ||= 1;
	return $n;
}

# jobs at the same time: the setting, or automatically half the cores (at least 1)
sub jobs {
	my $j = $prefs->get('jobs') || 0;
	return $j > 0 ? $j : List::Util::max(1, int(cores() / 2));
}

sub set_jobs { $WORKER->set_jobs(jobs()) if $WORKER }

# flac 1.4 or newer (reads 32-bit FLAC; the one in LMS Bin is older), or undef
sub _flac14 {
	my %seen;
	for my $f (grep { $_ && -x $_ && !$seen{$_}++ } '/usr/bin/flac', '/usr/local/bin/flac', Slim::Utils::Misc::findbin('flac')) {
		my $out = eval { `'$f' --version 2>/dev/null` } // '';
		my ($maj, $min) = $out =~ /flac (\d+)\.(\d+)/;
		return $f if defined $min && ($maj > 1 || $min >= 4);
	}
	return undef;
}

# ---------------------------------------------------------------- timers

sub _timer {
	my ($secs, $cb) = @_;
	my $h;
	$h = Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + $secs, sub {
		delete $TIMERS{$h};
		$cb->();
	});
	$TIMERS{$h} = $h;
	return $h;
}

sub _cancel_timer {
	my ($h) = @_;
	return unless $h && delete $TIMERS{$h};
	Slim::Utils::Timers::killSpecific($h);
	return;
}

# ---------------------------------------------------------------- library

sub _types {
	my ($pass) = @_;
	return grep { !defined $pass || $Plugins::WaveformStereo::Command::TYPES{$_} == $pass } Plugins::WaveformStereo::Command::types(\%DEC);
}

sub _library {
	my ($pass, $after, $limit) = @_;
	my @types = _types($pass);
	my $rows = eval {
		Slim::Schema->dbh->selectall_arrayref(
			'SELECT id, url, timestamp, filesize, content_type, samplesize FROM tracks WHERE remote = 0 AND audio = 1 AND id > ? AND content_type IN ('
			. join(',', ('?') x @types) . ') ORDER BY id LIMIT ?', { Slice => {} }, $after, @types, $limit);
	};
	if (!$rows) { $log->warn("library query: $@") if $@; return [] }
	return [ map {
		Plugins::WaveformStereo::Command::item(url => $_->{url}, mtime => $_->{timestamp}, size => $_->{filesize},
			id => $_->{id}, type => $_->{content_type}, bits => $_->{samplesize}) || { id => $_->{id}, skip => 1 }
	} @$rows ];
}

# _prune(): after a full background scan, deletes the rows of local files that are no longer in the library, so
# "done" is not larger than the library total (a track removed and added again under a new name, forum #27)
sub _prune {
	return if !$STORE || Slim::Music::Import->stillScanning;
	my $urls = eval { Slim::Schema->dbh->selectcol_arrayref('SELECT url FROM tracks WHERE remote = 0 AND audio = 1') };
	return unless $urls && @$urls;
	my %lib;
	@lib{@$urls} = ();
	undef $urls;
	my $n = eval { $STORE->prune(\%lib) } // 0;
	if ($n > 0) { $log->info("removed $n waveforms of files that are no longer in the library") }
	elsif ($n < 0) { $log->warn('many waveforms belong to files that are not in the library; they are kept (is a music disk missing?)') }
	return;
}

sub library_total {
	my @types = _types();
	my ($n) = eval {
		Slim::Schema->dbh->selectrow_array('SELECT COUNT(*) FROM tracks WHERE remote = 0 AND audio = 1 AND content_type IN ('
			. join(',', ('?') x @types) . ')', undef, @types);
	};
	return $n // 0;
}

# _item_for_url($url) -> $item for the Worker (from the library, or from the file itself if the library does not have it)
sub _item_for_url {
	my ($url) = @_;
	return undef unless defined $url && $url =~ m{^file://};
	my $r = eval {
		Slim::Schema->dbh->selectrow_hashref('SELECT id, url, timestamp, filesize, content_type, samplesize, remote FROM tracks WHERE url = ?', undef, $url);
	};
	my $it;
	if ($r && !$r->{remote}) {
		$it = Plugins::WaveformStereo::Command::item(url => $url, mtime => $r->{timestamp}, size => $r->{filesize}, type => $r->{content_type},
			bits => $r->{samplesize});
	}
	elsif (my $p = Plugins::WaveformStereo::Command::parse_url($url)) {
		my @st = stat $p->{file} or return undef;
		$it = Plugins::WaveformStereo::Command::item(url => $url, mtime => $st[9], size => $st[7]);
	}
	return undef unless $it;
	my $dec = $Plugins::WaveformStereo::Command::DECODER{ $it->{type} };
	return $dec && !$DEC{$dec} ? undef : $it;
}

# album DR: when every track of the album the track belongs to is measured
sub _album_dr {
	my ($url) = @_;
	my $urls = eval {
		Slim::Schema->dbh->selectcol_arrayref('SELECT url FROM tracks WHERE audio = 1 AND remote = 0 AND album = '
			. '(SELECT album FROM tracks WHERE url = ?)', undef, $url);
	};
	return undef unless $urls && @$urls;
	my $dr = $STORE->drs(@$urls);
	return undef unless keys %$dr == @$urls;
	return Plugins::WaveformStereo::Store::album_dr(values %$dr);
}

# album_levels($url) -> (the average level of the album, weighted by the length of the tracks, [the 10% and 90% of
# the dynamics of all its points]); only when every track of the album has a waveform
sub _album_levels {
	my ($url) = @_;
	my $rows = eval {
		Slim::Schema->dbh->selectall_arrayref('SELECT url, secs FROM tracks WHERE audio = 1 AND remote = 0 AND album = '
			. '(SELECT album FROM tracks WHERE url = ?)', undef, $url);
	};
	return unless $rows && @$rows;
	my (@t, @crest);
	for my $r (@$rows) {
		my $w = $STORE->get($r->[0]) or return;
		push @t, [ Plugins::WaveformStereo::Store::loudness($w->{rms}), $r->[1] ];
		push @crest, Plugins::WaveformStereo::Store::crest($w->{peak}, $w->{rms});
	}
	return (Plugins::WaveformStereo::Store::album_loudness(@t), Plugins::WaveformStereo::Store::crest_range(@crest));
}

sub _track_url {
	my ($request) = @_;
	my $url = $request->getParam('url');
	return $url if defined $url && length $url;
	my $id = $request->getParam('track_id');
	return undef unless defined $id && $id =~ /^\d+\z/;
	my ($u) = eval { Slim::Schema->dbh->selectrow_array('SELECT url FROM tracks WHERE id = ?', undef, $id) };
	return $u;
}

# ---------------------------------------------------------------- CLI

sub _cli_get {
	my ($request) = @_;
	my $url = _track_url($request);
	my $item = $WORKER ? _item_for_url($url) : undef;
	my $w = $STORE && defined $url ? $STORE->get($url) : undef;
	$WORKER->want($item) if $item;    # no waveform, or the file has changed since
	if ($w) {
		$request->addResult(ok => 1);
		$request->addResult(points => $w->{points});
		$request->addResult(peak => $w->{peak});
		$request->addResult(rms => $w->{rms});
		$request->addResult($_ => $w->{$_}) for grep { $w->{$_} } qw(peak_l peak_r rms_l rms_r corr);
		$request->addResult(stereo => $w->{peak_l} ? 1 : 0);
		my $loud = Plugins::WaveformStereo::Store::loudness($w->{rms});
		if (defined $loud) {
			$request->addResult(loud => sprintf('%.1f', $loud) + 0);
			my ($a, $c) = _album_levels($url);
			$request->addResult(album_loud => sprintf('%.1f', $a) + 0) if defined $a;
			$request->addResult(album_crest => [ map { sprintf('%.1f', $_) + 0 } @$c ]) if $c;
		}
		if (defined $w->{dr}) {
			$request->addResult(dr => $w->{dr});
			$request->addResult(dr_peak => $w->{dr_peak}) if defined $w->{dr_peak};
			my $a = _album_dr($url);
			$request->addResult(album_dr => $a) if defined $a;
		}
	}
	else {
		$request->addResult(error => $item ? 'not_ready' : 'unsupported');
	}
	$request->setStatusDone;
}

sub _cli_status {
	my ($request) = @_;
	my $c = $STORE ? $STORE->counts : { ok => 0, failed => 0 };
	my $s = $WORKER ? $WORKER->status : {};
	$request->addResult(done => $c->{ok});
	$request->addResult(failed => $c->{failed});
	$request->addResult(total => library_total());
	$request->addResult(dr => $c->{dr});
	$request->addResult(dr_done => $c->{drv});
	$request->addResult(scan => $s->{scan} ? 1 : 0);
	$request->addResult(jobs => $s->{jobs} // 1);
	$request->addResult(scan_done => $s->{scan_done} ? 1 : 0);
	$request->addResult(halted => $s->{halted} ? 1 : 0);
	$request->addResult(running => $s->{running}) if defined $s->{running};
	$request->setStatusDone;
}

sub status {
	my $c = $STORE ? $STORE->counts : { ok => 0, failed => 0 };
	return { %{ $WORKER ? $WORKER->status : {} }, done => $c->{ok}, failed => $c->{failed}, dr => $c->{dr}, dr_done => $c->{drv},
		total => library_total(), sox => $SOX ? 1 : 0, windows => _windows() ? 1 : 0, cores => cores(), };
}

sub _windows { $^O eq 'MSWin32' }

sub set_scan { $WORKER->set_scan($_[0] && $SOX) if $WORKER }

# failures([$limit]) -> [ { url, error, updated } ]: failed tracks for the settings page
sub failures { return $STORE ? $STORE->failures(@_) : [] }

# retry_failed(): forget the failures, so the scan tries those tracks again
sub retry_failed {
	return unless $STORE && $WORKER;
	my $n = $STORE->retry_failed;
	$log->warn("retrying $n failed tracks");
	$WORKER->rescan;
}

sub clear_all {
	return unless $STORE && $WORKER;
	$STORE->clear;
	$WORKER->rescan;
}

# A failed track. Logged at ERROR (visible with the default log level), but not every one: the first
# FAIL_LOG after a start, then every FAIL_EVERY-th.
use constant FAIL_LOG   => 5;
use constant FAIL_EVERY => 100;
my $FAILS = 0;

sub _on_fail {
	my ($it, $err, $in_row) = @_;
	my $n = ++$FAILS;
	return unless $n <= FAIL_LOG || $n % FAIL_EVERY == 0;
	$err = defined $err ? $err : 'unknown error';
	$err =~ s/\s+/ /g;
	$log->error(sprintf 'could not compute the waveform of %s: %s (failure %d since start%s)', $it->{file} // $it->{url}, $err, $n,
		$n == FAIL_LOG ? '; from now on only every ' . FAIL_EVERY . 'th failure is logged' : '');
}

sub _on_halt {
	my ($in_row, $err) = @_;
	$err = defined $err ? $err : 'unknown error';
	$err =~ s/\s+/ /g;
	$log->error("$in_row tracks in a row failed, so the background scan is paused. Last error: $err. "
		. 'It continues when a track succeeds, after the next library rescan, or when the scan is switched off and on '
		. 'in Settings > Plugins > Waveform.');
}

sub _ready {
	my ($url) = @_;
	Slim::Control::Request::notifyFromArray(undef, [ 'wavestereo', 'ready', $url ]);
}

# ---------------------------------------------------------------- events

# a track starts: its waveform and the next track's go ahead of the scan
sub _on_newsong {
	my ($request) = @_;
	my $client = $request->client or return;
	return unless $WORKER;
	my @urls = eval {
		my $idx = Slim::Player::Source::playingSongIndex($client) // 0;
		my $count = Slim::Player::Playlist::count($client) // 0;
		map {
			my $t = Slim::Player::Playlist::song($client, $_);
			Scalar::Util::blessed($t) && $t->can('url') ? $t->url : ();
		} grep { $_ < $count } $idx + 1, $idx;
	};
	for my $url (@urls) {
		my $it = _item_for_url($url) or next;
		$WORKER->want($it);
	}
}

sub _on_rescan { $WORKER->rescan if $WORKER }

1;
