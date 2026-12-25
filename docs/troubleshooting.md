# Troubleshooting and Quirks

Real problems I ran into while building this and how they are handled.

## Qwen-Image-Edit saves black 3 KB PNGs under SageAttention

Running ComfyUI with global `--use-sage-attention` caused `Qwen_Image_Edit-Q4_K_M` to silently produce NaNs and write empty black images. Turning SageAttention off globally would have slowed down everything else.

Fix: `ollama_vram_guard` includes a `ModelUsePyTorchAttention` node that sets `optimized_attention_override` back to PyTorch SDPA for that single model only. Also replaced the redundant second vision-encoder pass at `cfg=1.0` with `ConditioningZeroOut`, which brought edits down from ~83 s to ~49.5 s.

## Wan 2.2 14B MoE OOMs between High-Noise and Low-Noise experts

Loading both 9 GB GGUF experts in the same ComfyUI run ran out of VRAM on a 12 GB card.

Fix: `ollama_vram_guard` adds a `FreeLatentVRAM` pass-through node between the High-Noise sampler (`steps 0..3`) and the Low-Noise sampler (`steps 3..6`) in `openwebui_wan22_14b_video_api.json` so the first expert is evicted before the second loads. `MMAudio` also runs with `force_offload: true`.

## ComfyUI holds VRAM after a failed or cancelled job

If a workflow errored out or got cancelled before reaching `FreeComfyVRAM`, ComfyUI kept the weights in VRAM and the next Ollama chat slowed to a crawl or OOM'd.

Fix: `ollama_vram_guard` wraps `PromptServer.instance.prompt_queue.task_done`. Whenever the queue becomes empty, it forces `mm.unload_all_models()`, `gc.collect()`, and `torch.cuda.empty_cache()`.

## Open WebUI overwrites or forgets ComfyUI / RBAC settings

Open WebUI v0.14.0 persists UI config in SQLite (`ENABLE_PERSISTENT_CONFIG=True`), so changing `docker-compose.yml` env vars alone does not update existing connections or permissions.

Fix: `Start-AI-Stack.ps1` runs `docker exec open-webui python3 /app/sync_webui_config.py` on every start. It keeps the 3 image connections, the Wan 2.2 video connection, `vram_arbitrator`, MCP, Jupyter, and user permissions consistent without touching accounts, chats, or knowledge bases.

## Mobile browser refuses microphone access on LAN

Browsers block `getUserMedia()` on plain HTTP or untrusted self-signed HTTPS.

Fix: Caddy terminates HTTPS with `tls internal` on `:3000`, and `caddy-root-ca.crt` must be installed in the phone's trusted CA store (and enabled under Certificate Trust Settings on iOS).

## Phone can't reach port 3000 at all

Usually one of three things:
1. Windows switched the network profile from **Private** to **Public** (`Get-NetConnectionProfile`).
2. The router gave the desktop a different LAN IP than the one in `Caddyfile` and `CORS_ALLOW_ORIGIN`.
3. `scripts/harden_firewall.ps1` hasn't been run as Administrator yet, or `$LanSubnet` doesn't match your router's subnet.

## Ollama feels very slow (< 20 tok/s)

Check `ollama ps` and `nvidia-smi`. Usually a game, browser, or Wallpaper Engine is holding too much VRAM and forcing layers onto CPU. Switch to `gemma4:12b` or `qwen3.5:9b-64k` on Ollama for full GPU speed, or use `qwen4-35b-a3b` on `llama-server` for heavy reasoning.

## Large scanned PDFs time out during RAG upload

Docling runs on CPU (`OMP_NUM_THREADS=4`) and can take up to 180 seconds on heavy scanned PDFs (`DOCLING_SERVE_MAX_SYNC_WAIT=180`). Check `docker logs open-webui-docling --tail 30` to see if it is still processing.
