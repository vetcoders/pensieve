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
  moves ahead of queued text and cancels an active generation or embedding (`.generate` /
  `.embed`). A job retains its GPU slot until its producer drains, so audio can still wait for an
  in-flight Metal prefill or kernel.
- `cancel` is scoped to the connection's request. Closing the connection also cancels it. After
  preemption the generation consumer sees a terminal error, and the next inference starts after
  the cancelled producer has drained. No generation events arrive after the terminal event.
- `residency_hint` is `keep-warm` or `evict-after`. The process holds one model. Model switches drop
  the previous model before opening new weights. A 300-second idle interval exits the process.
- The service caps its reusable Metal cache at 64 MiB on hosts with up to 24 GiB and 256 MiB above
  that. A warning clears the cache. Critical pressure cancels active generation or embedding,
  rejects waiting text and preserves audio until the queued and active audio work settles, then
  exits the process.
- The service checks that the model's config and cached weight files can be read inside XPC.
  Transcription takes at most 28 seconds of 16 kHz mono Float32 samples. Its request requires
  `pl-PL` or `en-US`, mapped to Whisper's `pl` or `en`. Whisper word timestamps are carried through
  when alignment exists. The synthesis request carries text, voice, and language.
- Before a cold model load the service checks system-wide available memory via `host_statistics64`
  (`MLXServiceRuntime.MLXMemoryGate`). It refuses the load when the probe fails or reports under
  15% memory free.

The service delegates model loading, Metal cache limits, memory gating, and inference runners to
the shared `MLXServiceRuntime` / `MLXServiceContract` targets in `LibraxisAI/mlx-swift-lm`.
Pensieve resolves and downloads models inside XPC. x9bus passes a resolved model directory to
its worker. Pensieve also uses a single resident model rather than independent audio and text
Metal streams.

## Workspace Search (Pure SQLite FTS5 + BM25)

Workspace search (sidebar) and Ask's `workspace_search` tool share one pure-SQLite FTS5 + BM25
engine owned by `IndexDatabase` and `SearchQueryEngine`. Pensieve does **not** run automatic
background MLX embeddings (`BAAI/bge-small-en-v1.5`) or Apple `NaturalLanguage` vector scans, so
`PensieveMLXService.xpc` stays dedicated to Whisper dictation, Kokoro synthesis, and explicit
on-device Ask with zero background CPU/ANE/GPU churn and zero vector chunk bloat.

- **Canonical folded FTS5 index (`document_fts`)** — contentless (`content=''`,
  `contentless_delete=1`, no duplicated body storage) with `unicode61 remove_diacritics 2`,
  SQL-level stroke folding (`ł/Ł -> l`, `ø/Ø -> o`, `đ/Đ -> d`), and fence-aware extracted
  Markdown `headings`, weighted in `bm25(document_fts, 10.0, 4.0, 5.0, 1.0)` (`title`, `path`,
  `headings`, `body`).
- **Two-stage lexical ranking** — Stage 1 runs strict folded `AND` prefix queries for exact symbol
  and keyword precision; Stage 2 strips Polish/English stopwords, applies conservative Polish and
  English inflectional suffix stemming, and relaxes multi-concept queries with `minimumShouldMatch`
  and distinct-concept coverage scoring.
- **Upgrade hygiene** — migrations `b2_v5_purge_legacy_mlx_embeddings` and
  `b2_v6_canonical_folded_bm25_fts` purge legacy vector chunks and `document_embedding_state`, and
  `IndexDatabase.garbageCollectWorkspaces` deduplicates canonical workspace paths, prunes
  missing/temporary workspaces, and reclaims freed space via `incremental_vacuum` or bounded
  `VACUUM`.

## Dictation Tafla

The microphone button in the editor status bar opens the Tafla. Choose PL or EN and press Start.
Pensieve captures audio through AVAudioEngine and converts it to 16 kHz mono Float32 PCM in the
app. The audio-priority request decodes snapshots of the current window as partials. A complete
24-second window commits once, with word timestamps offset from capture start. Stop removes the
tap and drains the captured tail. Insert puts the committed text at the Markdown editor's selection
in the same document. Open-note titles, headings and inline code supply bounded hotwords for
Whisper's decoder. The default checkpoint is the multilingual `openai/whisper-base`.

## Build and smoke

Run `scripts/build-mlx-service.sh debug` or `scripts/build-mlx-service.sh release` on arm64 with
Xcode's Metal toolchain and CMake. SwiftPM uses the published LM and audio revisions in the
service manifest and the committed resolution. The script builds the AOT Metal library from
the resolved MLX pin. It stages the XPC bundle and `default.metallib` under the SwiftPM bin path.
The release builder puts the XPC and Metal library in the signed app and records the service's
package and pins in provenance. The pinned shader library and on-device feature require macOS
26.2 or newer. The editor retains its macOS 15 deployment target.

For a headless integration check, stage the built `PensieveMLXSmoke` executable in an
ad-hoc-signed background-only fixture app, with the XPC in `Contents/XPCServices`. Run its
executable with a 16 kHz mono float32 little-endian PCM fixture, the Hugging Face Whisper repo
ID, and the LLM repo ID. The probe requires non-empty text followed by a real transcription
after audio preemption, verifies both requests ran in one PID, cancels after a fresh text chunk,
and verifies a new NSXPC connection. The probe does not open the editor or use its profile.

The same fixture also accepts
`PensieveMLXSmoke --dictation pl-PL openai/whisper-base results.json input.wav ...`.
It reads the original WAV or M4A through AVAudioFile, feeds the app's PCM converter and dictation
pipeline, paces the first three seconds, and writes time to the first non-empty partial,
word-timing count, and committed text to JSON. Use a private results directory for real audio.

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
