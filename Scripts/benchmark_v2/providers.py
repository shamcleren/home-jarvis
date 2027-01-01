"""Multi-provider OpenAI-compatible HTTP adapter, token accounting, and cost estimation.

Pure Python 3 standard library only. Never logs or persists API keys.
"""

from __future__ import annotations

import json
import os
import platform
import re
from http.client import HTTPConnection, HTTPException, HTTPSConnection
from urllib.parse import urlparse


class ServiceError(Exception):
    """Raised when an upstream LLM provider returns a non-200 HTTP response."""


class RequestError(Exception):
    """Raised when building or sending an HTTP request fails locally."""


PROVIDERS = ("local", "gpt", "openai", "gemini", "compatible")

OPENAI_DEFAULT_URL = "https://api.openai.com/v1/chat/completions"
OPENAI_RESPONSES_URL = "https://api.openai.com/v1/responses"
GEMINI_OPENAI_COMPAT_URL = "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"

# Public reference pricing in USD per 1M tokens (input, output).
# Reference date: 2026-12-22. Estimates only; verify against provider billing.
PRICING_REFERENCE_DATE = "2026-12-22"
REFERENCE_PRICING_USD_PER_1M: dict[str, tuple[float, float]] = {
    "gpt-6-luna": (0.25, 2.00),
    "gpt-6.3-astra": (8.00, 40.00),
    "gpt-6.2-sol": (1.75, 14.00),
    "gpt-5.4-mini": (0.25, 2.00),
    "gpt-5.4": (2.50, 15.00),
    "gpt-4.1-mini": (0.40, 1.60),
    "gpt-4.1": (2.00, 8.00),
    "gpt-4o-mini": (0.15, 0.60),
    "gemini-helium": (1.50, 7.50),
    "gemini-4-neon": (3.00, 15.00),
    "gemini-2.5-flash": (0.30, 2.50),
    "gemini-2.5-pro": (1.25, 10.00),
}

_LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}
_BEARER_RE = re.compile(r"Bearer\s+\S+", re.IGNORECASE)
_KEY_RE = re.compile(r"(sk-[A-Za-z0-9_-]{8,}|AIza[A-Za-z0-9_-]{12,})")


def sanitize_error_text(text: str) -> str:
    """Strip any accidental secret-like tokens from error messages."""
    cleaned = _BEARER_RE.sub("Bearer [REDACTED]", text)
    cleaned = _KEY_RE.sub("[REDACTED]", cleaned)
    return cleaned[:240].strip()


def is_loopback_host(host: str | None) -> bool:
    if not host:
        return False
    normalized = host.strip().lower().strip("[]")
    return normalized in _LOOPBACK_HOSTS


def normalize_chat_url(raw_url: str) -> str:
    """Normalize a base URL to a full chat completions endpoint URL."""
    url = raw_url.strip()
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise ValueError(f"无效的 base-url：{raw_url}")
    path = parsed.path.rstrip("/")
    if not path:
        path = "/v1/chat/completions"
    elif path.endswith("/responses"):
        pass
    elif path.endswith("/v1") or path.endswith("/openai"):
        path = f"{path}/chat/completions"
    elif not path.endswith("/chat/completions"):
        # Preserve custom explicit paths only if they look like an endpoint;
        # otherwise append /chat/completions.
        if "/chat/completions" not in path:
            path = f"{path}/chat/completions"
    port_part = f":{parsed.port}" if parsed.port else ""
    host_part = f"[{parsed.hostname}]" if ":" in parsed.hostname else parsed.hostname
    return f"{parsed.scheme}://{host_part}{port_part}{path}"


