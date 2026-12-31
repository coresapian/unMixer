<p align="center">
  <img src="docs/images/unmixer-social-preview.png" alt="unMixer — cinematic sound, separated" width="100%">
</p>

<h1 align="center">unMixer</h1>

<p align="center"><strong>Hear every layer. Mix it your way.</strong><br>
unMixer splits a soundtrack into dialog, music, and effects stems — then hands you the faders.</p>

<p align="center">
  <img alt="License: MITNC-1.0" src="https://img.shields.io/badge/license-MITNC--1.0-amber">
  <img alt="Python 3.12" src="https://img.shields.io/badge/python-3.12-blue">
  <img alt="macOS app: SwiftUI" src="https://img.shields.io/badge/macOS-SwiftUI-black">
</p>

---

A finished mix is a locked door: the score swallows a line of dialog, the room tone sits on top of the music, and there is no stem session to go back to. unMixer picks that lock. It runs the CDX23 cinematic demixing model (MVSEP-CDX23, built on Demucs4) locally and separates a mixed soundtrack back into the three tracks a mixer would have started with — so you can rebalance a scene instead of accepting it.

## Three faders

- **Dialog** — voices and spoken word, isolated from everything else. Bring speech forward in a noisy scene.
- **Music** — the score on its own track. Duck it under dialog, or drop it out entirely.
- **Effects** — ambience, foley, and sound design separated out, so you can reshape the texture of a scene without touching the voices.

## Ways to run it

- **Web GUI** — a Gradio interface (`app.py`) for demixing in the browser, served on localhost.
- **macOS app** — a native Swift/SwiftUI app under `macos/unMixer/` that talks to the local FastAPI service (`api.py`); your footage stays on your Mac.
- **Command line** — `inference.py` batch-processes WAV files straight to stem folders, with a `--high_quality` mode when you can afford roughly 3× the runtime.
- **Model registry** — additional demixing models are registered in `models.py`, with `ab_run.py` for A/B comparisons between them.

## Roll it locally

Requires Python 3.12. Dependencies are pinned in `requirements.txt` (torch, demucs, gradio, librosa, fastapi, and friends); the model checkpoint under `models/` is tracked with Git LFS.

```bash
python3 -m venv venv
./venv/bin/pip install -r requirements.txt

./start.sh        # web interface — http://localhost:7860
./start-api.sh    # API service for the macOS app — http://localhost:7861
```

Or skip the interface and demix from the terminal:

```bash
python inference.py --input_audio mixture1.wav mixture2.wav --output_folder ./results/
```

Stems land in `./results/` as WAV files. See [SETUP.md](./SETUP.md) for the full setup and operation guide.

## Where it stands

unMixer is in active development. The Python backend, web GUI, API, and macOS app all live in this repo; the public site (`index.html`) lists the Mac App Store release as coming soon. There is no CI configured yet — verification is the characterization test suite in `tests/` (`./venv/bin/python -m pytest tests/ -q`).

---

## The model

Model for [Sound demixing challenge 2023: Cinematic Sound Demixing Track - CDX'23](https://www.aicrowd.com/challenges/sound-demixing-challenge-2023). Model performs separation of music into 3 stems "dialog (speech)", "effect (sfx)", "music". Model was trained on [DnR dataset](https://zenodo.org/record/5574713). The model is based on [Demucs4](https://github.com/facebookresearch/demucs). The test set in the CDX23 contest was very different from the DnR training data. The released models provide the best metrics for the DnR test set.

## Quality metrics

Quality was measured on the [DnR test set](https://zenodo.org/record/5574713)

| Algorithm     | SDR dialog  | SDR effect  | SDR music  | SDR mean |
| ------------- |:---------:|:----------:|:----------:|:----------:|
| Demucs HT 4 (single model)   | 14.18   | 7.92    | 6.75     | 9.62     |
| Demucs HT 4 (3 checkpoints ensemble)   | 14.68   | 8.48    | 7.30     | 10.16     |

* Note 1: SDR - signal to distortion ratio. Larger is better.
* Note 2: Music stem in DnR dataset can contain vocals

## Documentation

- [Agent handbook](./AGENTS.md)
- [Repository changelog](./CHANGELOG.md)
- [Documentation rules](./docs/DOCUMENTATION_RULES.md)
- [Setup guide](./SETUP.md)
- [Deployment notes](./DEPLOY.md)

## Citation

* [arxiv paper](https://arxiv.org/abs/2305.07489)

```text
@misc{solovyev2023benchmarks,
      title={Benchmarks and leaderboards for sound demixing tasks}, 
      author={Roman Solovyev and Alexander Stempkovskiy and Tatiana Habruseva},
      year={2023},
      eprint={2305.07489},
      archivePrefix={arXiv},
      primaryClass={cs.SD}
}
```

* [TISMIR paper](https://doi.org/10.5334/tismir.172)

```text
@article{f2024sound,
    title={The Sound Demixing Challenge 2023 – Cinematic Demixing Track},
    author={Stefan Uhlich, Giorgio Fabbro, Masato Hirano, Shusuke Takahashi, Gordon Wichern, Jonathan Le Roux, Dipam Chakraborty, Sharada Mohanty, Kai Li, Yi Luo, Jianwei Yu, Rongzhi Gu, Roman Solovyev, Alexander Stempkovskiy, Tatiana Habruseva, Mikhail Sukhovei, Yuki Mitsufuji},
    volume={7},
    number={1},
    pages={44--62},
    year={2024}
}
```

## License

The original work in this repository is licensed under the MIT + NO CLAUDE License (MITNC-1.0); see the LICENSE file.

This repository builds on music source separation work by Roman Solovyev (ZFTurbo) and co-authors. That upstream code remains under the MIT License, copyright Roman Solovyev (ZFTurbo); the full upstream license text is preserved unchanged in LICENSE-UPSTREAM and continues to apply to the upstream portions.

---

<p align="center"><sub>unMixer · a coresapian inc. project</sub></p>
