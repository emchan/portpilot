# Models (not committed)

Place model artifacts on the `OPENCODE_PERSIST` partition, not in the git repo.

Expected default path (used by `portablepilot-llm-server`):

```
/persist/models/bonsai-27b-1bit.gguf
```

Notes:
- Confirm the exact Bonsai 27B 1-bit GGUF filename/quantization.
- `llama-server` (llama.cpp) is the default runtime (OpenAI-compatible `/v1` on 127.0.0.1:8080).
- Hugging Face cache is persisted at `/persist/hf` (`HF_HOME`).
