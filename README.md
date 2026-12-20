# unMixer

Powered by the CDX23 cinematic demixing model (MVSEP-CDX23).

![unMixer — cinematic sound, separated](docs/images/unmixer-social-preview.png)

Model for [Sound demixing challenge 2023: Cinematic Sound Demixing Track - CDX'23](https://www.aicrowd.com/challenges/sound-demixing-challenge-2023). Model performs separation of music into 3 stems "dialog (speech)", "effect (sfx)", "music". Model was trained on [DnR dataset](https://zenodo.org/record/5574713). The model is based on [Demucs4](https://github.com/facebookresearch/demucs). The test set in the CDX23 contest was very different from the DnR training data. The released models provide the best metrics for the DnR test set.

## Usage

```bash
python inference.py --input_audio mixture1.wav mixture2.wav --output_folder ./results/
```

With this command audios with names "mixture1.wav" and "mixture2.wav" will be processed and results will be stored in `./results/` folder in WAV format.

* **Note**: for slightly better quality of results use `--high_quality` parameter. It will be ~3 times slower.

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