def resolve_endpoint(options) -> dict:
    """Resolve scheme, host, port, path, api_key_env, and loopback flag."""
    provider = getattr(options, "provider", "local")
    base_url = getattr(options, "base_url", None)
    port = getattr(options, "port", 11434)
    api_key_env = getattr(options, "api_key_env", None)

    if provider == "local":
        if base_url:
            url = normalize_chat_url(base_url)
        else:
            if not 1 <= int(port) <= 65535:
                raise ValueError("无效端口")
            url = f"http://127.0.0.1:{int(port)}/v1/chat/completions"
        default_env = None
    elif provider in ("gpt", "openai"):
        url = normalize_chat_url(base_url) if base_url else OPENAI_DEFAULT_URL
        default_env = "OPENAI_API_KEY"
    elif provider == "gemini":
        url = normalize_chat_url(base_url) if base_url else GEMINI_OPENAI_COMPAT_URL
        default_env = "GEMINI_API_KEY"
    elif provider == "compatible":
        if not base_url:
            raise ValueError("provider=compatible 需要提供 --base-url")
        url = normalize_chat_url(base_url)
        default_env = api_key_env or "OPENAI_API_KEY"
    else:
        raise ValueError(f"不支持的 provider：{provider}")

    parsed = urlparse(url)
    resolved_env = api_key_env if api_key_env is not None else default_env
    loopback = is_loopback_host(parsed.hostname)
    return {
        "provider": provider,
        "scheme": parsed.scheme,
        "host": parsed.hostname,
        "port": parsed.port,
        "path": parsed.path or "/v1/chat/completions",
        "url": url,
        "api_key_env": resolved_env,
        "is_loopback": loopback,
    }


def validate_provider_access(options) -> dict:
    """Enforce --allow-paid for any non-loopback endpoint and check API key presence."""
    endpoint = resolve_endpoint(options)
    allow_paid = bool(getattr(options, "allow_paid", False))
    provider = endpoint["provider"]

    if not endpoint["is_loopback"] and not allow_paid:
        raise ValueError(
            f"访问远程端点 ({provider}) 需要 --allow-paid，可能产生费用"
        )

    env_name = endpoint["api_key_env"]
    if provider in ("gpt", "openai", "gemini"):
        if not env_name or not os.getenv(env_name):
            raise ValueError(
                f"请求 {provider} 需要设置环境变量 {env_name or 'API_KEY'} 并传入 --allow-paid"
            )
    elif provider == "compatible" and not endpoint["is_loopback"]:
        if env_name and not os.getenv(env_name):
            raise ValueError(f"请求 compatible 远程端点需要设置环境变量 {env_name}")
    return endpoint


def build_request_payload(
    options,
    turns: list[dict],
    tools: list[dict] | None = None,
    use_max_completion_tokens: bool = False,
    reasoning_effort_override: str | None = None,
    drop_temperature: bool = False,
) -> dict:
    """Build OpenAI-compatible Chat Completions request body.

    Notes:
    - For Gemini (`gemini-helium`, `gemini-4-neon`, etc.) on Google's official
      OpenAI-compatible endpoint, `--thinking-level` / `--reasoning-effort` is
      sent as `reasoning_effort` (which Google maps to native `thinkingLevel`
      on Gemini 3/4). `thinking_budget` is NEVER sent.
    - For OpenAI newer reasoning models, `max_tokens` falls back to
      `max_completion_tokens` when `use_max_completion_tokens=True`, and
      function-tool conflicts fall back to `reasoning_effort="none"`.
    """
    payload: dict = {
        "model": options.model,
        "messages": turns,
        "stream": False,
    }
    if tools:
        payload["tools"] = tools
        payload["tool_choice"] = "auto"

    provider = getattr(options, "provider", "local")
    reasoning_effort = getattr(options, "reasoning_effort", None)
    thinking_level = getattr(options, "thinking_level", None)

    if reasoning_effort_override is not None:
        payload["reasoning_effort"] = reasoning_effort_override
    elif provider == "gemini":
        level = thinking_level or reasoning_effort
        if level:
            payload["reasoning_effort"] = level
    else:
        if reasoning_effort:
            payload["reasoning_effort"] = reasoning_effort

    temperature = getattr(options, "temperature", None)
    if temperature is not None and not drop_temperature:
        payload["temperature"] = temperature

    if getattr(options, "no_think", False) and provider in ("local", "compatible"):
        payload["think"] = False
        payload["chat_template_kwargs"] = {"enable_thinking": False}

    max_tokens = getattr(options, "max_tokens", None)
    if isinstance(max_tokens, int) and max_tokens > 0:
        key = "max_completion_tokens" if use_max_completion_tokens else "max_tokens"
        payload[key] = max_tokens

    return payload


