# SPDX-License-Identifier: MIT
"""A URL scheme means the same in any letter case, so the refusal of a
redirect from https to http must not depend on how either one is written."""

from __future__ import annotations

import pytest
from pytest_httpx import HTTPXMock

from confeature_client.config_fetcher import ConfigFetcher, FetchResult

from .._key_leak import CapturingLogger, secrets_of

_SDK_KEY = "configcat-sdk-1/aB3_-dE5fG7hI9jK1lM3nO/pQ5rS7tU9vW1xY3zA5bC7d"


@pytest.mark.parametrize("asynchronous", [False, True], ids=["sync", "async"])
@pytest.mark.parametrize(("base", "target"), [("https", "HTTP"), ("HTTPS", "http")])
async def test_an_upper_case_scheme_does_not_hide_a_downgrade(
    base: str, target: str, asynchronous: bool, httpx_mock: HTTPXMock
) -> None:
    location = f"{target}://cdn.test.confeature.io/configuration-files/{_SDK_KEY}/config_v6.json"
    httpx_mock.add_response(status_code=302, headers={"Location": location})
    # A valid answer: a fetcher that follows the downgrade succeeds.
    httpx_mock.add_response(json={"f": {}}, is_optional=True)
    logger = CapturingLogger()
    fetcher = ConfigFetcher(_SDK_KEY, "0.0.0-test", logger, f"{base}://cdn.test.confeature.io")
    try:
        result = await fetcher.fetch_async() if asynchronous else fetcher.fetch()
    finally:
        await fetcher.close_async()

    assert [r.url.scheme for r in httpx_mock.get_requests()] == ["https"]
    assert result == FetchResult(status="failed", error="INSECURE_REDIRECT")
    assert [level for level, _ in logger.records] == ["error"]
    for secret in [*secrets_of(_SDK_KEY), "://"]:
        assert not any(secret in text for text in logger.rendered)
