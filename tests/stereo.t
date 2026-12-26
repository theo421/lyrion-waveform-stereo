use strict;
use warnings;
use Test::More;
use File::Temp ();

use_ok('Plugins::WaveformStereo::Stereo');
use_ok('Plugins::WaveformStereo::Wave');
use_ok('Plugins::WaveformStereo::DR');

my $PI = 4 * atan2(1, 1);
sub wav {
	my ($rate, $data) = @_;
	return 'RIFF' . pack('V', 36 + length $data) . 'WAVE' . 'fmt ' . pack('VvvVVvv', 16, 1, 2, $rate, $rate * 4, 4, 16)
		. 'data' . pack('V', length $data) . $data;
}
my $tmp = File::Temp::tempdir(CLEANUP => 1);
# 20 s: left a sine at 0.5 with louder bursts (dynamics for the DR), right the same at half the level
my $data = pack '(s<s<)*', map {
	my $a = 0.5 * 32767 * sin(2 * $PI * 440 * $_ / 44100) * (($_ % 44100) < 2000 ? 1.8 : 1);
	(int($a), int($a / 2));
} 0 .. 44100 * 20 - 1;
open my $in, '<', \(wav(44100, $data)) or die;
my $w = Plugins::WaveformStereo::Stereo::filter($in, "$tmp/o.json");
ok -s "$tmp/o.json" && -s "$tmp/o.json.dr", 'the waveform and the DR are written';
my $r = Plugins::WaveformStereo::Wave::read_file("$tmp/o.json");
is $r->{points}, 400, 'read back: 400 points';
ok ref $r->{peak_l} eq 'ARRAY' && @{ $r->{corr} } == 400, 'read back: the stereo arrays';
my ($ml, $mr) = map { my $s = 0; $s += $_ for @{ $r->{$_} }; $s / 400 } qw(rms_l rms_r);
cmp_ok abs($ml / $mr - 2), '<', 0.05, 'right is half the level of left';
is_deeply [ grep { $_ < 999 } @{ $r->{corr} } ], [], 'same signal in both channels: correlation 1';
my $dr = Plugins::WaveformStereo::DR::read_file("$tmp/o.json.dr");
ok $dr && $dr->{dr} > 0, "DR measured in the same pass ($dr->{dr})";

# a WAV without the stereo arrays is still read (as before)
Plugins::WaveformStereo::Wave::write_file("$tmp/m.json", { points => 2, peak => [1, 2], rms => [1, 1] });
$r = Plugins::WaveformStereo::Wave::read_file("$tmp/m.json");
ok $r && !exists $r->{peak_l}, 'mono file: read without stereo arrays';

open $in, '<', \(wav(44100, '')) or die;
ok !eval { Plugins::WaveformStereo::Stereo::filter($in, "$tmp/e.json"); 1 }, 'no audio: error';
ok !-e "$tmp/e.json", 'no audio: no waveform file';

done_testing;