def derive_responses_endpoint(endpoint: dict) -> dict:
    """Derive the OpenAI /v1/responses endpoint metadata from a resolved endpoint."""
    derived = dict(endpoint)
    path = endpoint["path"]
    if path.endswith("/chat/completions"):
        new_path = path[: -len("/chat/completions")] + "/responses"
    elif path.endswith("/responses"):
        new_path = path
    else:
        parsed = urlparse(OPENAI_RESPONSES_URL)
        derived.update(
            scheme=parsed.scheme,
            host=parsed.hostname,
            port=parsed.port,
            path=parsed.path,
            url=OPENAI_RESPONSES_URL,
            is_loopback=is_loopback_host(parsed.hostname),
        )
        return derived
    port_part = f":{derived['port']}" if derived.get("port") else ""
    host_part = f"[{derived['host']}]" if ":" in derived["host"] else derived["host"]
    derived["path"] = new_path
    derived["url"] = f"{derived['scheme']}://{host_part}{port_part}{new_path}"
    return derived


def build_responses_payload(
    options,
    turns: list[dict],
    tools: list[dict] | None = None,
) -> dict:
    """Convert Chat Completions turns & tools into an OpenAI /v1/responses payload."""
    instructions_parts: list[str] = []
    input_items: list[dict] = []

    for msg in turns:
        role = msg.get("role")
        content = msg.get("content")
        if role == "system":
            if content:
                instructions_parts.append(str(content))
            continue

        if role == "user":
            input_items.append({"role": "user", "content": "" if content is None else str(content)})
            continue

        if role == "assistant":
            if content:
                input_items.append({"role": "assistant", "content": str(content)})
            for idx, tc in enumerate(msg.get("tool_calls") or []):
                fn = tc.get("function") or {}
                raw_args = fn.get("arguments", "{}")
                args_str = raw_args if isinstance(raw_args, str) else json.dumps(raw_args, ensure_ascii=False)
                input_items.append(
                    {
                        "type": "function_call",
                        "call_id": str(tc.get("id") or f"call_{idx}"),
                        "name": str(fn.get("name") or ""),
                        "arguments": args_str,
                    }
                )
            continue

        if role == "tool":
            out_str = content if isinstance(content, str) else json.dumps(content, ensure_ascii=False)
            input_items.append(
                {
                    "type": "function_call_output",
                    "call_id": str(msg.get("tool_call_id") or ""),
                    "output": out_str,
                }
            )

    payload: dict = {
        "model": options.model,
        "input": input_items,
    }
    if instructions_parts:
        payload["instructions"] = "\n\n".join(instructions_parts)

    if tools:
        flat_tools: list[dict] = []
        for tool in tools:
            if tool.get("type") == "function" and isinstance(tool.get("function"), dict):
                fn = tool["function"]
                item = {
                    "type": "function",
                    "name": fn["name"],
                    "description": fn.get("description", ""),
                    "parameters": fn.get("parameters", {"type": "object", "properties": {}}),
                }
                flat_tools.append(item)
            else:
                flat_tools.append(tool)
        payload["tools"] = flat_tools
        payload["tool_choice"] = "auto"

    reasoning_effort = getattr(options, "reasoning_effort", None)
    if reasoning_effort:
        payload["reasoning"] = {"effort": reasoning_effort}

    max_tokens = getattr(options, "max_tokens", None)
    if isinstance(max_tokens, int) and max_tokens > 0:
        payload["max_output_tokens"] = max_tokens

    return payload


