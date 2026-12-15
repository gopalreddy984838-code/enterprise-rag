"""OpenAI-compatible clients for the internal LiteLLM Proxy.

LiteLLM routes model aliases to AICredits AI. Provider model IDs and fallback
choices are configured in litellm_config.yaml / environment variables.
"""
from langchain_openai import ChatOpenAI
from openai import AsyncOpenAI, OpenAI

from app.config import settings


def _client_kwargs() -> dict:
    return {
        "api_key": settings.LITELLM_MASTER_KEY,
        "base_url": settings.LITELLM_PROXY_URL.rstrip("/"),
    }


litellm_client = OpenAI(**_client_kwargs())


def get_langchain_llm(feature: str = "rag", model_alias: str | None = None) -> ChatOpenAI:
    """Return a LangChain chat model routed through LiteLLM.

    `feature` is retained for call-site compatibility and tracing metadata can
    be added at the gateway later. The configured model alias defaults to chat.
    """
    return ChatOpenAI(
        **_client_kwargs(),
        model=model_alias or settings.LITELLM_CHAT_ALIAS,
    )


def get_async_openai_client(feature: str = "rag") -> AsyncOpenAI:
    """Return an async OpenAI-compatible client connected to LiteLLM Proxy."""
    return AsyncOpenAI(**_client_kwargs())


def extract_cache_status(response) -> str:
    """Read a LiteLLM cache status header when caching is enabled; otherwise MISS."""
    for attr in ("_raw_response", "_response", "_http_response", "headers"):
        raw = getattr(response, attr, None)
        if raw is not None:
            headers = getattr(raw, "headers", raw if isinstance(raw, dict) else None)
            if headers is not None:
                status = headers.get("x-litellm-cache-status", "")
                if status:
                    return status.upper()
    return "MISS"
