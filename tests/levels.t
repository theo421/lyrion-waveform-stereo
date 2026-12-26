use strict;
use warnings;
use Test::More;

use_ok('Plugins::WaveformStereo::Levels');
my $L = 'Plugins::WaveformStereo::Levels';
my $PI = 4 * atan2(1, 1);

# s16le stereo frames from two functions of the frame number
sub pcm {
	my ($frames, $l, $r) = @_;
	return pack '(s<s<)*', map { (int($l->($_)), int($r->($_))) } 0 .. $frames - 1;
}
sub measure {
	my ($rate, $data, %o) = @_;
	my $m = $L->new(rate => $rate, %o);
	$m->add(substr($data, $_, 65536)) for map { $_ * 65536 } 0 .. int((length($data) - 1) / 65536);
	return $m->result;
}
my $sine = sub { my ($amp, $hz, $rate) = @_; sub { $amp * 32767 * sin(2 * $PI * $hz * $_[0] / $rate) } };
my $zero = sub { 0 };
my $avg = sub { my $s = 0; $s += $_ for @{ $_[0] }; $s / @{ $_[0] } };

# left a full scale sine, right silent
my $w = measure(44100, pcm(441000, $sine->(1, 1000, 44100), $zero));
is $w->{points}, 200, '10 s: 200 points (blocks of 50 ms; 400 from 20 s on)';
is_deeply [ grep { $_ < 999 } @{ $w->{peak_l} } ], [], 'left: the peak of a full scale sine is 1000';
is_deeply [ grep { $_ } @{ $w->{peak_r} }, @{ $w->{rms_r} } ], [], 'right: silent';
cmp_ok abs($avg->($w->{rms_l}) - 707), '<=', 2, 'left: the RMS of a sine is 707 (1/sqrt 2)';
cmp_ok abs($avg->($w->{rms}) - 500), '<=', 2, 'mono RMS: both channels together (707 / sqrt 2 = 500)';
is_deeply [ grep { $_ < 999 } @{ $w->{peak} } ], [], 'mono peak: the louder channel';
is_deeply [ grep { $_ != 500 } @{ $w->{corr} } ], [], 'one silent channel: correlation 0 (500)';

# the same signal in both channels, and in opposite phase
my $s = $sine->(0.5, 440, 48000);
$w = measure(48000, pcm(96000, $s, $s));
is $w->{points}, 40, '2 s: 40 points (one per block of 50 ms)';
is_deeply [ grep { $_ < 999 } @{ $w->{corr} } ], [], 'L = R: correlation 1 (1000)';
cmp_ok abs($avg->($w->{rms}) - $avg->($w->{rms_l})), '<=', 1, 'L = R: the mono RMS is the RMS of one channel';
$w = measure(48000, pcm(96000, $s, sub { -$s->($_[0]) }));
is_deeply [ grep { $_ > 1 } @{ $w->{corr} } ], [], 'L = -R: correlation -1 (0)';

# a single short peak between the samples the RMS uses is still found (the peak comes from every sample)
my $spike = 44100 * 5 + 3;
$w = measure(44100, pcm(441000, sub { $_[0] == $spike ? 30000 : 1000 * sin($_[0] / 7) }, $zero));
cmp_ok( (sort { $b <=> $a } @{ $w->{peak_l} })[0], '>=', 915, 'a single sample of 30000 is the peak (915)');
cmp_ok( (sort { $b <=> $a } @{ $w->{rms_l} })[0], '<', 40, 'and does not move the RMS much');

# silence, nothing
$w = measure(44100, pcm(44100, $zero, $zero));
is_deeply [ grep { $_ != 1000 } @{ $w->{corr} } ], [], 'silence in both channels: counts as mono';
is $L->new(rate => 44100)->result, undef, 'no audio: undef';

# a short track: fewer points than POINTS
$w = measure(44100, pcm(4410, $s, $s));
is $w->{points}, 2, '0.1 s: 2 points (blocks of 50 ms)';

# the DR from the blocks is the DR of DR.pm (rate 44100, a multiple of 20 per second)
{
	my $data = pcm(44100 * 30, sub { 20000 * sin($_[0] / 5) * (1 + 0.6 * sin($_[0] / 90000)) * (($_[0] % 30000) < 900 ? 1.5 : 0.6) },
		sub { 15000 * sin($_[0] / 4) * (($_[0] % 40000) < 500 ? 1.6 : 0.7) });
	my $m = $L->new(rate => 44100);
	my $d = Plugins::WaveformStereo::DR->new(rate => 44100);
	for (my $o = 0; $o < length $data; $o += 65536) {
		$m->add(substr($data, $o, 65536));
		$d->add(substr($data, $o, 65536));
	}
	$m->result;
	my ($a, $b) = ($m->dr, $d->result);
	cmp_ok abs($a->{dr} - $b->{dr}), '<', 0.05, "DR from the blocks ($a->{dr}) = DR.pm ($b->{dr})";
	cmp_ok abs($a->{peak} - $b->{peak}), '<', 0.01, "DR peak from the blocks ($a->{peak}) = DR.pm ($b->{peak})";
	is $L->new(rate => 22050)->dr, undef, '22050 Hz: no DR from the blocks (DR.pm measures it)';
}

done_testing;
