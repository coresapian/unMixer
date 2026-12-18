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


def _verify_checkpoint(path):
    """Fail closed unless the checkpoint matches its pinned SHA-256."""
    name = os.path.basename(path)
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
                torch.hub.download_url_to_file(remote_url, model_path)
            _verify_checkpoint(model_path)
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
        audio, sr = librosa.load(input_audio, mono=False, sr=44100)
        if len(audio.shape) == 1:
            audio = np.stack([audio, audio], axis=0)
        print("Input audio: {} Sample rate: {}".format(audio.shape, sr))
        result, sample_rates = model.separate_music_file(audio.T, sr, update_percent_func, i, len(options['input_audio']))
        for instrum in model.instruments:
            output_name = os.path.splitext(os.path.basename(input_audio))[0] + '_{}.wav'.format(instrum)
            sf.write(output_folder + '/' + output_name, result[instrum], sample_rates[instrum], subtype='FLOAT')
            print('File created: {}'.format(output_folder + '/' + output_name))

        # instrumental part 1
        inst = audio.T - result['dialog']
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