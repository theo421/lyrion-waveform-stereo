package Plugins::WaveformStereo::Command;

# Turns an LMS track url into an $item for the Worker, and builds a POSIX sh command (no bash, works on
# busybox too) that measures the waveform in stereo and the dynamic range in one decoding pass:
#   sox -D <file> -t wav -e signed -b 16 -c 2 - [trim S =E] [DSD: rate -m 88200 sinc -24k]
#     | perl ... Stereo::main -- <output>          (Levels.pm and DR.pm, at the file's own sample rate)
# each part under nice/ionice. Formats sox does not read (ALAC/AAC, APE, WavPack) are first decoded to WAV
# by the LMS program (as in convert.conf): faad|mac|wvunpack ... | sox --ignore-length -t wav - ...
# 32-bit FLAC: LMS's sox (libFLAC older than 1.4) loses sync on it, so it is decoded by the system flac
# (1.4 or newer, found by the plugin): flac -d -c -s ... | sox --ignore-length -t wav - ...
# Plain Perl, no Slim dependencies.

use strict;
use warnings;

use constant DSD_RATE => 88200;    # DSD -> PCM for the dynamic range (and then for the waveform)

# LMS content_type -> pass (0: PCM, 1: DSD).
our %TYPES = (flc => 0, mp3 => 0, wav => 0, aif => 0, ogg => 0, ops => 0, dsf => 1, dff => 1,
	alc => 0, alcx => 0, mp4 => 0, mp4x => 0, aac => 0, ape => 0, wvp => 0);
# types sox does not read: the program (from LMS Bin) that decodes them to WAV on stdout
# alcx and mp4x: what LMS calls some ALAC and AAC files in MP4 (its convert.conf decodes them with faad, as alc and mp4)
our %DECODER = (alc => 'faad', alcx => 'faad', mp4 => 'faad', mp4x => 'faad', aac => 'faad', ape => 'mac', wvp => 'wvunpack');
# types sox is told explicitly (-t) instead of guessing from the file
my %SOX_TYPE = (flc => 'flac', mp3 => 'mp3');
my %EXT = (flac => 'flc', flc => 'flc', mp3 => 'mp3', wav => 'wav', aif => 'aif', aiff => 'aif',
	ogg => 'ogg', opus => 'ops', dsf => 'dsf', dff => 'dff', m4a => 'mp4', mp4 => 'mp4', aac => 'aac',
	ape => 'ape', wv => 'wvp');

# types(\%programs) -> the types that can be computed with the programs found ({ faad => path, ... })
sub types {
	my ($have) = @_;
	return grep { !$DECODER{$_} || $have->{ $DECODER{$_} } } sort keys %TYPES;
}