def normalize_responses_output(data: dict) -> dict:
    """Normalize an OpenAI /v1/responses body back into Chat Completions shape."""
    output_items = data.get("output") or []
    text_parts: list[str] = []
    tool_calls: list[dict] = []

    for idx, item in enumerate(output_items):
        if not isinstance(item, dict):
            continue
        itype = item.get("type")
        if itype == "message":
            content = item.get("content")
            if isinstance(content, str):
                text_parts.append(content)
            elif isinstance(content, list):
                for block in content:
                    if not isinstance(block, dict):
                        continue
                    btype = block.get("type")
                    if btype in ("output_text", "text") and isinstance(block.get("text"), str):
                        text_parts.append(block["text"])
        elif itype == "function_call":
            raw_args = item.get("arguments", "{}")
            args_str = raw_args if isinstance(raw_args, str) else json.dumps(raw_args, ensure_ascii=False)
            tool_calls.append(
                {
                    "id": str(item.get("call_id") or item.get("id") or f"call_{idx}"),
                    "type": "function",
                    "function": {
                        "name": str(item.get("name") or ""),
                        "arguments": args_str,
                    },
                }
            )

    if not text_parts and isinstance(data.get("output_text"), str):
        text_parts.append(data["output_text"])

    message: dict = {"role": "assistant", "content": "".join(text_parts)}
    if tool_calls:
        message["tool_calls"] = tool_calls

    if tool_calls:
        finish_reason = "tool_calls"
    elif data.get("status") == "incomplete":
        finish_reason = "length"
    else:
        finish_reason = "stop"

    normalized: dict = {
        "id": data.get("id"),
        "model": data.get("model"),
        "choices": [{"index": 0, "finish_reason": finish_reason, "message": message}],
    }

    raw_usage = data.get("usage")
    if isinstance(raw_usage, dict):
        usage: dict[str, int] = {}
        prompt_t = raw_usage.get("input_tokens", raw_usage.get("prompt_tokens"))
        completion_t = raw_usage.get("output_tokens", raw_usage.get("completion_tokens"))
        total_t = raw_usage.get("total_tokens")
        if type(prompt_t) is int:
            usage["prompt_tokens"] = prompt_t
        if type(completion_t) is int:
            usage["completion_tokens"] = completion_t
        if type(total_t) is int:
            usage["total_tokens"] = total_t
        elif "prompt_tokens" in usage and "completion_tokens" in usage:
            usage["total_tokens"] = usage["prompt_tokens"] + usage["completion_tokens"]
        if usage:
            normalized["usage"] = usage

    return normalized


def _open_connection(endpoint: dict, timeout: int, http_conn_cls, https_conn_cls):
    host = endpoint["host"]
    port = endpoint["port"]
    if endpoint["scheme"] == "https":
        if port is not None:
            return https_conn_cls(host, port, timeout=timeout)
        return https_conn_cls(host, timeout=timeout)
    if port is not None:
        return http_conn_cls(host, port, timeout=timeout)
    return http_conn_cls(host, timeout=timeout)


def _should_retry_max_completion_tokens(status: int, body_text: str, payload: dict) -> bool:
    if status != 400 or "max_tokens" not in payload:
        return False
    lower = body_text.lower()
    return (
        "max_completion_tokens" in lower
        or ("unsupported parameter" in lower and "max_tokens" in lower)
    )


def _should_retry_reasoning_effort_none(
    provider: str,
    status: int,
    body_text: str,
    payload: dict,
) -> bool:
    if provider not in ("gpt", "openai") or status != 400:
        return False
    if payload.get("reasoning_effort") == "none":
        return False
    lower = body_text.lower()
    return (
        "function tools conflict" in lower
        or ("reasoning_effort" in lower and "none" in lower)
    )


