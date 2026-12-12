# PortablePilot environment (for opencode user sessions)

export HF_HOME="${HF_HOME:-/persist/hf}"
export HUGGINGFACE_HUB_CACHE="${HUGGINGFACE_HUB_CACHE:-/persist/hf/hub}"
export TRANSFORMERS_CACHE="${TRANSFORMERS_CACHE:-/persist/hf/transformers}"
export PIP_CACHE_DIR="${PIP_CACHE_DIR:-/persist/cache/pip}"

# OpenCode uses XDG dirs under the persisted home; ensure sane defaults.
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
export XDG_STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