sub type_for_file {
	my ($file) = @_;
	my ($ext) = ($file // '') =~ /\.([A-Za-z0-9]{2,5})\z/ or return undef;
	return $EXT{ lc $ext };
}

sub _unescape { my $s = shift; $s =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge; return $s }

# parse_url('file:///a/b.flac#12.5-200') -> { file => '/a/b.flac', start => 12.5, end => 200 } or undef
sub parse_url {
	my ($url) = @_;
	return undef unless defined $url && $url =~ m{\Afile://(?:localhost)?(/[^#]*)(?:#(.*))?\z}s;
	my ($path, $frag) = ($1, $2);
	my $it = { file => _unescape($path) };
	if (defined $frag && length $frag) {
		my ($s, $e) = $frag =~ /\A(\d+(?:\.\d+)?)-(\d+(?:\.\d+)?)?\z/ or return undef;
		$it->{start} = $s + 0;
		$it->{end} = $e + 0 if defined $e && $e > $s;
	}
	return $it;
}

# item(url => ..., mtime => ..., size => ...[, id => ..., type => ..., bits => sample size]) -> $item or undef
sub item {
	my (%a) = @_;
	my $it = parse_url($a{url}) or return undef;
	my $type = $a{type} // type_for_file($it->{file});
	return undef unless defined $type && exists $TYPES{$type};
	my $bits = $a{bits} || ($type eq 'flc' ? flac_bits($it->{file}) : undef);
	return { %$it, url => $a{url}, mtime => $a{mtime} // 0, size => $a{size} // 0, type => $type,
		(defined $a{id} ? (id => $a{id}) : ()), ($bits ? (bits => $bits + 0) : ()) };
}

# wav_is_mpeg($file) -> 1 when a .wav holds MP3 or MPEG audio (format 0x55 or 0x50, also in WAVE_FORMAT_EXTENSIBLE):
# sox does not read that as WAV ("WAV file encoding `MP3' is not supported"), but reads it as MP3, as for an .mp3 in a RIFF wrapper
sub wav_is_mpeg {
	my ($file) = @_;
	open my $fh, '<:raw', $file or return 0;
	my $n = read $fh, my $h, 4096;
	close $fh;
	return 0 unless ($n // 0) >= 12 && substr($h, 0, 4) eq 'RIFF' && substr($h, 8, 4) eq 'WAVE';
	my $at = 12;
	while ($at + 8 <= length $h) {
		my ($id, $size) = (substr($h, $at, 4), unpack 'V', substr($h, $at + 4, 4));
		if ($id eq 'fmt ') {
			return 0 if $at + 10 > length $h;
			my $tag = unpack 'v', substr($h, $at + 8, 2);
			$tag = unpack 'v', substr($h, $at + 32, 2) if $tag == 0xFFFE && $at + 34 <= length $h;    # the subformat GUID
			return $tag == 0x55 || $tag == 0x50 ? 1 : 0;
		}
		$at += 8 + $size + ($size % 2);
	}
	return 0;
}

# flac_bits($file) -> bits per sample from the FLAC STREAMINFO block, or undef (when the library does not know)
sub flac_bits {
	my ($file) = @_;
	open my $fh, '<:raw', $file or return undef;
	my $n = read $fh, my $h, 22;
	close $fh;
	return undef unless ($n // 0) == 22 && substr($h, 0, 4) eq 'fLaC' && (ord(substr $h, 4, 1) & 0x7f) == 0;
	my ($b20, $b21) = map { ord substr $h, $_, 1 } 20, 21;
	return ((($b20 & 1) << 4) | ($b21 >> 4)) + 1;
}

sub shell_quote {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

sub _num { my $v = sprintf '%.3f', shift; $v =~ s/\.?0+\z//; return $v }

# build(item => $item, out => $json, sox => $sox, perl => $perl, root => $plugins_root, nice => [...],
#       decoders => { faad => path, mac => ..., wvunpack => ..., flac => system flac 1.4+ })
sub build {
	my (%a) = @_;
	my $it = $a{item};
	my @nice = @{ $a{nice} || [] };
	my @dec;
	my $type = $it->{type} // type_for_file($it->{file}) // '';
	if ($type eq 'flc' && ($it->{bits} // 0) > 24) {
		my $bin = ($a{decoders} || {})->{flac} or die "32-bit FLAC needs the flac program 1.4 or newer, which was not found\n";
		@dec = ($bin, '-d', '-c', '-s', '--', $it->{file});
	}
	elsif (my $prog = $DECODER{$type}) {
		my $bin = ($a{decoders} || {})->{$prog} or die "no $prog program for $type\n";
		@dec = $prog eq 'faad' ? ($bin, '-q', '-w', '-f', '1', $it->{file})
			: $prog eq 'mac' ? ($bin, $it->{file}, '-', '-d')
			: ($bin, $it->{file}, '-wq', '-o', '-');
	}
	# 1. decoding: stereo 16-bit WAV at the native rate (no dither), mono is doubled.
	#    DSD: to PCM 88.2 kHz, the DSD ultrasonic noise above 24 kHz is cut off (it would raise the peaks).
	#    FLAC and MP3 are named with -t, because sox goes by the extension and the header: some .mp3 files
	#    are MP3 inside a WAV (RIFF) wrapper ("WAV file encoding `MP3' is not supported"), and a FLAC with a
	#    short 8.3 name such as 06-THE~1.FLA has an extension sox does not know.
	#    A .wav with MP3 inside is read as MP3 too.
	my $sox_type = $SOX_TYPE{$type} // ($type eq 'wav' && wav_is_mpeg($it->{file}) ? 'mp3' : undef);
	my @sox = ($a{sox}, '-V1', '-D', (@dec ? ('--ignore-length', '-t', 'wav', '-') : (($sox_type ? ('-t', $sox_type) : ()), $it->{file})),
		'-t', 'wav', '-e', 'signed', '-b', '16', '-c', '2', '-');
	push @sox, 'trim', _num($it->{start}), (defined $it->{end} ? '=' . _num($it->{end}) : ()) if defined $it->{start};
	push @sox, 'rate', '-m', DSD_RATE, 'sinc', '-24k' if ($TYPES{$type} // 0) == 1;
	# 2. the waveform in stereo and the dynamic range, from the same PCM
	my @meter = ($a{perl}, '-I', $a{root}, '-MPlugins::WaveformStereo::Stereo', '-e', 'Plugins::WaveformStereo::Stereo::main()', '--', $a{out});
	# no 'set -o pipefail' (dash and older busybox lack it): the Worker judges success by the output file
	return join(' | ', map { join ' ', map { shell_quote($_) } @nice, @$_ } grep { @$_ } \@dec, \@sox, \@meter);
}

1;