def _should_retry_drop_temperature(
    provider: str,
    status: int,
    body_text: str,
    payload: dict,
) -> bool:
    if provider not in ("gpt", "openai") or status != 400 or "temperature" not in payload:
        return False
    lower = body_text.lower()
    return "temperature" in lower and (
        "unsupported" in lower or "not supported" in lower or "only the default" in lower
    )


def _should_switch_to_responses(
    provider: str,
    api_mode: str,
    status: int,
    body_text: str,
    payload: dict,
    had_tools_conflict: bool,
    explicit_reasoning_effort: str | None,
) -> bool:
    if provider not in ("gpt", "openai") or api_mode != "auto" or status != 400:
        return False
    lower = body_text.lower()
    mentions_responses = "/v1/responses" in lower or "responses api" in lower
    tools_conflict = "function tools conflict" in lower
    none_rejected = (
        payload.get("reasoning_effort") == "none"
        and "reasoning_effort" in lower
        and ("unsupported" in lower or "not supported" in lower or "invalid" in lower or "supported values" in lower)
    )
    if none_rejected and (had_tools_conflict or bool(payload.get("tools"))):
        return True
    if explicit_reasoning_effort and explicit_reasoning_effort != "none" and (tools_conflict or mentions_responses):
        return True
    if mentions_responses and not ("'none'" in lower or '"none"' in lower):
        return True
    return False


def _send_json_post(
    endpoint: dict,
    payload: dict,
    headers: dict,
    timeout: int,
    http_conn_cls,
    https_conn_cls,
) -> tuple[int, bytes]:
    try:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    except (TypeError, ValueError) as exc:
        raise RequestError(
            f"{type(exc).__name__}: {sanitize_error_text(str(exc))}"
        ) from exc
    connection = _open_connection(endpoint, timeout, http_conn_cls, https_conn_cls)
    try:
        try:
            connection.request("POST", endpoint["path"], body, headers)
            response = connection.getresponse()
            raw = response.read(2_097_152)
            return response.status, raw
        except (OSError, HTTPException):
            raise
        except Exception as exc:
            raise RequestError(
                f"{type(exc).__name__}: {sanitize_error_text(str(exc))}"
            ) from exc
    finally:
        connection.close()


def _request_responses(
    options,
    endpoint: dict,
    turns: list[dict],
    tools: list[dict] | None,
    headers: dict,
    timeout: int,
    http_conn_cls,
    https_conn_cls,
) -> dict:
    resp_endpoint = derive_responses_endpoint(endpoint)
    payload = build_responses_payload(options, turns, tools=tools)
    status, raw = _send_json_post(resp_endpoint, payload, headers, timeout, http_conn_cls, https_conn_cls)
    if status != 200:
        text = raw.decode("utf-8", errors="replace") if isinstance(raw, (bytes, bytearray)) else str(raw)
        detail = sanitize_error_text(text)
        raise ServiceError(f"HTTP {status}" + (f": {detail}" if detail else ""))
    return normalize_responses_output(json.loads(raw))


