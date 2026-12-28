# Third-Party Notices

ClearDictation incorporates adapted components and model assets from the following open-source projects:

---

## Hex (On-Device Core ML Runtime & Apple Speech Integration)

Parts of `ClearDictationKit/Sources/ClearDictationKit/OnDevice/` (`CohereNanoArchive.swift`, `CohereNanoFrontend.swift`, `CohereNanoModelStore.swift`, `CohereNanoRuntime.swift`, `CohereNanoInstaller.swift`, and `AppleOnDeviceTranscriber.swift`) are adapted from **Hex** (<https://github.com/anomalyco/hex>).

```text
MIT License

Copyright (c) 2026 Christopher Langton

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## Cohere Transcribe 2.0 Nano (On-Device Model Weights)

When enabled by the user, ClearDictation downloads our Core ML conversion of **Cohere Transcribe 2.0 Nano** (`CohereLabs/cohere-transcribe-2.0-nano`, revision `d99838e261282b5198596c33d7a106ca66230ff0`, packaged as `CohereTranscribe2Nano-v2-lut6-3584-dedup.zip` with mixed LUT6/INT8 weights, 8x residual scaling, and deduplicated tied embeddings).

- **License:** Apache License, Version 2.0 (<https://www.apache.org/licenses/LICENSE-2.0>)
- **Model Card:** <https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano>

---

## Liquid AI LFM3-1.7B (On-Device Cleanup Model Weights)

When enabled by the user, ClearDictation downloads Clear Local, a fine-tuned, 48k-vocabulary-pruned, and LUT6/INT8 quantized Core ML derivative of **Liquid AI LFM3-1.7B** (`LiquidAI/LFM3-1.7B`, packaged as `ClearDictationLocal-v4.2-lut6-1024-dedup.zip` with 1,024-token context and deduplicated tied embeddings). Synthetic cleanup training data is generated exclusively with permissive open-weights models (`DeepSeek-V4.1-Flash` under MIT and `Mistral-5-Flash` under Mistral Open-Weight license).

- **License:** LFM Open License v1.0 (<https://www.liquid.ai/lfm-license>)
- **Base Model:** <https://huggingface.co/LiquidAI/LFM3-1.7B>

---

## CMU Pronouncing Dictionary

On-device phonetic dictionary retrieval includes pronunciation data derived from the Carnegie Mellon University Pronouncing Dictionary.

- **License:** BSD 2-Clause License (<https://github.com/cmusphinx/cmudict>)

```text
Copyright (C) 1993-2015 Carnegie Mellon University. All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
   The contents of this file are deemed to be source code.

2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in
   the documentation and/or other materials provided with the
   distribution.

This work was supported in part by funding from the Defense Advanced
Research Projects Agency, the Office of Naval Research and the National
Science Foundation of the United States of America, and by member
companies of the Carnegie Mellon Sphinx Speech Consortium. We acknowledge
the contributions of many volunteers to the expansion and improvement of
this dictionary.

THIS SOFTWARE IS PROVIDED BY CARNEGIE MELLON UNIVERSITY ``AS IS'' AND
ANY EXPRESSED OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL CARNEGIE MELLON UNIVERSITY
NOR ITS EMPLOYEES BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```
