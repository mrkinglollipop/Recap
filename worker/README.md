# Recap voice worker (stage 1.1 and stage 0.1)

An audio file in, a transcript with speaker turns and one 256-number voice fingerprint per speaker out,
on CPU. This folder is the inference package only; the job queue, encrypted store and format-1
result are in the [server's processing package](../server/recap_server/processing/).

## What is here

| Path | What |
|---|---|
| `recap_worker/models.py` | The interface the server binds to: `SpeechModel` and `VoiceModel`, each `load(models_root, threads=2)`, run on a 16 kHz float32 window, `close()` |
| `recap_worker/opuslog.py`, `opus.py` | The phone's capture file (`.opuslog`, RCAPOPUS v1, codec 21), ported from `CaptureStore.swift` and `SegmentAudio.swift`; libopus through ctypes |
| `recap_worker/audio.py` | One 16 kHz mono timeline in one-second blocks: `.opuslog`, or any container through PyAV (the mirror's two-minute M4A chunks: AAC-LC 16 kHz mono 48 kbit/s, `MirrorAudio.swift`) |
| `recap_worker/windows.py` | Windows of at most 600 s and pieces of at most 15 s, cut at the quietest 20 ms |
| `recap_worker/frontend.py` | The phone's speech front end (`TranscriptionAudio.swift`: 80 Hz high-pass, gain toward -20 dBFS, -1 dBFS cap) and FluidAudio 0.18.3's Parakeet windows, with the stitch at their overlaps ("Speech front end" below) |
| `recap_worker/voiceprint.py` | Fingerprints made exactly as the phone makes them: FluidAudio 0.18.3's front end and span procedure ("Phone parity" below) |
| `recap_worker/grouping.py` | The phone's speaker grouping (community-1: powerset segmentation, PLDA, VBx), `grouping='phone'` (default) |
| `recap_worker/speakers.py` | Fingerprint averaging, linking speakers across windows (0.5, the phone's `clusterThreshold`), the phone's naming rule (`>= 0.6`, `>= 0.05` ahead) |
| `recap_worker/pipeline.py`, `__main__.py` | `process(path, loaders) -> Result` and the CLI |
| `recap_worker/result.py` | The CLI's result shape, in one module (`recap.worker.result/1`); the server's format 1 is built by `server/recap_server/processing/result.py` |
| `fetch_models.py` | Host-side model download (SHA-256 pinned; needs the worker Python packages) |
| `benchmark.py`, `make_sample_audio.py` | Stage 0.1: speed, memory, word error and the fingerprint check over public audio (`--grouping` picks the speaker grouping) |
| `compare_mirror.py` | Compare the models against the phone's results on one account's mirrored recordings (words, coverage, speakers, time); numbers only |
| `bakeoff_mirror.py`, `fetch_bakeoff_models.py` | Compare candidate speech models against the baseline through the phone's front end; uses a separate model folder |
| `bakeoff_configs.py` | Compare the worker's speech configurations through `pipeline.window_words` against the phone; numbers only |
| `voice_parity.py` | Host tool (needs torch and torchaudio): server fingerprints against the phone's PyTorch reference and Core ML graphs, and the same-versus-different-speaker check |

### The interface for `processing/asr.py` and `processing/diarize.py`

```python
from recap_worker import frontend, pipeline
from recap_worker.models import SpeechModel, VoiceModel   # PYTHONPATH has /app/worker in the image

speech = SpeechModel.load('/models', threads=2)            # Parakeet v2, no VAD (speech_gate='silero' adds it)
prepared = frontend.prepare_speech(window)                 # the phone's filter and gain, same length
spans  = speech.speech_regions(prepared)                   # speech_gate='silero' only: [(start_s, end_s)], window <= 600 s
tokens = speech.transcribe(prepared[a:b])                  # [Token(text, start_s, duration_s)], piece <= 15 s
# pipeline.window_words(window, start_s, speech, Config()) does all of this, for either speech gate
speech.close()                                             # released before the voice models load

voice  = VoiceModel.load('/models', threads=2)             # segmentation + WeSpeaker, about 0.2 GB
turns  = voice.turns(window)                               # [(start_s, end_s, label)] inside the window
vector = voice.embed(window[a:b])                          # 256 float32, not normalised; clips >= 1 s
voice.close()
```

Times are relative to the array given. `speech.stamps` and `voice.stamps` name the files and hashes
(`ModelStamp(name, file, sha256)`). `opuslog.CaptureFileReader` plus `opuslog.SegmentAudioReader` give the
phone's decoded frames with wall ms, for the server's reader or to check it against.

## Models: no login, no token

The model files are public release assets on GitHub and Hugging Face; **no Hugging Face token is needed**.
`fetch_models.py` downloads both speech models (v2 and v3), Silero VAD, the speaker segmentation and
fingerprinting models, and the PLDA files.

| Role | File | Size |
|---|---|---|
| Speech (default, `asr_model='parakeet-v2'`) | NVIDIA Parakeet TDT 0.6B v2, int8, English only | 631 MB |
| Speech (`asr_model='parakeet-v3'`) | NVIDIA Parakeet TDT 0.6B v3, int8 (the phone's model) | 640 MB |
| Speech regions (`speech_gate='silero'` only) | Silero VAD | 0.6 MB |
| Speaker turns | pyannote segmentation 3.0 (MIT) | 6 MB |
| Fingerprints | WeSpeaker ResNet34-LM, VoxCeleb (the phone's weights, to fp16 precision) | 26 MB |
| PLDA (needed by the default `grouping='phone'`) | community-1's x-vector transform and PLDA, as FluidAudio ships them | 0.3 MB |

Both models are the phone's: FluidAudio's `Segmentation.mlmodelc` holds exactly segmentation 3.0's tensors
and its `Embedding.mlmodelc` this ResNet34-LM's (BatchNorm folded, fp16), checked tensor by tensor ("Phone
parity" below). By default the speaker turns come from the phone's clustering (`grouping='phone'`); `grouping='sherpa'` runs sherpa-onnx's diarizer instead.

Two fixes that the measurements forced, both general:

- **Fingerprints followed loudness.** The original WeSpeaker export's metadata omitted the per-utterance feature mean
  subtraction that WeSpeaker and pyannote apply, so sherpa-onnx skipped it: two different speakers scored
  0.19 on average at a quiet level and 0.59 at a loud one. Recap's installer added one metadata key
  (`feature_normalize_type=global-mean`). Upstream now serves those exact installed bytes as a pinned
  release asset. The installer checks both that file and the original bytes before the metadata.
  The weights and existing voice profiles are unchanged. With the metadata, scores no longer follow
  loudness, and different LibriSpeech speakers averaged 0.13.
- **Parakeet v3 int8 sometimes returns nothing for a whole 15 s piece** that starts mid-sentence or after a
  long silence (the same audio a few hundred ms later transcribes fine). Blind 15 s pieces gave 17 % word
  error on the benchmark; pieces that start where Silero VAD hears speech give 4.6 %. It also skips silence.

**Where the models live: a host folder, mounted read-only at `/models`**, not the image. The image holds
the code and packages; the model files are about 1.3 GB in total. A deploy rebuilds the image without
downloading the models again, and models change on their own schedule. Each result stamps the hashes it
ran with, and `load()` re-hashes the files against code-pinned values (about 2 s), so changing both a
model and its adjacent manifest cannot authorize it. The host directory is outside the writable Recap
data volume and must stay root-owned, mode 0755. The Parakeet files come from fixed upstream Hugging Face
revisions and match the existing runtime pins.

On the server host, `deploy/start-worker.sh` runs the download inside the worker image into
`/srv/recap-models` and verifies it on later runs. To download or verify by hand, use the worker's Python
packages (see "Run" below):

```sh
sudo install -d -o root -g root -m 0755 /srv/recap-models
sudo server/.venv/bin/python worker/fetch_models.py /srv/recap-models
```

## Run

The server uses `deploy/start-worker.sh` (docs/SETUP.md, "Transcription and speaker labels on the
server"). It builds `recap-worker:$RECAP_RELEASE`, fetches or verifies the models in `/srv/recap-models`,
starts the worker and checks it.

For the host commands below, install libopus0 (`apt install -y libopus0`) and
[uv](https://docs.astral.sh/uv/), then from the repository root:

```sh
cd server && uv sync --frozen --extra worker --extra benchmark && cd ..

# Transcribe with the host packages:
PYTHONPATH=worker server/.venv/bin/python -m recap_worker transcribe segment.opuslog --models /srv/recap-models -o result.json

# Benchmark/sample generation additionally needs the `benchmark` extra (PyAV); it is deliberately
# absent from the production worker image.
# To measure `.opuslog` in the worker image, with the container limits of deploy/compose.yaml:
RECAP_RELEASE=local docker compose -p recap -f deploy/compose.yaml --profile worker build worker
docker run --rm --user 10001:10001 --read-only --tmpfs /tmp:size=64m --cap-drop ALL \
  --security-opt no-new-privileges --memory 3g --memory-swap 3g --cpus 2 --cpu-shares 256 --network none \
  -v /srv/recap-models:/models:ro -v /srv/recap/worker-bench:/bench:ro \
  --entrypoint nice recap-worker:local -n 19 python /app/worker/benchmark.py \
  --models /models --audio /bench --fingerprints /bench/fingerprints
```

Benchmark audio: `make_sample_audio.py LIBRISPEECH_DIR OUT_DIR` builds a 10-minute four-speaker
conversation (as `.opuslog` and `.m4a`, with its truth file) and two 15 s clips per speaker, from any
LibriSpeech subset (CC BY 4.0, https://www.openslr.org/12). Never use anyone's recordings.

Tests: `server/.venv/bin/python -m pytest worker/tests` after the host setup above (no models; libopus and PyAV needed). With
`RECAP_WORKER_MODELS=/path/to/models` two more tests run the real models on the first minute of
`App/Resources/SyntheticSoak.opuslog`.

## One worker for two servers (Mac mini)

A worker can serve several Recap servers from one machine, first server first, with one process and one loaded
model. Set `RECAP_WORKER_SERVERS_FILE` to a JSON file naming the servers in priority order (see
`deploy/worker-servers.example.json`):

```json
{"servers": [
  {"name": "primary", "url": "https://recap.example.com", "key_file": "/run/secrets/primary.key"},
  {"name": "cloud",   "url": "https://cloud.example.com",  "key_file": "/run/secrets/cloud.key"}
]}
```

Each server runs the ordinary Recap server with `RECAP_WORKER_KEY_FILE` pointing at a file holding that server's own
worker key (the same value as its `key_file` on the worker; both keys stay out of logs). The server's
`/v1/worker/*` routes do the queue, lease, saved-speech, result and failure work that the co-located worker does
locally; they are off (404) until `RECAP_WORKER_KEY_FILE` is set. Deploy a standalone worker with
`deploy/compose.worker-servers.yaml`, or run `python -m recap_server.processing.worker` directly with
`PYTHONPATH` containing `server/` and `worker/`.

- **Order:** before each claim the worker asks the first server; only when it has nothing waiting does it claim one
  job from the next server. A job already running finishes first. The per-job wall limit is still 30 minutes, so a
  job claimed from a later server can make the first server wait at most 30 minutes (plus one claim timeout when a
  server is slow or down). One job runs at a time, so the speech and voice models are never loaded twice; the
  speech model is released before the voice models load, and a job that pushes memory past 2.7 GiB finishes and
  its child exits for a fresh one (as in `server/recap_server/processing/worker.py`).
- **Outages:** a server that is unreachable, slow (`RECAP_WORKER_HTTP_TIMEOUT`, default 10 seconds) or refuses its
  key (401/403) is rested with backoff (5 s up to 60 s) while the other servers are still asked and served; its jobs
  wait. A job it was running when it went away is requeued uncharged when it answers again, never delivered to
  another server.
- **Isolation:** each server has its own address, key file, HTTP client, account data and state folder
  (`RECAP_WORKER_STATE_DIR/<name>/`, default under `/tmp/recap-worker`: `tmp/`, `cache/`, `voices/`,
  `logs/worker.log` and a `recover` marker). Audio fetched from one server and the result built from it go back
  only to that server; account keys stay on the servers (the worker sees plaintext audio for one job and the server
  names and seals the result). Logs carry job ids, server names, timings and conditions only, never recording
  contents or keys, and each server's `logs/worker.log` receives only that server's tagged lines.
- **Existing settings:** `RECAP_WORKER_MODELS`, `RECAP_WORKER_ASR_MODEL`, `RECAP_WORKER_SPEECH_GATE`,
  `RECAP_WORKER_THREADS`, `RECAP_WORKER_BACKEND`, `RECAP_WORKER_NICE` and `RECAP_WORKER_CLOUD_ASR` keep their
  meanings (cloud transcripts use the worker's OpenRouter key file; `RECAP_STT_RELAY` is not supported with
  `RECAP_WORKER_SERVERS_FILE` yet). Without `RECAP_WORKER_SERVERS_FILE` the co-located worker runs exactly as
  before, with `RECAP_DATA_DIR` and every setting unchanged; with a single server in the file it claims and runs
  that server's jobs the same way.

## Measured before the current purity and gap-handling changes (2026-11-22, cloud container, not a production host)

Machine: Intel Xeon at 2.1 GHz, the worker image held to 2 cores (`--cpus 2 --cpuset-cpus 0,1`), 3 GB,
no swap, nice 19, 2 threads. Audio: the 10-minute LibriSpeech conversation above (speech about 72 % of
the time, much denser than a pendant day).

| | `.opuslog` | `.m4a` |
|---|---|---|
| Whole job (load, text, voices) | 248 s, **2.4x** real time (RTF 0.41) | 230 s, **2.6x** (RTF 0.38) |
| Speech model load / VAD / text | 3.4 s / 3.5 s / 64 s (9.3x) | 3.5 s / 4.0 s / 81 s (7.4x) |
| Voice models load / turns / fingerprints | 0.3 s / 169 s (3.5x) / 4.0 s | 0.3 s / 137 s (4.4x) / 3.6 s |
| Peak resident memory | **1,261 MB** (192 MB once speech is released) | 1,219 MB |
| Word error | 5.0 % | 4.6 % |
| Speakers found (true 4) | 7, old-formula purity 0.83 | 7, old-formula purity 0.86 |

**Stage-0 target: memory passes (1.3 GB against 2.5 GB); speed fails (2.4-2.6x against 3x).** The speaker
turns are the cost: sherpa-onnx's diarizer embeds every 10 s chunk at a fixed fine step and the step
cannot be set from Python. Ways to the target, not done here: a coarser step through our own
segmentation loop (the brief's arXiv 2606.08505 reports 3-8x), or a faster host. Real
pendant audio has more silence, which the VAD already skips for text but not yet for turns.

**Fingerprint check (phone fingerprints, `voiceprint.py`): fails for 1 of 8 speakers.** Profiles from
one LibriSpeech chapter, probes from another: every different-speaker score is below 0.6 (highest 0.44),
and 7 of 8 speakers are named correctly by the phone's rule; speaker 1988 (0.25) scores too low against
itself across chapters (a different recording session). With the earlier sherpa-onnx fingerprints it was
6 of 8 (2277 at 0.58).

Not measured: a production host; the worker image under its 3 GB / 2 CPU limits with `grouping='phone'`
(the numbers in "Speaker grouping" are from the plain container).

## Speech front end

The speech pass copies the phone's transcription input (`recap_worker/frontend.py`, decided 2026-11-22):

| Step | Phone source | Server |
|---|---|---|
| High-pass | `TranscriptionAudio.swift:11-30`: fourth-order Butterworth at 80 Hz, two RBJ biquads (Q 0.5412, 1.3066), state from zero per span | `frontend.high_pass`, same operations in the same order |
| Gain | `TranscriptionAudio.process`, `level`, `limit`: one gain per span, min(+30 dB, to -20 dBFS RMS, to a -1 dBFS peak), level and peak measured without the loudest 1% of 20 ms frames, which a soft limiter (linear to -6 dBFS, never past -1 dBFS) rounds off; rounded to Int16 | `frontend.process`, `level`, `limit` |
| Spans | `:48-60` and `SegmentBatcher.swift:58` with `TranscriberRuntime.swift:220`: batches of at most 30 s, a new one after a gap of more than 2 s, a forgotten frame cuts the span and stays zero | `frontend.batches`, `prepare_speech` (zero runs of 20 ms or more cut a span and stay zero) |
| Windows | FluidAudio 0.18.3 `ChunkProcessor.swift` and `ASRConstants.swift`: 14.96 s windows, starts near a 12.96 s grid moved to a pause within 4 s, 2.0 s overlap, last window end-aligned | `frontend.windows`, words joined by `frontend.stitch` |

The voice pass keeps the raw audio. Then the gate (`pipeline.Config`; CLI `--speech-gate`,
`--vad-threshold`, `--vad-min-silence`): by default none (`speech_gate='none'`), every sample in
FluidAudio's windows, as the phone does. `speech_gate='silero'` runs Silero VAD on the prepared audio
instead, threshold 0.35, minimum silence 0.5 s, spans padded 0.3 s, cut into pieces of at most 15 s.
The model (`asr_model`, CLI `--asr-model`) is Parakeet v2 by default, v3 on request.

**The worker defaults to Parakeet v2 with no VAD** to keep quiet speech. That can take more compute
and recognize speech outside the phone's transcript. The LibriSpeech measurements below use clean
read speech and favoured Silero.

**Measured 2026-11-22, speech pass only, cloud container, 2 threads, two runs side by side on 4 cores
(RTF is comparable between rows, slower than alone).** Word error on the 10-minute LibriSpeech
conversation (`.opuslog`) and its first 2 minutes; "distant voice" is the share of the clean minute's
words still found when the app's synthetic capture file is played at -40 dBFS under white noise at
-35 dBFS (SNR -5 dB, `tests/test_real_models.py`).

| Variant (all after the front end) | WER 10 min | WER 2 min | Distant voice | RTF | Peak memory |
|---|---|---|---|---|---|
| **Silero 0.35, min silence 0.5 s, pad 0.3 s (the v3 default until 2026-11-23)** | 4.7 % | 3.4 % | 41 % | 0.28 | 1,264 MB |
| Silero 0.5, same | 4.6 % | 3.0 % | 17 % | 0.29 | 1,198 MB |
| Silero 0.2, same | 4.5 % | 3.4 % | 38 % | 0.29 | 1,186 MB |
| No gate, int8 Parakeet | 40.7 % | 31.2 % | 45 % | 0.38 | 1,245 MB |
| No gate, fp32 Parakeet (sherpa-onnx export) | 19.1 % | 24.1 % | 95 % | 0.53 | **3,523 MB**, over the 3 GB cap |
| Parakeet **v2** int8 (`asr_model='parakeet-v2'`), Silero 0.35 | 4.3 % | 1.9 % | 64 % | 0.15* | 1,268 MB |
| Parakeet v2 int8, no gate | 5.4 % | 3.4 % | 107 % | 0.24* | 1,264 MB |

\* A second run, also two at a time; v3 with Silero 0.35 measured 0.14 alongside it (4.7 %, 45 %).
v2 is English only (v3 is the phone's, multilingual). With v2 no gate does not lose whole windows but
has a higher word error than Silero on this clean benchmark, and its distant-voice count above 100 %
includes words heard in the noise.

Silero at 0.5 on the raw audio, the earlier default, hears 0 s of the distant voice. The three Silero
thresholds are within a few words of each other on the benchmark; 0.35 is the lowest word error that
keeps at least 40 % of the distant voice. Without a gate the Parakeet export returns nothing at all
for some whole windows that do not start where speech starts (about one in three for int8, fewer
for fp32), even with FluidAudio's pause-aligned starts; the front end is not the cause (first two
minutes, no gate: 31 % with it, 36 % without). Whether the phone's Core ML Parakeet does the same is
not measured. The front end itself costs 2.5 s per 10 minutes.

## Phone parity

The server uses the phone's voice profiles, so its fingerprints use the same model and front end.

**What the phone stores.** `SpeakerDiarizer.swift` calls FluidAudio 0.18.3 (`project.yml`, exact
version; models pinned at Hugging Face `FluidInference/speaker-diarization-coreml` revision
`df2625ac`) `OfflineDiarizerManager.embedSpans` for each turn of at least 1 s
(`SpeakerDiarizationPass.swift`). In FluidAudio (`OfflineEmbeddingExtractor.swift` `embedSpans`,
`spanPieces`, `tiledWindow`; `SilenceAwareFbank.swift`): the span is cut into the fewest equal pieces of
at most 10 s, each piece is repeated to fill 10 s, `FBank.mlmodelc` gives 998 x 80 log-mel frames
(16 kHz, 25 ms / 10 ms, snip edges, DC removal, pre-emphasis 0.97, Hamming, 512-point FFT, Kaldi
80-bin mel 20 Hz-8 kHz, log floor 1e-6, no dither), the frame mean is subtracted (over the frames that
are not digital silence, when some are), `Embedding.mlmodelc` (ResNet34, statistics pooling, 256
numbers, L2-normalised) runs, and the span vector is the plain mean of the unit piece vectors; no PLDA.
The app normalises it again and stores it as float16 (`VoiceMath.swift`); a profile centroid is the
seconds-weighted mean (`VoiceEnrollment.swift`). `voiceprint.py` does each step in numpy and runs the
WeSpeaker ONNX file through onnxruntime. sherpa-onnx's extractor cannot: its feature settings are
fixed in C++ (Povey window, 7.6 kHz top, no snip edges).

**Weights.** All 74 tensors of `Embedding.mlmodelc` equal `pyannote/wespeaker-voxceleb-resnet34-LM`
(revision `837717dd`) with BatchNorm folded in, worst relative error 4.4e-4 (float16's half step is
4.9e-4); the sherpa-onnx ONNX file holds the same 74 tensors to the same error. `Segmentation.mlmodelc`
equals pyannote segmentation 3.0. pyannote's community-1 repository is gated (needs a token, not
created), so its own `pytorch_model.bin` was not compared; FluidAudio's community-1 conversion is what the
phone runs and is what was compared. Licences: ResNet34-LM CC BY 4.0, FluidInference files CC BY 4.0,
segmentation 3.0 MIT.

**Parity** (`voice_parity.py`, 60 LibriSpeech dev-clean clips: 2-30 s utterances, short, quiet,
joined, and 11 with digital silence; cosine per clip):

| Server `voiceprint.py` against | min | mean | max |
|---|---|---|---|
| PyTorch reference (pyannote ResNet34-LM + FluidAudio's front end) | 1.000000 | 1.000000 | 1.000000 |
| The Core ML graphs' operations and fp16 weights, in numpy | 0.999994 | 0.999999 | 1.000000 |
| The same with fp16 activations | 0.999987 | 0.999998 | 1.000000 |
| **The phone's own Core ML output** (`Tests/Fixtures/speakers-embeddings.json`, 10 turns, Mac) | **0.999997** | 1.00000 | 1.00000 |
| Published pyannote (no silence handling): clips without / with digital silence | 1.000000 / 0.716 | 1.000000 / 0.920 | 1.000000 / 0.995 |

The earlier sherpa-onnx fingerprints scored min 0.623, mean 0.850 against the reference and min 0.818,
mean 0.866 against the phone's Core ML vectors: not usable with phone profiles.
`tests/test_real_voiceprint.py` (opt-in, `RECAP_WORKER_MODELS`) holds the phone check at >= 0.99.

**Same against different speaker** (600 utterances, 40 dev-clean speakers, 4,200 same pairs of which
1,894 cross-chapter, 175,500 different):

| Fingerprint | EER | EER cross-chapter | same >= 0.6 | different < 0.6 | right side of 0.6 |
|---|---|---|---|---|---|
| **Phone (`voiceprint.py`)** | **1.31 %** | **2.11 %** | 90.5 % | 99.997 % | 99.775 % |
| Earlier server (sherpa-onnx front end) | 1.36 % | 2.43 % | 90.3 % | 99.993 % | 99.767 % |
| WeSpeaker ResNet293-LM | 1.48 % | 2.48 % | 92.2 % | 100 % | 99.819 % |
| WeSpeaker CAM++-LM | 1.55 % | 2.53 % | 91.5 % | 99.997 % | 99.797 % |
| NeMo TitaNet-large | 1.60 % | 2.48 % | 85.7 % | 100 % | 99.667 % |

None of the public alternatives is clearly stronger here (ResNet293 is 0.04 points better on the
right-side measure and worse on EER), so nothing is switched; a switch would also mean re-learning every
profile.

## Speaker grouping

`grouping='phone'` (`RECAP_WORKER_GROUPING`, `--grouping`) runs community-1 as FluidAudio does
(`OfflineDiarizerManager.swift`): 10 s windows every 2 s, powerset segmentation, one fingerprint per
window and local speaker on its clean frames, PLDA, agglomerative clustering at 0.6, VBx (Fa 0.07, Fb
0.8), then turns of at least 1 s. `grouping='pyannote'` is the same but feeds PLDA and VBx as pyannote
does; FluidAudio departs in two places (PLDA gets the unit vector, whose scale differs from the raw
embeddings' 3.3-4.2, and VBx gets the already-scaled features), with the same result on this mix.

10-minute four-speaker mix (`.m4a`), turns only, 2 threads, container shared with another job:

| | Speakers (true 4) | Purity | Coverage | DER (miss / false alarm / confusion) | Time | Peak memory |
|---|---|---|---|---|---|---|
| `phone` | **4** | **1.000** | 1.000 | 9.2 % (9.0 / 0.3 / 0.0) | 101 s (6.0x) | 1,147 MB |
| `pyannote` | 4 | 1.000 | 1.000 | 9.2 % | 122 s | |
| `sherpa` | 7 | 0.996 | 0.954 | 12.5 % (confusion 4.1) | 260 s (2.3x) | 365 MB |

Whole `benchmark.py` job, same contended container: `phone` 4 of 4 speakers, purity 1.0, word error
4.6 %, turns 147 s, peak 1,214 MB; `sherpa` 7 of 4, purity 0.996, 4.6 %, turns 192 s, peak 1,211 MB.
The default is `phone`; `sherpa` is the alternative shown above.
