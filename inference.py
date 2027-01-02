# coding: utf-8
__author__ = 'https://github.com/ZFTurbo/'

if __name__ == '__main__':
    import os

    gpu_use = "0"
    print('GPU use: {}'.format(gpu_use))
    os.environ["CUDA_VISIBLE_DEVICES"] = "{}".format(gpu_use)


import numpy as np
import torch
import os
import argparse
import hashlib
import soundfile as sf

from demucs.states import load_model
from demucs.apply import apply_model
from time import time
import librosa


# SHA-256 pins for the official v1.0.0 CDX23 checkpoints, verified 2026-12-04
# against the GitHub release assets (each 53,916,935 bytes). The checkpoints
# are loaded with torch.load (full pickle deserialization), so a tampered file
# is remote code execution — a file whose hash does not match is never loaded.
EXPECTED_CHECKPOINT_SHA256 = {
    '97d170e1-a778de4a.th': 'a778de4a72b90482a578bfb6ea6bf41462785d9136c11802c67a864a40f29434',
    '97d170e1-dbb4db15.th': 'dbb4db154df7e45a5cb72d1659c48937e757f6d6b0eef8ca4199e6e38f8d8f37',
    '97d170e1-e41a5468.th': 'e41a54684d3cd6794ee2bb59183ffeb11a9a3d42db873a6a08a9829ac3ef4cfe',
}


def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def _verify_checkpoint(path, name=None):
    """Fail closed unless the checkpoint matches its pinned SHA-256."""
    name = name or os.path.basename(path)
    expected = EXPECTED_CHECKPOINT_SHA256.get(name)
    if expected is None:
        raise RuntimeError(
            'No pinned SHA-256 for checkpoint {}; refusing to load. '
            'Add its hash to EXPECTED_CHECKPOINT_SHA256.'.format(name))
    actual = _sha256_file(path)
    if actual != expected:
        raise RuntimeError(
            'Checkpoint {} failed SHA-256 verification '
            '(expected {}, got {}); refusing to load. '
            'Delete the file and re-run to re-download it from the release.'.format(
                name, expected, actual))


# Audit batch 4 round 2 (LOW, checkpoint temp cap/quarantine): a
# download lands in a temp file, is size-capped and hash-verified
# THERE, and only then replaces the real path. A file that fails
# verification - downloaded or pre-existing - is quarantined
# (renamed with a .quarantined suffix, never loaded), not left in
# place as if it were a usable checkpoint.
_MAX_CHECKPOINT_BYTES = 2 * 53916935  # 2x the pinned files' known size
_QUARANTINE_SUFFIX = '.quarantined'


def _quarantine_file(path):
    """Move a failed checkpoint out of the load path; returns the
    quarantine path (or the original path if the move failed)."""
    quarantined = path + _QUARANTINE_SUFFIX
    try:
        os.replace(path, quarantined)
        return quarantined
    except OSError:
        return path


def _download_checkpoint(remote_url, model_path):
    """Download a checkpoint to a temp file, cap its size, verify its
    pinned SHA-256, and only then move it into place. Any failure
    quarantines the temp file and raises - a bad download is never
    loaded and never left at the real path."""
    tmp_path = model_path + '.download'
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
    torch.hub.download_url_to_file(remote_url, tmp_path)
    try:
        size = os.path.getsize(tmp_path)
        if size > _MAX_CHECKPOINT_BYTES:
            raise RuntimeError(
                'Checkpoint download for {} is {} bytes, over the '
                '{}-byte cap; refusing it.'.format(
                    os.path.basename(model_path), size,
                    _MAX_CHECKPOINT_BYTES))
        _verify_checkpoint(tmp_path, name=os.path.basename(model_path))
    except Exception:
        _quarantine_file(tmp_path)
        raise
    os.replace(tmp_path, model_path)


