# Third-party components

| Component | License | How Roomfill uses it |
|---|---|---|
| [Equalizer APO](https://sourceforge.net/projects/equalizerapo/) 1.4.2, Jonas Thedering | GPL-2.0 | Downloaded from SourceForge at install (SHA-256 pinned), installed with its own installer. Roomfill writes the same registry layout as its DeviceSelector (from reading `DeviceAPOInfo.cpp`), so its tools can still manage the install; no Equalizer APO code is included. |
| [DeepFilterNet3](https://github.com/Rikorose/DeepFilterNet), Hendrik Schröter | MIT / Apache-2.0 | `DeepFilterNet3_onnx.tar.gz` downloaded at install from commit `84d57ec` (SHA-256 pinned). The feature extraction in `roomfill_ai.py` follows `libDF` (`lib.rs`, `tract.rs`). |
| [YAMNet](https://github.com/tensorflow/models/tree/master/research/audioset/yamnet), Google | Apache-2.0 | `yamnet.onnx` in the release is MediaPipe's float32 `yamnet.tflite` (sha256 `4d8b4a53…`) converted with tf2onnx 1.16.1 (opset 17). `yamnet_class_map.csv` is redistributed unchanged. ONNX vs TFLite: same top class on real audio; scores within 0.11. |
| [uv](https://github.com/astral-sh/uv) 0.14.0, Astral | MIT / Apache-2.0 | Downloaded at install; creates the Python environment. |
| [ONNX Runtime](https://github.com/microsoft/onnxruntime) DirectML 1.24.4 | MIT | Installed from PyPI (pinned version). |
| numpy, psutil, pycaw, comtypes, nvidia-ml-py | BSD / MIT | Installed from PyPI (pinned versions). |
| VST 2 | — | `src/plugin/vst2_min.h` is a minimal hand-written description of the binary interface (as in FOSS hosts such as "vestige"); no Steinberg SDK files. VST is a trademark of Steinberg Media Technologies GmbH. |
