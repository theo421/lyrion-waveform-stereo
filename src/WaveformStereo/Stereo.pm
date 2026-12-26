package Plugins::WaveformStereo::Stereo;

# The helper process: one pass over the decoded stereo PCM measures the waveform in stereo (Levels.pm) and the
# dynamic range, and writes both when the input ends:
#
#   sox ... -t wav -e signed -b 16 -c 2 - | perl -MPlugins::WaveformStereo::Stereo -e 'Plugins::WaveformStereo::Stereo::main()' -- <output.json>
#
# <output.json> gets the waveform (Wave.pm format, with the stereo arrays), <output.json>.dr the dynamic range.
# The DR comes from the blocks of Levels.pm (DR.pm does its own pass only when the rate is not a multiple of
# Levels::BLOCK_RATE). The DR is written first: the Worker takes the waveform file as the sign that the track is done.
# No Slim dependencies.

use strict;
use warnings;

use Plugins::WaveformStereo::DR;
use Plugins::WaveformStereo::Levels;
use Plugins::WaveformStereo::Wave;

sub filter {
	my ($in, $file) = @_;
	binmode $in;
	open my $sink, '>', \my $header or die "header: $!\n";    # DR's header reader copies the header; it is not needed here
	my $f = Plugins::WaveformStereo::DR::_header($in, $sink);
	die "expected stereo 16-bit (got $f->{channels} channels, $f->{bits} bits)\n"
		unless ($f->{channels} // 0) == 2 && ($f->{bits} // 0) == 16;
	my $lv = Plugins::WaveformStereo::Levels->new(rate => $f->{rate});
	my $dr = $lv->{dr} ? undef : Plugins::WaveformStereo::DR->new(rate => $f->{rate});
	my $carry = '';
	while (1) {
		my $n = read $in, my $chunk, 65536;
		die "input: $!\n" unless defined $n;
		last unless $n;
		$carry .= $chunk;
		my $take = length($carry) - length($carry) % 4;
		next unless $take;
		my $data = substr($carry, 0, $take, '');
		$dr->add($data) if $dr;
		$lv->add($data);
	}
	my $w = $lv->result or die "no audio\n";
	my $r = $dr ? $dr->result : $lv->dr;
	Plugins::WaveformStereo::DR::write_file("$file.dr", $r) if $r;
	Plugins::WaveformStereo::Wave::write_file($file, $w);
	return $w;
}

sub main {
	my ($file) = @ARGV;
	die "usage: Stereo::main -- <output.json>\n" unless defined $file;
	filter(\*STDIN, $file);
	exit 0;
}

1;