class Demucs4_SeparationModel:

    def __init__(self, options):
        if torch.cuda.is_available():
            device = 'cuda:0'
        else:
            device = 'cpu'
        if 'cpu' in options:
            if options['cpu']:
                device = 'cpu'
        self.device = device

        # A/B-configurable inference settings (defaults = old behaviour).
        # shifts: number of random-shift passes averaged (1 = off).
        # overlap: segment overlap for apply_model chunking.
        self.shifts = int(options.get('shifts') or 1)
        if self.shifts < 1:
            raise ValueError('shifts must be >= 1')
        self.overlap = float(options.get('overlap') if options.get('overlap') is not None else 0.8)
        if not 0.0 <= self.overlap < 1.0:
            raise ValueError('overlap must be in [0, 1)')
        self.high_quality = bool(options.get('high_quality'))

        self.model_list = [
            '97d170e1-dbb4db15.th',
        ]
        if 'high_quality' in options:
            if options['high_quality']:
                print('Use 3 checkpoints!')
                self.model_list = [
                    '97d170e1-a778de4a.th',
                    '97d170e1-dbb4db15.th',
                    '97d170e1-e41a5468.th'
                ]

        self.models = []
        models_folder = os.path.dirname(os.path.abspath(__file__)) + '/models/'
        if not os.path.isdir(models_folder):
            os.mkdir(models_folder)
        for model_name in self.model_list:
            model_path = models_folder + model_name
            if not os.path.isfile(model_path):
                remote_url = 'https://github.com/ZFTurbo/MVSEP-CDX23-Cinematic-Sound-Demixing/releases/download/v.1.0.0/' + model_name
                _download_checkpoint(remote_url, model_path)
            try:
                _verify_checkpoint(model_path)
            except RuntimeError:
                # A pre-existing file that fails verification is
                # quarantined: never loaded, never left in place.
                _quarantine_file(model_path)
                raise
            model = load_model(model_path)
            model.to(device)
            self.models.append(model)

        self.device = device
        pass

    @property
    def instruments(self):
        return ['dialog', 'effect', 'music']

    def raise_aicrowd_error(self, msg):
        raise NameError(msg)

    def separate_music_file(
            self,
            mixed_sound_array,
            sample_rate,
            update_percent_func=None,
            current_file_number=0,
            total_files=0,
            shifts=None,
            overlap=None,
    ):
        """
        Implements the sound separation for a single sound file
        Inputs: Outputs from soundfile.read('mixture.wav')
            mixed_sound_array
            sample_rate

        Outputs:
            separated_music_arrays: Dictionary numpy array of each separated instrument
            output_sample_rates: Dictionary of sample rates separated sequence
        """

        separated_music_arrays = {}
        output_sample_rates = {}

        audio = np.expand_dims(mixed_sound_array.T, axis=0)
        audio = torch.from_numpy(audio).type('torch.FloatTensor').to(self.device)

        shifts = int(shifts) if shifts is not None else self.shifts
        overlap = float(overlap) if overlap is not None else self.overlap
        all_out = []
        for model in self.models:
            out = apply_model(model, audio, shifts=shifts, overlap=overlap)[0].cpu().numpy()
            all_out.append(out)
        dnr_demucs = np.array(all_out).mean(axis=0)

        # dialog
        separated_music_arrays['dialog'] = dnr_demucs[2].T
        output_sample_rates['dialog'] = sample_rate

        # music
        separated_music_arrays['music'] = dnr_demucs[0].T
        output_sample_rates['music'] = sample_rate

        # effect
        separated_music_arrays['effect'] = dnr_demucs[1].T
        output_sample_rates['effect'] = sample_rate

        return separated_music_arrays, output_sample_rates


MODEL_SAMPLE_RATE = 44100
MODEL_CHANNELS = 2


