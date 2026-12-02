# RNNoise for the iPhone app

RNNoise 0.2 (https://github.com/xiph/rnnoise, BSD 3-clause, see `COPYING`) with its trained model, built from source as a local Swift package. These are the same files as the desktop client's `rnnoise/` folder (its changes are listed in the desktop's `THIRD_PARTY_NOTICES.txt`). The only difference is the layout: `rnnoise.h` moved into `include/`, where Swift packages look for public headers.

`ios/Chriscord/Core/VoiceEngine.swift` uses it through `import RNNoise`.
