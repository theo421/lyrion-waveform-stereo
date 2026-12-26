# WaveformStereo for Lyrion Music Server

Measures the waveform of every track in the local library **in stereo and at the file's own sample rate**, together with the dynamic range (DR), in the background. It runs next to [Waveform](https://github.com/nas963/lyrion-waveform) (or WaveformTigo) and has its own name, commands (`wavestereo …`), settings and database (`<cachedir>/waveform-stereo.db`), so both can be installed at the same time. It does not change Material Skin: WaveformTigo shows these waveforms when they are there.

Based on Waveform by nas963 (GPL-2.0).

Made for personal use, and there is no support for it. Anyone may use it, as it is.

## What is measured differently

Waveform makes its waveform from a mono mix, with a low-pass at 10 kHz and at 11025 Hz. That is fine for a picture, but the peaks, the dB values and the dynamics (peak to RMS) come out a few dB too low. WaveformStereo measures, in one pass over the decoded stereo PCM:

- per point (400 per track, from 20 s on) and per channel: the **peak** from every sample and the **RMS** (from about 11025 samples per second per channel, unfiltered, so the power of the whole band);
- per point the **correlation** of left and right (1 = mono, 0 = unrelated, −1 = opposite phase), for showing the stereo width later;
- the **dynamic range** with the DR Meter algorithm (DR.pm), from the same blocks when the sample rate is a multiple of 20 Hz, else in its own pass.

For the mono view the peak is the louder channel's and the RMS that of both channels together. In Perl, five minutes of 44.1 kHz stereo take about 2.3 s on a Mac (Waveform: about 3.4 s plus a second sox pass).

## CLI

```
["wavestereo", "get", "url:file:///music/..."]  -> points, peak[], rms[], peak_l[], peak_r[], rms_l[], rms_r[] (0..1000),
                                                  corr[] (0..1000 for -1..1), stereo, loud, album_loud, album_crest,
                                                  dr, dr_peak, album_dr  or  error: not_ready
["wavestereo", "status"]                       -> done, failed, total, dr, scan, running, jobs, halted
```

A `get` for a track without a waveform puts it at the front of the queue; when it is stored the plugin sends `wavestereo ready <url>`.

## Install (by hand)

`python3 tools/build.py --test` builds `dist/WaveformStereo/`. Copy that folder to the plugin folder of LMS (for the `lmscommunity/lyrionmusicserver` Docker image `<config>/cache/Plugins/`) and restart LMS. The scan starts at once, one track at a time (Settings > Plugins > Waveform Stereo); the first pass over a large library takes days.

Linux only (as Waveform): it computes each track in a separate process.
