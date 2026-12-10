# Pensieve on-device MLX service

`PensieveMLXService.xpc` owns the MLX graph, the Metal library and Hugging Face model access.
The app-side Swift package `PensieveMLXContract` uses Foundation and sends typed property-list
messages over a private bundled NSXPC connection. The app does not open model files.

## Request lifecycle

- One connection carries one request. The service reports its PID, sends ordered output events
  and ends with a single success or failure. A new request opens a fresh connection after a
  previous connection was interrupted.
- `priority_class` is derived from the operation. Transcription and speech detection are audio.
  Generation, embeddings and speech synthesis currently enter the text queue. An audio request
  moves ahead of queued text and cancels an active generation. A job retains its GPU slot until
  its producer drains, so audio can still wait for an in-flight Metal prefill or kernel.
- `cancel` is scoped to the connection's request. Closing the connection also cancels it. After
  preemption the generation consumer sees a terminal error, and the next inference starts after
  the cancelled producer has drained. No generation events arrive after the terminal event.
- `residency_hint` is `keep-warm` or `evict-after`. The process holds one model. Model switches drop
  the previous model before opening new weights. A 300-second idle interval exits the process.
- The service caps its reusable Metal cache at 64 MiB on hosts with up to 24 GiB and 256 MiB above
  that. A warning clears the cache. Critical pressure cancels generation, rejects waiting text
  and preserves audio until the queued and active audio work settles, then exits the process.
- The service checks that the model's config and cached weight files can be read inside XPC.
  Transcription takes at most 28 seconds of 16 kHz mono samples and accepts a language and
  hotwords. Whisper DTW output is carried through when the checkpoint provides word timings.

The process and cancellation terminology follows the shared runtime direction in x9bus PR 145.
Pensieve resolves and downloads models inside XPC; x9bus passes a resolved model directory to
its worker. Pensieve also uses a single resident model rather than independent audio and text
Metal streams.

## Build and smoke

Run `scripts/build-mlx-service.sh debug` or `scripts/build-mlx-service.sh release` on arm64 with
Xcode's Metal toolchain, CMake and Python. The script archives the pinned LM donor, aligns its
Hugging Face and Jinja requirements with the audio fork, and builds the AOT Metal library from
the resolved MLX pin. It stages the XPC bundle and `default.metallib` under the SwiftPM bin path.
The pinned upstream shader installer builds with the macOS 26.2 deployment target. Verify older
macOS versions separately before distributing this bundle to them.

For a headless integration check, stage the built `PensieveMLXSmoke` executable in an
ad-hoc-signed background-only fixture app, with the XPC in `Contents/XPCServices`. Run its
executable with a 16 kHz mono float32 little-endian PCM fixture, the Hugging Face Whisper repo
ID, and the LLM repo ID. The probe requires non-empty text followed by a real transcription
after audio preemption, verifies both requests ran in one PID, cancels after a fresh text chunk,
and verifies a new NSXPC connection. The probe does not open the editor or use its profile.

## Ask

The app's native Ask runtime invokes the six scoped document and workspace tools. Cloud
Responses and Anthropic Messages use SSE. For Codex and stateless Responses endpoints,
Ask replays the call and result together inside the current turn. xAI Responses can carry
the result by response ID. An edit waits for the user's per-call confirmation, and the
editor rechecks the document revision before applying it.

For a development bundle containing the XPC, set `PENSIEVE_ASK_MLX_MODEL` to a Hugging Face
repo ID. Ask uses this route when no cloud route is ready or when the first Responses
request reports that the machine is offline. The XPC uses guided JSON to select document
tools and streams the final answer as text. Use a VLM checkpoint for images.
