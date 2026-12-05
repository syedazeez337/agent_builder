import subprocess
import modal

MODEL_ID = "thinkingmachines/Inkling-2-Mini"
SERVED_MODEL_NAME = "inkling-2-mini"
PORT = 8000
MINUTES = 60

vllm_image = (
    modal.Image.from_registry("vllm/vllm-openai:inkling-2-mini", add_python="3.12")
    .entrypoint([])
    .env({
        "HF_HUB_ENABLE_HF_TRANSFER": "1",
        "HF_XET_HIGH_PERFORMANCE": "1",
    })
)

app = modal.App("inkling-2-mini-b200")

hf_vol = modal.Volume.from_name("inkling2-mini-hf-cache", create_if_missing=True)
vllm_vol = modal.Volume.from_name("inkling2-mini-vllm-cache", create_if_missing=True)


@app.function(
    image=vllm_image,
    gpu="B200",
    cpu=4,
    memory=32768,
    scaledown_window=5 * MINUTES,
    timeout=20 * MINUTES,
    volumes={
        "/root/.cache/huggingface": hf_vol,
        "/root/.cache/vllm": vllm_vol,
    },
)
@modal.concurrent(max_inputs=16)
@modal.web_server(port=PORT, startup_timeout=15 * MINUTES)
def serve():
    cmd = [
        "vllm",
        "serve",
        MODEL_ID,
        "--served-model-name",
        SERVED_MODEL_NAME,
        "--host",
        "0.0.0.0",
        "--port",
        str(PORT),
        "--tensor-parallel-size",
        "1",
        "--max-model-len",
        "131072",
        "--gpu-memory-utilization",
        "0.90",
        "--reasoning-parser",
        "inkling",
        "--tool-call-parser",
        "inkling",
        "--enable-auto-tool-choice",
        "--speculative-config",
        '{"method":"dspark","num_speculative_tokens":7,"draft_sample_method":"probabilistic"}',
    ]
    print("Launching vLLM:", " ".join(cmd), flush=True)
    subprocess.Popen(cmd)
