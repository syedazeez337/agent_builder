"""Harbor BaseInstalledAgent adapter for Agent Builder (`ab-agent`).

Designed for Hugging Face `harness-hub/harness-leaderboard` (Terminal-Bench / DeepSWE)
using a self-contained pure-BEAM OTP release (`MIX_ENV=prod mix release ab_agent`).
"""

from __future__ import annotations

import json
import os
import shlex
from pathlib import Path

from harbor.agents.installed.base import BaseInstalledAgent, with_prompt_template
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext


class ABAgentHarbor(BaseInstalledAgent):
    """Runs the pure-Elixir `ab_agent` OTP release inside Harbor containers."""

    @staticmethod
    def name() -> str:
        return "ab-agent"

    def __init__(
        self,
        *args,
        release_tarball: str | None = None,
        mode: str = "native",
        reasoning_effort: str | None = None,
        api_base: str | None = None,
        max_turns: int = 200,
        wall_ms: int | None = None,
        **kwargs,
    ) -> None:
        super().__init__(*args, **kwargs)
        self.release_tarball = release_tarball or os.environ.get("AB_AGENT_RELEASE_TARBALL")
        self.mode = mode
        self.reasoning_effort = reasoning_effort
        self.api_base = (
            api_base
            or os.environ.get("OPENAI_BASE_URL")
            or os.environ.get("OPENROUTER_ENDPOINT")
        )
        self.max_turns = max_turns
        self.wall_ms = wall_ms

    async def install(self, environment: BaseEnvironment) -> None:
        if not self.release_tarball:
            raise ValueError(
                "Set AB_AGENT_RELEASE_TARBALL or pass release_tarball=<path> to a built "
                "Linux `MIX_ENV=prod mix release ab_agent` archive matching container libc."
            )
        remote_tar = "/tmp/ab_agent_release.tar.gz"
        await environment.upload_file(Path(self.release_tarball), remote_tar)
        res = await self.exec_as_root(
            environment,
            command=(
                "mkdir -p /opt/ab_agent && "
                f"tar -xzf {shlex.quote(remote_tar)} -C /opt/ab_agent && "
                f"rm -f {shlex.quote(remote_tar)} && "
                "/opt/ab_agent/bin/ab_agent version"
            ),
        )
        if getattr(res, "return_code", 0) != 0:
            raise RuntimeError(
                f"ab_agent release smoke check failed (rc={res.return_code}): {res.stderr or res.stdout}"
            )

    @with_prompt_template
    async def run(
        self,
        instruction: str,
        environment: BaseEnvironment,
        context: AgentContext,
    ) -> None:
        # Resolve actual container workdir dynamically instead of hardcoding /app.
        pwd_res = await self.exec_as_agent(environment, command="pwd")
        worktree = (getattr(pwd_res, "stdout", "") or "").strip() or "/app"

        raw_model = (
            self.model_name
            or os.environ.get("OPENROUTER_MODEL")
            or os.environ.get("OPENAI_MODEL")
            or ""
        ).strip()
        model_name = raw_model[len("openrouter/") :] if raw_model.startswith("openrouter/") else raw_model

        # Use explicit openai_compatible when OPENAI_BASE_URL / custom proxy is set;
        # otherwise use OpenRouter failover when OPENROUTER_API_KEY is present.
        endpoint = self.api_base
        if endpoint and "openrouter.ai" not in endpoint:
            provider = "openai_compatible"
        elif os.environ.get("OPENROUTER_API_KEY"):
            provider = "failover"
        else:
            provider = "openai_compatible"

        # Derive task-aware deadline from Harbor's timeout if available (with 15s grace).
        harbor_timeout_s = getattr(self, "timeout_sec", None) or getattr(
            environment, "timeout_sec", None
        )
        effective_wall_ms = (
            self.wall_ms
            if self.wall_ms is not None
            else (max(int(harbor_timeout_s) - 15, 30) * 1_000 if harbor_timeout_s else 1_800_000)
        )

        trajectory_path = "/tmp/ab_agent_trajectory.jsonl"
        output_path = "/tmp/ab_agent_result.json"

        cfg = {
            "mode": self.mode,
            "shell_backend": "elish",
            "provider": provider,
            "model": model_name,
            "worktree": worktree,
            "root": "/tmp/ab_agent_home",
            "task": instruction,
            "output_path": output_path,
            "trajectory_path": trajectory_path,
            "max_turns": self.max_turns,
            "max_tokens": 20_000_000,
            "wall_ms": effective_wall_ms,
            "allow_reasoning_effort": True,
            "exit_on_failure": True,
        }
        if self.reasoning_effort:
            cfg["reasoning_effort"] = self.reasoning_effort
        if endpoint:
            trimmed = endpoint.rstrip("/")
            cfg["endpoint"] = (
                trimmed if trimmed.endswith("/chat/completions") else trimmed + "/chat/completions"
            )

        # Pass credentials strictly via environment mapping (never embedded in shell text).
        run_env: dict[str, str] = {
            "ELIXIR_ERL_OPTIONS": "+fnu",
            "OPENROUTER_MODEL": model_name,
        }
        for key in ("OPENROUTER_API_KEY", "OPENAI_API_KEY", "OPENAI_BASE_URL", "ANTHROPIC_API_KEY"):
            if os.environ.get(key):
                run_env[key] = os.environ[key]

        cfg_json = json.dumps(cfg)
        cmd = (
            f"cat << 'AB_CFG_EOF' > /tmp/ab_agent_cfg.json\n{cfg_json}\nAB_CFG_EOF\n"
            '/opt/ab_agent/bin/ab_agent eval \'AB.Agent.CLI.run_json("/tmp/ab_agent_cfg.json")\''
        )
        run_res = await self.exec_as_agent(environment, command=cmd, env=run_env)

        # Populate Harbor AgentContext with exact, non-double-subtracted usage metrics.
        res_out = await self.exec_as_agent(
            environment,
            command=f"cat {shlex.quote(output_path)} 2>/dev/null || echo '{{}}'",
        )
        payload: dict = {}
        try:
            payload = json.loads((getattr(res_out, "stdout", "") or "{}").strip() or "{}")
            context.n_input_tokens = int(payload.get("uncached_input_tokens") or 0)
            context.n_cache_tokens = int(payload.get("cache_read_tokens") or 0)
            context.n_output_tokens = int(payload.get("output_tokens") or 0)
            if payload.get("cost_usd") is not None:
                context.cost_usd = float(payload["cost_usd"])
        except Exception:
            pass

        # Propagate non-completed runs cleanly so Harbor never treats failures as success.
        if getattr(run_res, "return_code", 0) != 0 or payload.get("status") != "completed":
            reason = payload.get("reason") or payload.get("status") or f"rc={getattr(run_res, 'return_code', 1)}"
            raise RuntimeError(f"ab_agent run did not complete: {reason}")