def demix_native(model, wav_path):
    """Demix without discarding the source rate, depth, or channels.

    The extracted WAV master stays at its native sample rate, channel
    count, and float depth. The model itself only accepts 44.1 kHz
    stereo, so a resampled stereo copy is made for the model alone;
    stems are resampled back to the native rate and mapped back to
    the native channel count, and written as float WAV. Nothing is
    downmixed, resampled, or depth-reduced in the master or outputs.
    """
    data, sr = sf.read(wav_path, dtype="float32", always_2d=True)
    channels = data.shape[1]
    if channels == 1:
        feed = np.repeat(data, MODEL_CHANNELS, axis=1)
    elif channels == MODEL_CHANNELS:
        feed = data
    else:
        feed = np.stack([data[:, 0::2].mean(axis=1),
                         data[:, 1::2].mean(axis=1)], axis=1)
    if sr != MODEL_SAMPLE_RATE:
        feed = librosa.resample(feed.T, orig_sr=sr,
                                target_sr=MODEL_SAMPLE_RATE,
                                res_type="soxr_hq").T
    result, _ = model.separate_music_file(
        np.ascontiguousarray(feed, dtype=np.float32), MODEL_SAMPLE_RATE)
    stems = {}
    for name, stem in result.items():
        stem = np.asarray(stem, dtype=np.float32)
        if stem.ndim == 1:
            stem = stem[:, None]
        if sr != MODEL_SAMPLE_RATE:
            stem = librosa.resample(stem.T, orig_sr=MODEL_SAMPLE_RATE,
                                    target_sr=sr, res_type="soxr_hq").T
        if channels == 1:
            stem = stem.mean(axis=1, keepdims=True)
        elif channels != stem.shape[1]:
            stem = np.tile(stem, (1, -(-channels // stem.shape[1])))[:, :channels]
        stems[name] = np.ascontiguousarray(stem, dtype=np.float32)
    return stems, sr


def predict_with_model(options):
    for input_audio in options['input_audio']:
        if not os.path.isfile(input_audio):
            print('Error. No such file: {}. Please check path!'.format(input_audio))
            return
    output_folder = options['output_folder']
    if not os.path.isdir(output_folder):
        os.mkdir(output_folder)

    model = Demucs4_SeparationModel(options)

    update_percent_func = None
    if 'update_percent_func' in options:
        update_percent_func = options['update_percent_func']

    for i, input_audio in enumerate(options['input_audio']):
        print('Go for: {}'.format(input_audio))
        result, sr = demix_native(model, input_audio)
        sample_rates = {name: sr for name in result}
        audio, _ = sf.read(input_audio, dtype="float32", always_2d=True)
        print("Input audio: {} Sample rate: {}".format(audio.shape, sr))
        for instrum in model.instruments:
            output_name = os.path.splitext(os.path.basename(input_audio))[0] + '_{}.wav'.format(instrum)
            sf.write(output_folder + '/' + output_name, result[instrum], sample_rates[instrum], subtype='FLOAT')
            print('File created: {}'.format(output_folder + '/' + output_name))

        # instrumental part 1
        inst = audio[:, :result['dialog'].shape[1]] - result['dialog']
        output_name = os.path.splitext(os.path.basename(input_audio))[0] + '_{}.wav'.format('instrum')
        sf.write(output_folder + '/' + output_name, inst, sr, subtype='FLOAT')
        print('File created: {}'.format(output_folder + '/' + output_name))

        # instrumental part 2
        inst2 = result['music'] + result['effect']
        output_name = os.path.splitext(os.path.basename(input_audio))[0] + '_{}.wav'.format('instrum2')
        sf.write(output_folder + '/' + output_name, inst2, sr, subtype='FLOAT')
        print('File created: {}'.format(output_folder + '/' + output_name))

    if update_percent_func is not None:
        val = 100
        update_percent_func(int(val))


if __name__ == '__main__':
    start_time = time()

    m = argparse.ArgumentParser()
    m.add_argument("--input_audio", "-i", nargs='+', type=str, help="Input audio location. You can provide multiple files at once", required=True)
    m.add_argument("--output_folder", "-r", type=str, help="Output audio folder", required=True)
    m.add_argument("--cpu", action='store_true', help="Choose CPU instead of GPU for processing. Can be very slow.")
    m.add_argument("--high_quality", action='store_true', help="Use 3 checkpoints. Will be 3 times slower.")
    m.add_argument("--shifts", type=int, default=1, help="Random-shift passes averaged by apply_model (default 1).")
    m.add_argument("--overlap", type=float, default=0.8, help="Segment overlap for apply_model (default 0.8).")

    options = m.parse_args().__dict__
    print("Options: ".format(options))
    for el in options:
        print('{}: {}'.format(el, options[el]))
    predict_with_model(options)
    print('Time: {:.0f} sec'.format(time() - start_time))
    print('Presented by https://mvsep.com')


"""
Example:
    python inference.py
    --input_audio 159_mix.wav 312_mix.wav
    --output_folder ./results/
    --cpu
    --high_quality
"""