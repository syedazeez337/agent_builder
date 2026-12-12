"""Harbor BaseInstalledAgent adapter for Agent Builder (`ab-agent`).

Ready for Hugging Face `harness-hub/harness-leaderboard` (Terminal-Bench / DeepSWE)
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
        wall_ms: int = 1_800_000,
        **kwargs,
    ) -> None:
        super().__init__(*args, **kwargs)
        self.release_tarball = release_tarball or os.environ.get("AB_AGENT_RELEASE_TARBALL")
        self.mode = mode
        self.reasoning_effort = reasoning_effort
        self.api_base = api_base or os.environ.get("OPENROUTER_ENDPOINT")
        self.max_turns = max_turns
        self.wall_ms = wall_ms

    async def install(self, environment: BaseEnvironment) -> None:
        if not self.release_tarball:
            raise ValueError(
                "Set AB_AGENT_RELEASE_TARBALL or pass release_tarball=<path> to a built "
                "`MIX_ENV=prod mix release ab_agent` archive."
            )
        remote_tar = "/tmp/ab_agent_release.tar.gz"
        await environment.upload_file(Path(self.release_tarball), remote_tar)
        await self.exec_as_root(
            environment,
            command=(
                "mkdir -p /opt/ab_agent && "
                f"tar -xzf {shlex.quote(remote_tar)} -C /opt/ab_agent && "
                f"rm -f {shlex.quote(remote_tar)}"
            ),
        )

    @with_prompt_template
    async def run(
        self,
        instruction: str,
        environment: BaseEnvironment,
        context: AgentContext,
    ) -> None:
        model_name = (self.model_name or os.environ.get("OPENROUTER_MODEL") or "").strip()
        if model_name.startswith("openrouter/"):
            model_name = model_name[len("openrouter/") :]

        provider = "failover"
        endpoint = self.api_base
        if endpoint and "openrouter.ai" not in endpoint:
            provider = "openai_compatible"

        cfg = {
            "mode": self.mode,
            "shell_backend": "elish",
            "provider": provider,
            "model": model_name,
            "worktree": "/app",
            "root": "/tmp/ab_agent_home",
            "task": instruction,
            "output_path": "/tmp/ab_agent_result.json",
            "max_turns": self.max_turns,
            "max_tokens": 20_000_000,
            "wall_ms": self.wall_ms,
        }
        if self.reasoning_effort:
            cfg["reasoning_effort"] = self.reasoning_effort
        if endpoint:
            cfg["endpoint"] = endpoint

        cfg_json = json.dumps(cfg)
        env_exports = [
            "export ELIXIR_ERL_OPTIONS=+fnu",
            f"export OPENROUTER_MODEL={shlex.quote(model_name)}",
        ]
        if os.environ.get("OPENROUTER_API_KEY"):
            env_exports.append(f"export OPENROUTER_API_KEY={shlex.quote(os.environ['OPENROUTER_API_KEY'])}")
        if os.environ.get("OPENAI_API_KEY"):
            env_exports.append(f"export NUMES_API_KEY={shlex.quote(os.environ['OPENAI_API_KEY'])}")

        cmd = (
            "; ".join(env_exports)
            + f"; cat << 'AB_CFG_EOF' > /tmp/ab_agent_cfg.json\n{cfg_json}\nAB_CFG_EOF\n"
            + '/opt/ab_agent/bin/ab_agent eval \'AB.Agent.CLI.run_json("/tmp/ab_agent_cfg.json")\''
        )
        await self.exec_as_agent(environment, command=cmd)

        # Populate Harbor AgentContext with truthful metrics from ab_agent_result.json
        res_out = await self.exec_as_agent(
            environment,
            command="cat /tmp/ab_agent_result.json 2>/dev/null || echo '{}'",
        )
        try:
            payload = json.loads((res_out.stdout or "{}").strip() or "{}")
            context.n_input_tokens = int(payload.get("input_tokens") or 0)
            context.n_cache_tokens = int(payload.get("cache_read_tokens") or 0)
            total_tok = int(payload.get("tokens") or 0)
            context.n_output_tokens = max(
                total_tok - context.n_input_tokens - context.n_cache_tokens, 0
            )
            if payload.get("cost_usd") is not None:
                context.cost_usd = float(payload["cost_usd"])
        except Exception:
            pass
