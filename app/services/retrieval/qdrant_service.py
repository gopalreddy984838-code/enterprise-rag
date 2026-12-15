import logfire
from qdrant_client import QdrantClient
from tenacity import before_sleep_log, retry, stop_after_attempt, wait_exponential

from app.config import settings
from app.services.retrieval.embedding import embed_query, get_embedding_dim

client = QdrantClient(
    url=settings.QDRANT_URL,
    api_key=settings.QDRANT_API_KEY,
)


def _get_collection_vector_size() -> int:
    """Read the configured vector size from the existing Qdrant collection."""
    collection = client.get_collection(settings.QDRANT_COLLECTION)
    vectors = collection.config.params.vectors

    # This project uses a single unnamed/default vector.
    if isinstance(vectors, dict):
        raise RuntimeError(
            "The Qdrant collection uses named vectors. Configure the matching "
            "vector name in qdrant_service before querying."
        )

    return vectors.size


def _validate_collection_dimension() -> None:
    expected = get_embedding_dim()
    actual = _get_collection_vector_size()
    if actual != expected:
        raise ValueError(
            f"Qdrant dimension mismatch for collection "
            f"'{settings.QDRANT_COLLECTION}': collection expects {actual}, "
            f"but the embedding provider is configured for {expected}. "
            "Use a matching collection or re-create/re-index the collection "
            "with the intended dimension."
        )


@retry(
    stop=stop_after_attempt(3),
    wait=wait_exponential(multiplier=1, min=1, max=5),
    reraise=True,
    before_sleep=before_sleep_log(logfire, "warning"),
)
def _search_enterprise_knowledge(query: str, limit: int = 8):
    """Search enterprise knowledge with dimension validation and retries."""
    _validate_collection_dimension()

    query_vector = embed_query(query)
    expected_dim = get_embedding_dim()
    if len(query_vector) != expected_dim:
        raise ValueError(
            f"Query vector has {len(query_vector)} dimensions; "
            f"expected {expected_dim}."
        )

    response = client.query_points(
        collection_name=settings.QDRANT_COLLECTION,
        query=query_vector,
        limit=limit,
        with_payload=True,
    )

    results = []
    for point in response.points:
        payload = point.payload or {}
        results.append(
            {
                "content": payload.get("text", ""),
                "source": payload.get("source", "Unknown"),
                "score": point.score,
            }
        )
    return results


def search_enterprise_knowledge(query: str, limit: int = 8):
    """Search Qdrant; log and return no results if the operation fails."""
    try:
        return _search_enterprise_knowledge(query, limit=limit)
    except Exception as exc:
        logfire.exception(f"Qdrant search failed: {exc}")
        return []
