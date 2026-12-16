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
    const hook = vi.fn();
    client.on("clientError", hook);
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

    // A value-only caller relies on the logger or hook for the cause.
    log.mockClear();
    hook.mockClear();
    expect(await client.getValueAsync("number", "private-default")).toBe("private-default");
    expect(log).toHaveBeenCalledTimes(1);
    expect(hook).toHaveBeenCalledTimes(1);
    const [level, id, message, error] = log.mock.calls[0]!;
    expect([level, id]).toEqual([1, 1002]);
    expect(error).toBeInstanceOf(TypeError);
    expect(error.message).toContain(
      "Setting's type was Int but the default value's type was string",
    );
    expect(error.stack).toBeUndefined();
    expect(hook).toHaveBeenCalledWith(String(message), error);
    expect(String(message) + String(error)).not.toMatch(/private-default|confeature-sdk-1/);
  } finally {
    client.dispose();
    vi.unstubAllGlobals();
  }
});
