package Plugins::WaveformStereo::Levels;

# The waveform of a track in stereo, from the decoded PCM at the file's own sample rate (s16le, 2 channels):
# per channel the peak (the largest |sample|, from all samples) and the RMS (from every k-th sample, about
# RMS_RATE samples per second per channel: the samples are not filtered, so it is the power of the whole band),
# and the correlation of the two channels (sum L*R / sqrt(sum L*L * sum R*R): 1 = mono, 0 = unrelated,
# -1 = opposite phase). The track is cut into blocks of 1/BLOCK_RATE s; at the end the blocks are grouped into
# POINTS points, so the length of the track need not be known in advance.
# The same blocks give the dynamic range (dr()): when the rate is a multiple of BLOCK_RATE, a 3 s block of the
# DR Meter is exactly DR_GROUP blocks, so DR.pm only has to do its own pass for other rates (22050 Hz...).
# Values 0..1000 of full scale, as the waveform of Waveform; corr 0..1000 for -1..1. The mono values for the
# display are the louder channel's peak and the RMS of both channels together.
# Plain Perl, no Slim dependencies.

use strict;
use warnings;

use List::Util ();

use Plugins::WaveformStereo::DR;

use constant POINTS     => 400;
use constant BLOCK_RATE => 20;       # blocks per second (50 ms)
use constant RMS_RATE   => 11025;    # samples per second per channel for the RMS and the correlation
use constant FULL       => 32768;
use constant DR_GROUP   => Plugins::WaveformStereo::DR::BLOCK_S() * BLOCK_RATE;

sub new {
	my ($class, %o) = @_;
	my $rate = $o{rate} || 44100;
	my $self = bless { block => List::Util::max(1, int($rate / BLOCK_RATE)), dr => $rate % BLOCK_RATE == 0 && !$o{step}, step => $o{step} // List::Util::max(1, int($rate / RMS_RATE)),
		points => $o{points} || POINTS, bp => [[], []], bs => [[], []], bx => [], bn => [] }, $class;
	$self->_reset;
	return $self;
}

sub _reset {
	my ($self) = @_;
	@$self{qw(n sn x)} = (0, 0, 0);
	$self->{p} = [0, 0];
	$self->{s} = [0, 0];
	return;
}

# add($bytes): s16le stereo, a whole number of frames (4 bytes)
sub add {
	my ($self, $data) = @_;
	my $frames = int(length($data) / 4);
	my $off = 0;
	my $st = $self->{step};
	my $skip = 4 * $st - 2;
	while ($frames > 0) {
		my $take = List::Util::min($frames, $self->{block} - $self->{n});
		my $chunk = substr($data, $off * 4, $take * 4);
		for my $c (0, 1) {
			my @v = unpack($c ? '(x2s<)*' : '(s<x2)*', $chunk);
			my $p = List::Util::max(List::Util::max(@v), -List::Util::min(@v));
			$self->{p}[$c] = $p if $p > $self->{p}[$c];
		}
		my $k = int(($take - 1) / $st);
		my @l = unpack("s<(x${skip}s<)$k", $chunk);
		my @r = unpack("x2s<(x${skip}s<)$k", $chunk);
		my ($sl, $sr, $sx) = (0, 0, 0);
		for my $i (0 .. $#l) {
			my ($a, $b) = ($l[$i], $r[$i]);
			$sl += $a * $a;
			$sr += $b * $b;
			$sx += $a * $b;
		}
		$self->{s}[0] += $sl;
		$self->{s}[1] += $sr;
		$self->{x} += $sx;
		$self->{sn} += @l;
		$self->{n} += $take;
		$off += $take;
		$frames -= $take;
		$self->_close if $self->{n} >= $self->{block};
	}
	return;
}

sub _close {
	my ($self) = @_;
	return unless $self->{n} && $self->{sn};
	for my $c (0, 1) {
		push @{ $self->{bp}[$c] }, $self->{p}[$c];
		push @{ $self->{bs}[$c] }, $self->{s}[$c];
	}
	push @{ $self->{bx} }, $self->{x};
	push @{ $self->{bn} }, $self->{sn};
	$self->_reset;
	return;
}

# dr() -> the dynamic range from the blocks ({ dr, l, r, peak }, as DR.pm), or undef when the rate is not a
# multiple of BLOCK_RATE (then DR.pm measures it) or nothing arrived. Call it after result().
sub dr {
	my ($self) = @_;
	return undef unless $self->{dr};
	my $nb = @{ $self->{bn} } or return undef;
	my (@rms, @peak);
	for (my $a = 0; $a < $nb; $a += DR_GROUP) {
		my $b = List::Util::min($nb, $a + DR_GROUP) - 1;
		my $n = List::Util::sum0(@{ $self->{bn} }[ $a .. $b ]) or next;
		for my $c (0, 1) {
			push @{ $rms[$c] }, sqrt(2 * List::Util::sum0(@{ $self->{bs}[$c] }[ $a .. $b ]) / $n) / FULL;
			push @{ $peak[$c] }, List::Util::max(@{ $self->{bp}[$c] }[ $a .. $b ]) / FULL;
		}
	}
	return Plugins::WaveformStereo::DR::calc(\@rms, \@peak);
}

sub _scale { my $v = int($_[0] * 1000 / FULL + 0.5); return $v > 1000 ? 1000 : $v }

# result -> { points, peak, rms, peak_l, peak_r, rms_l, rms_r, corr } or undef when no audio arrived
sub result {
	my ($self) = @_;
	$self->_close;    # the last, partial block
	my $nb = @{ $self->{bn} } or return undef;
	my $points = List::Util::min($self->{points}, $nb);
	my %w = map { $_ => [] } qw(peak rms peak_l peak_r rms_l rms_r corr);
	for my $i (0 .. $points - 1) {
		my ($a, $b) = (int($i * $nb / $points), int(($i + 1) * $nb / $points));
		my ($pl, $pr, $sl, $sr, $sx, $n) = (0, 0, 0, 0, 0, 0);
		for my $j ($a .. $b - 1) {
			$pl = $self->{bp}[0][$j] if $self->{bp}[0][$j] > $pl;
			$pr = $self->{bp}[1][$j] if $self->{bp}[1][$j] > $pr;
			$sl += $self->{bs}[0][$j];
			$sr += $self->{bs}[1][$j];
			$sx += $self->{bx}[$j];
			$n += $self->{bn}[$j];
		}
		my ($rl, $rr) = map { $n ? sqrt($_ / $n) : 0 } $sl, $sr;
		# silence in both channels counts as mono, one silent channel as unrelated
		my $corr = $sl > 0 && $sr > 0 ? $sx / sqrt($sl * $sr) : $sl == $sr ? 1 : 0;
		$corr = 1 if $corr > 1;
		$corr = -1 if $corr < -1;
		push @{ $w{peak_l} }, _scale($pl);
		push @{ $w{peak_r} }, _scale($pr);
		push @{ $w{rms_l} }, _scale($rl);
		push @{ $w{rms_r} }, _scale($rr);
		push @{ $w{corr} }, int(($corr + 1) * 500 + 0.5);
		push @{ $w{peak} }, _scale($pl > $pr ? $pl : $pr);
		push @{ $w{rms} }, _scale($n ? sqrt(($sl + $sr) / (2 * $n)) : 0);
	}
	return { points => $points, %w };
}

1;