def request_completion(
    options,
    turns: list[dict],
    tools: list[dict] | None = None,
    *,
    timeout: int = 45,
    http_conn_cls=HTTPConnection,
    https_conn_cls=HTTPSConnection,
) -> dict:
    """Execute a Chat Completions (or OpenAI /v1/responses) request with auto-fallback."""
    endpoint = resolve_endpoint(options)
    headers = {"Content-Type": "application/json"}
    env_name = endpoint["api_key_env"]
    if env_name and not (endpoint["provider"] == "local" and not os.getenv(env_name)):
        api_key = os.getenv(env_name)
        if api_key:
            headers["Authorization"] = "Bearer " + api_key

    api_mode = getattr(options, "api_mode", "auto") or "auto"
    if api_mode == "responses" or endpoint["path"].endswith("/responses"):
        return _request_responses(
            options, endpoint, turns, tools, headers, timeout, http_conn_cls, https_conn_cls
        )

    use_mct = False
    reasoning_override: str | None = None
    drop_temperature = False
    had_tools_conflict = False
    explicit_reasoning = getattr(options, "reasoning_effort", None)

    for attempt in range(4):
        payload = build_request_payload(
            options,
            turns,
            tools=tools,
            use_max_completion_tokens=use_mct,
            reasoning_effort_override=reasoning_override,
            drop_temperature=drop_temperature,
        )
        status, raw = _send_json_post(endpoint, payload, headers, timeout, http_conn_cls, https_conn_cls)
        if status == 200:
            return json.loads(raw)

        text = raw.decode("utf-8", errors="replace") if isinstance(raw, (bytes, bytearray)) else str(raw)
        if "function tools conflict" in text.lower():
            had_tools_conflict = True

        if _should_switch_to_responses(
            endpoint["provider"],
            api_mode,
            status,
            text,
            payload,
            had_tools_conflict,
            explicit_reasoning,
        ):
            return _request_responses(
                options, endpoint, turns, tools, headers, timeout, http_conn_cls, https_conn_cls
            )

        if attempt < 3:
            retried = False
            if not use_mct and _should_retry_max_completion_tokens(status, text, payload):
                use_mct = True
                retried = True
            if reasoning_override != "none" and _should_retry_reasoning_effort_none(
                endpoint["provider"], status, text, payload
            ):
                reasoning_override = "none"
                retried = True
            if not drop_temperature and _should_retry_drop_temperature(
                endpoint["provider"], status, text, payload
            ):
                drop_temperature = True
                retried = True
            if retried:
                continue

        detail = sanitize_error_text(text)
        raise ServiceError(f"HTTP {status}" + (f": {detail}" if detail else ""))
    raise ServiceError("HTTP 400")


def extract_usage(response: dict) -> dict[str, int]:
    """Extract normalized token usage counts from a Chat Completions response."""
    usage = response.get("usage")
    if not isinstance(usage, dict):
        return {}
    out: dict[str, int] = {}
    prompt = usage.get("prompt_tokens", usage.get("input_tokens"))
    completion = usage.get("completion_tokens", usage.get("output_tokens"))
    total = usage.get("total_tokens")
    if type(prompt) is int:
        out["promptTokens"] = prompt
    if type(completion) is int:
        out["completionTokens"] = completion
    if type(total) is int:
        out["totalTokens"] = total
    elif "promptTokens" in out and "completionTokens" in out:
        out["totalTokens"] = out["promptTokens"] + out["completionTokens"]
    return out


def lookup_pricing(model: str) -> tuple[float, float] | None:
    """Look up reference USD/1M pricing by exact or prefix model match."""
    lower = model.strip().lower()
    if lower in REFERENCE_PRICING_USD_PER_1M:
        return REFERENCE_PRICING_USD_PER_1M[lower]
    for prefix, rates in sorted(
        REFERENCE_PRICING_USD_PER_1M.items(), key=lambda kv: len(kv[0]), reverse=True
    ):
        if lower.startswith(prefix):
            return rates
    return None


def estimate_cost_usd(
    provider: str,
    model: str,
    prompt_tokens: int,
    completion_tokens: int,
) -> float | None:
    """Estimate cost in USD using built-in reference pricing. Local models return 0.0."""
    if provider == "local":
        return 0.0
    rates = lookup_pricing(model)
    if rates is None:
        return None
    in_rate, out_rate = rates
    cost = (prompt_tokens * in_rate + completion_tokens * out_rate) / 1_000_000.0
    return round(cost, 6)


def collect_runtime_metadata(options) -> dict:
    """Collect safe, non-PII hardware & runtime metadata for benchmark reports."""
    endpoint = resolve_endpoint(options)
    return {
        "where": "local" if endpoint["is_loopback"] else "cloud",
        "provider": endpoint["provider"],
        "os": platform.system(),
        "arch": platform.machine(),
        "python": platform.python_version(),
        "pricingReferenceDate": PRICING_REFERENCE_DATE,
    }
