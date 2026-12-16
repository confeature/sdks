// SPDX-License-Identifier: MIT
import { expect, test, vi } from "vitest";
import { ConfigCatClient } from "../../src/client.ts";

function classify(details: {
  isDefaultValue: boolean;
  errorMessage?: string | undefined;
  errorException?: unknown;
}) {
  if (!details.isDefaultValue) return "answered";
  if (details.errorMessage?.includes("the key was not found in config JSON")) return "missing";
  if (
    details.errorException instanceof TypeError &&
    details.errorMessage?.includes(
      "The type of a setting must match the type of the specified default value",
    )
  )
    return "type";
  if (details.errorMessage?.includes("Config JSON is not present")) return "unavailable";
  return "evaluation";
}

test("generic diagnostics distinguish an answered false from four kinds of fallback", async () => {
  const body = {
    p: { r: 0 },
    s: [],
    f: {
      disabled: { t: 0, v: { b: false } },
      number: { t: 2, v: { i: 1 } },
      cycle: {
        t: 0,
        v: { b: true },
        r: [{ c: [{ p: { f: "cycle", c: 0, v: { b: true } } }], s: { v: { b: false } } }],
      },
    },
  };
  const fetchMock = vi.fn(async () => new Response(JSON.stringify(body)));
  const log = vi.fn();
  vi.stubGlobal("fetch", fetchMock);
  const client = new ConfigCatClient(
    "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
    2,
    { offline: true, baseUrl: "https://cdn.example.test", logger: { log } },
  );
  try {
    const evaluate = async (key: string) => classify(await client.getValueDetailsAsync(key, false));
    expect(await evaluate("disabled")).toBe("unavailable");
    expect(fetchMock).not.toHaveBeenCalled();
    client.setOnline();
    expect((await client.forceRefreshAsync()).isSuccess).toBe(true);
    expect(await evaluate("disabled")).toBe("answered");
    expect(await evaluate("absent")).toBe("missing");
    expect(await evaluate("number")).toBe("type");
    expect(await evaluate("cycle")).toBe("evaluation");
    expect(log.mock.calls.filter(([level]) => level === 1).map(([, id]) => id)).toEqual([
      1000, 1001, 1002, 1002,
    ]);
  } finally {
    client.dispose();
    vi.unstubAllGlobals();
  }
});
