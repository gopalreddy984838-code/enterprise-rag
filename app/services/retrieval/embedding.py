import logfire
import requests
from tenacity import before_sleep_log, retry, stop_after_attempt, wait_exponential

from app.config import settings

BATCH_SIZE = 64
_EMBEDDING_DIM = 768
_JINA_EMBEDDING_URL = "https://api.jina.ai/v1/embeddings"
_JINA_MODEL = "jina-embeddings-v3"

# 768-dimensional SentenceTransformer model to match the existing Qdrant collection.
# Do not change this model without re-indexing the collection.
_FALLBACK_MODEL = "BAAI/bge-base-en-v1.5"

_active_model = None
_model_type: str | None = None  # "jina" or "fallback"


def _load_fallback():
    """Load the local 768-dimensional fallback model."""
    from sentence_transformers import SentenceTransformer

    logfire.info(
        f"Loading fallback embedding model ({_FALLBACK_MODEL}, "
        f"{_EMBEDDING_DIM}-dim)."
    )
    model = SentenceTransformer(_FALLBACK_MODEL)
    actual_dim = model.get_sentence_embedding_dimension()
    if actual_dim != _EMBEDDING_DIM:
        raise RuntimeError(
            f"Fallback model dimension mismatch: expected {_EMBEDDING_DIM}, "
            f"got {actual_dim}."
        )
    return model


def _validate_embedding_batch(embeddings: list[list[float]], provider: str) -> None:
    """Fail early if a provider returns vectors incompatible with Qdrant."""
    for index, embedding in enumerate(embeddings):
        if len(embedding) != _EMBEDDING_DIM:
            raise ValueError(
                f"{provider} embedding dimension mismatch at index {index}: "
                f"expected {_EMBEDDING_DIM}, got {len(embedding)}. "
                "The Qdrant collection must use the same dimension."
            )


def _jina_request(texts: list[str], task: str, timeout: int) -> list[list[float]]:
    response = requests.post(
        _JINA_EMBEDDING_URL,
        headers={
            "Authorization": f"Bearer {settings.JINA_API_KEY}",
            "Content-Type": "application/json",
        },
        json={
            "model": _JINA_MODEL,
            "task": task,
            "dimensions": _EMBEDDING_DIM,
            "normalized": True,
            "input": texts,
        },
        timeout=timeout,
    )
    response.raise_for_status()
    payload = response.json()
    data = payload.get("data", [])
    if len(data) != len(texts):
        raise RuntimeError(
            f"Jina returned {len(data)} embeddings for {len(texts)} inputs."
        )

    ordered = sorted(data, key=lambda item: item.get("index", 0))
    embeddings = [item["embedding"] for item in ordered]
    _validate_embedding_batch(embeddings, "Jina")
    return embeddings


def _probe_jina_api() -> bool:
    """Check Jina availability and verify it returns exactly 768 dimensions."""
    if not settings.JINA_API_KEY:
        logfire.info("JINA_API_KEY not set; using local fallback embeddings.")
        return False

    try:
        _jina_request(["probe"], task="retrieval.query", timeout=30)
        logfire.info(
            f"Jina Embeddings API ready ({_JINA_MODEL}, {_EMBEDDING_DIM}-dim)."
        )
        return True
    except Exception as exc:
        logfire.warning(
            f"Jina API probe failed: {exc}. Using local fallback embeddings."
        )
        return False


def _init():
    """Initialize one embedding provider once per process."""
    global _active_model, _model_type
    if _model_type is not None:
        return

    if _probe_jina_api():
        _active_model = None
        _model_type = "jina"
    else:
        _active_model = _load_fallback()
        _model_type = "fallback"


def get_embedding_dim() -> int:
    """Return the configured vector dimension."""
    return _EMBEDDING_DIM


@retry(
    stop=stop_after_attempt(3),
    wait=wait_exponential(multiplier=1, min=1, max=5),
    reraise=True,
    before_sleep=before_sleep_log(logfire, "warning"),
)
def _embed_jina_batch(texts: list[str], task: str) -> list[list[float]]:
    """Embed one batch through Jina, retrying transient request failures."""
    return _jina_request(texts, task=task, timeout=60)


def _embed_jina(texts: list[str], task: str) -> list[list[float]]:
    """Embed texts through Jina in batches."""
    all_embeddings: list[list[float]] = []
    for start in range(0, len(texts), BATCH_SIZE):
        batch = texts[start : start + BATCH_SIZE]
        with logfire.span("Embed batch via Jina API", start=start, size=len(batch)):
            all_embeddings.extend(_embed_jina_batch(batch, task))
    _validate_embedding_batch(all_embeddings, "Jina")
    return all_embeddings


def _embed_fallback(texts: list[str], task: str) -> list[list[float]]:
    """Embed texts locally using the configured 768-dimensional model."""
    if not texts:
        return []

    all_embeddings: list[list[float]] = []
    for start in range(0, len(texts), BATCH_SIZE):
        batch = texts[start : start + BATCH_SIZE]
        with logfire.span(
            "Embed batch via fallback model", start=start, size=len(batch)
        ):
            vectors = _active_model.encode(
                batch,
                show_progress_bar=False,
                normalize_embeddings=True,
            )
            all_embeddings.extend(vectors.tolist())

    _validate_embedding_batch(all_embeddings, "Fallback")
    return all_embeddings


def _embed(texts: list[str], task: str) -> list[list[float]]:
    """Embed with the provider selected at startup.

    Important: do not switch from Jina to a different model after indexing.
    Equal vector dimensions do not mean two models share the same vector space.
    If Jina fails at runtime, raise the error; recover Jina or re-index the
    complete collection with the fallback model before changing providers.
    """
    _init()
    if not texts:
        return []

    if _model_type == "jina":
        return _embed_jina(texts, task)

    return _embed_fallback(texts, task)


def embed_query(query: str) -> list[float]:
    """Embed one user query."""
    return _embed([query], task="retrieval.query")[0]


def embed_texts(texts: list[str]) -> list[list[float]]:
    """Embed document chunks."""
    return _embed(texts, task="retrieval.passage")
