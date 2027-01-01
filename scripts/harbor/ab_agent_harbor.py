"""Harbor BaseInstalledAgent adapter for Agent Builder (`ab-agent`).

Designed for Hugging Face `harness-hub/harness-leaderboard` (Terminal-Bench / DeepSWE)
using a self-contained pure-BEAM OTP release (`MIX_ENV=prod mix release ab_agent`).
"""

from __future__ import annotations

import json
import os
import shlex
from pathlib import Path
from typing import Any

from harbor.agents.installed.base import BaseInstalledAgent, with_prompt_template
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext


class ABAgentHarbor(BaseInstalledAgent):
    """Runs the pure-Elixir `ab_agent` OTP release inside Harbor containers."""

    SUPPORTS_ATIF = True

    @staticmethod
    def name() -> str:
        return "ab-agent"

    def version(self) -> str | None:
        return "0.4.0-v10"

    def __init__(
        self,
        *args,
        release_tarball: str | None = None,
        mode: str = "native",
        tool_preset: str = "flagship",
        reasoning_effort: str | None = None,
        verify_completion: bool = True,
        adversarial_audit: bool | None = None,
        api_base: str | None = None,
        max_turns: int | None = None,
        max_tokens: int | None = None,
        context_tokens: int | None = None,
        max_output_tokens: int | None = None,
        wall_ms: int | None = None,
        **kwargs,
    ) -> None:
        super().__init__(*args, **kwargs)
        self.release_tarball = release_tarball or os.environ.get("AB_AGENT_RELEASE_TARBALL")
        self.mode = mode
        self.tool_preset = tool_preset
        self.reasoning_effort = (
            reasoning_effort
            if reasoning_effort is not None
            else os.environ.get("AB_AGENT_REASONING_EFFORT", "adaptive")
        )
        self.verify_completion = verify_completion
        self.adversarial_audit = (
            adversarial_audit
            if adversarial_audit is not None
            else os.environ.get("AB_AGENT_ADVERSARIAL_AUDIT", "").lower() in ("1", "true", "yes")
        )
        self.api_base = (
            api_base
            or os.environ.get("OPENAI_BASE_URL")
            or os.environ.get("OPENROUTER_ENDPOINT")
        )
        self.max_turns = max_turns
        self.max_tokens = max_tokens
        self.context_tokens = context_tokens
        self.max_output_tokens = max_output_tokens
        self.wall_ms = wall_ms

    async def install(self, environment: BaseEnvironment) -> None:
        if not self.release_tarball:
            raise ValueError(
                "Set AB_AGENT_RELEASE_TARBALL or pass release_tarball=<path> to a built "
                "Linux `MIX_ENV=prod mix release ab_agent` archive matching container libc."
            )
        remote_tar = "/tmp/ab_agent_release.tar.gz"
        await environment.upload_file(Path(self.release_tarball), remote_tar)

        host_ca = os.environ.get("SSL_CERT_FILE")
        if host_ca and Path(host_ca).is_file():
            await environment.upload_file(Path(host_ca), "/tmp/ab_host_ca.pem")
            await self.exec_as_root(
                environment,
                command=(
                    "mkdir -p /etc/ssl/certs && "
                    "cat /tmp/ab_host_ca.pem >> /etc/ssl/certs/ca-certificates.crt && "
                    "rm -f /tmp/ab_host_ca.pem"
                ),
            )

        res = await self.exec_as_root(
            environment,
            command=(
                "mkdir -p /opt/ab_agent && "
                f"tar -xzf {shlex.quote(remote_tar)} -C /opt/ab_agent && "
                f"rm -f {shlex.quote(remote_tar)} && "
                "ELIXIR_ERL_OPTIONS=+fnu /opt/ab_agent/bin/ab_agent eval 'AB.Agent.Diagnostics.preflight_cli()'"
            ),
        )
        if getattr(res, "return_code", 0) != 0:
            raise RuntimeError(
                f"ab_agent preflight failed (rc={res.return_code}): {res.stderr or res.stdout}"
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
        model_name = (
            raw_model[len("openrouter/") :] if raw_model.startswith("openrouter/") else raw_model
        )

        # Pin exact provider and endpoint without cross-provider failover for leaderboard parity.
        endpoint = self.api_base
        if endpoint and "openrouter.ai" not in endpoint:
            provider = "openai_compatible"
        elif os.environ.get("OPENROUTER_API_KEY"):
            provider = "openai_compatible"
            endpoint = endpoint or "https://openrouter.ai/api/v1/chat/completions"
        else:
            provider = "openai_compatible"

        # Derive task-aware deadline from explicit wall_ms, env override, or Harbor timeout (with 45s grace).
        env_wall_ms = os.environ.get("AB_AGENT_WALL_MS")
        harbor_timeout_s = (
            getattr(self, "timeout_sec", None)
            or getattr(environment, "agent_timeout_sec", None)
            or getattr(environment, "timeout_sec", None)
            or (
                int(os.environ["HARBOR_AGENT_TIMEOUT_SEC"])
                if os.environ.get("HARBOR_AGENT_TIMEOUT_SEC", "").isdigit()
                else None
            )
        )
        if self.wall_ms is not None:
            effective_wall_ms = int(self.wall_ms)
        elif env_wall_ms and env_wall_ms.isdigit():
            effective_wall_ms = int(env_wall_ms)
        elif harbor_timeout_s:
            effective_wall_ms = max(int(harbor_timeout_s) - 45, 30) * 1_000
        else:
            # Default to 855s (14m15s) so internal wrap-up fires before standard 900s Harbor task timeouts.
            effective_wall_ms = 855_000

        # Stream trajectory directly into Harbor's mounted /logs/agent so partial
        # turns, timing spans, and cost survive even on external CancelledError.
        trajectory_path = "/logs/agent/ab_agent_trajectory.jsonl"
        output_path = "/logs/agent/ab_agent_result.json"

        cfg: dict[str, Any] = {
            "mode": self.mode,
            "tool_preset": self.tool_preset,
            "shell_backend": "elish",
            "provider": provider,
            "model": model_name,
            "worktree": worktree,
            "root": "/tmp/ab_agent_home",
            "task": instruction,
            "output_path": output_path,
            "trajectory_path": trajectory_path,
            "adversarial_audit": self.adversarial_audit,
            "wall_ms": effective_wall_ms,
            "allow_reasoning_effort": True,
            "adaptive_reasoning": self.reasoning_effort == "adaptive",
            "verify_completion": self.verify_completion,
            "exit_on_failure": True,
        }
        if self.max_turns is not None:
            cfg["max_turns"] = int(self.max_turns)
        else:
            cfg["max_turns"] = "infinity"
        if self.max_tokens is not None:
            cfg["max_tokens"] = int(self.max_tokens)
        else:
            cfg["max_tokens"] = "infinity"
        if self.context_tokens is not None:
            cfg["context_tokens"] = int(self.context_tokens)
        if self.max_output_tokens is not None:
            cfg["max_output_tokens"] = int(self.max_output_tokens)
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
        # Map OPENROUTER_API_KEY to OPENAI_API_KEY when targeting OpenRouter via openai_compatible.
        if (
            "OPENAI_API_KEY" not in run_env
            and "OPENROUTER_API_KEY" in run_env
            and endpoint
            and "openrouter.ai" in endpoint
        ):
            run_env["OPENAI_API_KEY"] = run_env["OPENROUTER_API_KEY"]

        cfg_json = json.dumps(cfg)
        cmd = (
            "mkdir -p /logs/agent\n"
            f"cat << 'AB_CFG_EOF' > /tmp/ab_agent_cfg.json\n{cfg_json}\nAB_CFG_EOF\n"
            '/opt/ab_agent/bin/ab_agent eval \'AB.Agent.CLI.run_json("/tmp/ab_agent_cfg.json")\''
        )
        run_rc = 0
        run_err: BaseException | None = None
        local_res_path = self.logs_dir / "ab_agent_result.json"
        local_traj_path = self.logs_dir / "ab_agent_trajectory.jsonl"
        payload: dict[str, Any] = {}
        try:
            run_res = await self.exec_as_agent(environment, command=cmd, env=run_env)
            run_rc = getattr(run_res, "return_code", 0)
        except BaseException as exc:
            run_rc = 1
            run_err = exc
        finally:
            # Prefer already-mounted host files in self.logs_dir; fall back to container download.
            if local_res_path.is_file():
                try:
                    loaded = json.loads(local_res_path.read_text(encoding="utf-8", errors="replace"))
                    if isinstance(loaded, dict):
                        payload = loaded
                except Exception:
                    payload = {}
            elif run_err is None or not isinstance(run_err, BaseException) or isinstance(run_err, Exception):
                payload = await self._collect_json_artifact(environment, output_path, local_res_path)

            if not local_traj_path.is_file() and (run_err is None or isinstance(run_err, Exception)):
                await self._collect_text_artifact(environment, trajectory_path, local_traj_path)

            # Recover accounting from incremental JSONL stream if result.json was not written.
            stream_totals = self._summarize_jsonl_stream(local_traj_path)
            if not payload and stream_totals["turns"] > 0:
                payload = {
                    "status": "interrupted",
                    "turns": stream_totals["turns"],
                    "input_tokens": stream_totals["input_tokens"],
                    "uncached_input_tokens": stream_totals["uncached_input_tokens"],
                    "cache_read_tokens": stream_totals["cache_read_tokens"],
                    "output_tokens": stream_totals["output_tokens"],
                    "cost_usd": stream_totals["cost_usd"],
                }

            # Harbor 0.27.0 defines n_input_tokens as TOTAL input tokens (including cached tokens).
            if payload:
                total_in = int(
                    payload.get("input_tokens")
                    or (
                        int(payload.get("uncached_input_tokens") or 0)
                        + int(payload.get("cache_read_tokens") or 0)
                    )
                )
                context.n_input_tokens = total_in
                context.n_cache_tokens = int(payload.get("cache_read_tokens") or 0)
                context.n_output_tokens = int(payload.get("output_tokens") or 0)
                if payload.get("cost_usd") is not None:
                    context.cost_usd = float(payload["cost_usd"])

            # Export Harbor-validated ATIF-v1.6 trajectory.json alongside native JSONL.
            self._write_atif_trajectory(local_traj_path, payload, model_name, instruction)

        if run_err is not None and not isinstance(run_err, Exception):
            raise run_err

        # Propagate non-completed runs cleanly so Harbor never treats failures as success.
        if run_rc != 0 or payload.get("status") != "completed":
            if run_err is not None and not payload.get("reason"):
                raise run_err
            reason = payload.get("reason") or payload.get("status") or f"rc={run_rc}"
            raise RuntimeError(f"ab_agent run did not complete: {reason}")

    def _summarize_jsonl_stream(self, jsonl_path: Path) -> dict[str, Any]:
        totals: dict[str, Any] = {
            "turns": 0,
            "input_tokens": 0,
            "uncached_input_tokens": 0,
            "cache_read_tokens": 0,
            "output_tokens": 0,
            "cost_nano_usd": 0,
            "cost_usd": None,
        }
        if not jsonl_path.is_file():
            return totals
        for line in jsonl_path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                ev = json.loads(line)
            except Exception:
                continue
            if ev.get("type") == "model_turn":
                unc = int(ev.get("uncached_input_tokens") or 0)
                cac = int(ev.get("cache_read_tokens") or 0)
                out = int(ev.get("output_tokens") or 0)
                cost = int(ev.get("cost_nano_usd") or 0)
                totals["turns"] += 1
                totals["uncached_input_tokens"] += unc
                totals["cache_read_tokens"] += cac
                totals["input_tokens"] += unc + cac
                totals["output_tokens"] += out
                totals["cost_nano_usd"] += cost
        if totals["cost_nano_usd"] > 0:
            totals["cost_usd"] = round(totals["cost_nano_usd"] / 1_000_000_000.0, 8)
        return totals

    async def _collect_json_artifact(
        self, environment: BaseEnvironment, remote_path: str, local_path: Path
    ) -> dict[str, Any]:
        raw = await self._collect_text_artifact(environment, remote_path, local_path)
        if not raw:
            return {}
        try:
            data = json.loads(raw)
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}

    async def _collect_text_artifact(
        self, environment: BaseEnvironment, remote_path: str, local_path: Path
    ) -> str:
        if hasattr(environment, "download_file"):
            try:
                await environment.download_file(remote_path, local_path)
                if local_path.is_file():
                    return local_path.read_text(encoding="utf-8", errors="replace")
            except Exception:
                pass
        try:
            out = await environment.exec(f"cat {shlex.quote(remote_path)} 2>/dev/null || true")
            raw = getattr(out, "stdout", "") or ""
            if raw:
                local_path.write_text(raw, encoding="utf-8")
            return raw
        except Exception:
            return ""

    def _write_atif_trajectory(
        self,
        jsonl_path: Path,
        payload: dict[str, Any],
        model_name: str,
        instruction: str,
    ) -> None:
        if not jsonl_path.is_file():
            return
        events: list[dict[str, Any]] = []
        for line in jsonl_path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                events.append(json.loads(line))
            except Exception:
                continue
        if not events:
            return

        steps: list[dict[str, Any]] = [
            {
                "step_id": 1,
                "source": "user",
                "message": instruction,
            }
        ]
        step_id = 2
        for ev in events:
            et = ev.get("type")
            if et == "model_turn":
                step: dict[str, Any] = {
                    "step_id": step_id,
                    "timestamp": ev.get("timestamp"),
                    "source": "agent",
                    "model_name": model_name,
                    "message": f"turn {ev.get('turn')} ({ev.get('stop_reason')})",
                    "metrics": {
                        "prompt_tokens": int(ev.get("uncached_input_tokens") or 0)
                        + int(ev.get("cache_read_tokens") or 0),
                        "completion_tokens": int(ev.get("output_tokens") or 0),
                        "cached_tokens": int(ev.get("cache_read_tokens") or 0),
                        "cost_usd": round(int(ev.get("cost_nano_usd") or 0) / 1_000_000_000.0, 8),
                    },
                    "extra": {
                        "model_ms": ev.get("model_ms"),
                        "ttft_ms": ev.get("ttft_ms"),
                        "journal_ms": ev.get("journal_ms"),
                        "reasoning_tokens": ev.get("reasoning_tokens"),
                    },
                }
                steps.append(step)
                step_id += 1
            elif et == "tool_call":
                call_id = str(ev.get("call_id") or f"call_{step_id}")
                tool_name = str(ev.get("tool") or "bash")
                args = ev.get("arguments")
                if not isinstance(args, dict):
                    args = {}
                obs_parts = [f"status={ev.get('status')}"]
                if ev.get("exit_code") is not None:
                    obs_parts.append(f"exit_code={ev.get('exit_code')}")
                if ev.get("error_class"):
                    obs_parts.append(f"error_class={ev.get('error_class')}")
                if ev.get("output_preview"):
                    obs_parts.append(str(ev.get("output_preview")))
                steps.append(
                    {
                        "step_id": step_id,
                        "timestamp": ev.get("timestamp"),
                        "source": "agent",
                        "model_name": model_name,
                        "message": "",
                        "tool_calls": [
                            {
                                "tool_call_id": call_id,
                                "function_name": tool_name,
                                "arguments": args,
                            }
                        ],
                        "observation": {
                            "results": [
                                {
                                    "source_call_id": call_id,
                                    "content": " | ".join(obs_parts),
                                    "extra": {
                                        "tool": tool_name,
                                        "status": ev.get("status"),
                                        "duration_ms": ev.get("duration_ms"),
                                        "exit_code": ev.get("exit_code"),
                                        "error_class": ev.get("error_class"),
                                    },
                                }
                            ]
                        },
                    }
                )
                step_id += 1

        total_in = int(payload.get("input_tokens") or 0)
        traj_doc: dict[str, Any] = {
            "schema_version": "ATIF-v1.6",
            "session_id": str(payload.get("run_id") or "ab-agent"),
            "agent": {
                "name": self.name(),
                "version": self.version() or "0.2.0",
                "model_name": model_name,
            },
            "steps": steps,
            "final_metrics": {
                "total_prompt_tokens": total_in,
                "total_completion_tokens": int(payload.get("output_tokens") or 0),
                "total_cached_tokens": int(payload.get("cache_read_tokens") or 0),
                "total_cost_usd": float(payload.get("cost_usd") or 0.0),
                "total_steps": len(steps),
            },
        }
        (self.logs_dir / "trajectory.json").write_text(
            json.dumps(traj_doc, indent=2), encoding="utf-8"
        )
