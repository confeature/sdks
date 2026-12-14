// SPDX-License-Identifier: MIT

import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { createFlagOverridesFromMap, OverrideBehaviour } from "@confeature/sdk-shared";
import { disposeAllClients, getClient } from "../../src/client.ts";
import { type IAutoPollOptions, PollingMode } from "../../src/options.ts";

const key = "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC";
const payload = { p: { r: 0 }, s: [], f: { flag: { t: 0, i: "on", v: { b: true } } } };
const advance = (ms: number) => vi.advanceTimersByTimeAsync(ms);

function start(options: IAutoPollOptions = {}, delay = 400, statuses = [200]) {
  const starts: number[] = [];
  vi.stubGlobal("fetch", async () => {
    const status = statuses[starts.length] ?? 200;
    starts.push(performance.now());
    // Deliberately finish even if aborted to exercise late response handling.
    await new Promise<void>((resolve) => setTimeout(resolve, delay));
    return Response.json(payload, { status });
  });
  const client = getClient(key, PollingMode.AutoPoll, { pollIntervalSeconds: 1, ...options });
  return { client, starts };
}

beforeEach(() => {
  vi.useFakeTimers();
});
afterEach(() => {
  disposeAllClients();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});

test("all async reads share one initial fetch with explicit refresh", async () => {
  const { client, starts } = start();
  const done = vi.fn();
  const refresh = client.forceRefreshAsync();
  const reads = Promise.all([
    client.getValueAsync("flag", false),
    client.getValueDetailsAsync("flag", false),
    client.getAllKeysAsync(),
    client.getAllValuesAsync(),
    client.getAllValueDetailsAsync(),
    client.getKeyAndValueAsync("on"),
  ]);
  void reads.then(done);
  const burst = Promise.all(Array.from({ length: 100 }, () => client.getValueAsync("flag", false)));
  expect(client.snapshot().getAllKeys()).toEqual([]);
  await advance(399);
  expect(done).not.toHaveBeenCalled();
  await advance(1);
  const pair = { settingKey: "flag", settingValue: true };
  expect(await reads).toMatchObject([
    true,
    { value: true },
    ["flag"],
    [pair],
    [{ value: true }],
    pair,
  ]);
  expect(await burst).toEqual(Array(100).fill(true));
  expect((await refresh).isSuccess).toBe(true);
  expect(starts).toEqual([0]);
});

test("polls start one period apart and serve stale data while refreshing and on failure", async () => {
  const { client, starts } = start({}, 400, [200, 503]);
  await advance(1000);
  expect(starts).toEqual([0, 1000]);
  expect(await client.getValueAsync("flag", false)).toBe(true);
  await advance(1000);
  expect(await client.getValueAsync("flag", false)).toBe(true);
  expect(starts).toEqual([0, 1000, 2000]);
});

test("overruns never overlap or add another full period", async () => {
  const { starts } = start({}, 1400);
  await advance(2805);
  expect(starts).toHaveLength(3);
  for (const [i, t] of starts.slice(1).entries()) {
    expect(t - starts[i]!).toBeGreaterThanOrEqual(1400);
    expect(t - starts[i]!).toBeLessThanOrEqual(1401);
  }
});

test("initial wait expires once without discarding a later success", async () => {
  const { client } = start({ maxInitWaitTimeSeconds: 0.1 });
  const done = vi.fn();
  void client.getValueAsync("flag", false).then(done);
  await advance(99);
  expect(done).not.toHaveBeenCalled();
  await advance(1);
  expect(done).toHaveBeenCalledWith(false);
  expect(await client.getAllKeysAsync()).toEqual([]);
  await advance(300);
  expect(await client.getAllKeysAsync()).toEqual(["flag"]);
});

test("zero wait reads immediately", async () => {
  const { client } = start({ maxInitWaitTimeSeconds: 0 });
  expect(await client.getAllKeysAsync()).toEqual([]);
});

test("failed initial request releases readers before deadline", async () => {
  const { client } = start({}, 400, [503]);
  const read = client.getAllKeysAsync();
  await advance(400);
  expect(await read).toEqual([]);
});

test.each(["dispose", "setOffline"] as const)(
  "%s releases pending reads and drops late data",
  async (action) => {
    const { client, starts } = start({ maxInitWaitTimeSeconds: -1 });
    const read = client.getAllKeysAsync();
    client[action]();
    expect(await read).toEqual([]);
    await advance(3000);
    expect(client.snapshot().getAllKeys()).toEqual([]);
    expect(starts).toEqual([0]);
  },
);

test("offline clients start without a request and resume one polling loop", async () => {
  const { client, starts } = start({ offline: true });
  expect(await client.getAllKeysAsync()).toEqual([]);
  expect(starts).toEqual([]);
  client.setOnline();
  client.setOffline();
  client.setOnline();
  await advance(400);
  expect(client.snapshot().getAllKeys()).toEqual([]);
  await advance(2400);
  expect(starts).toEqual([0, 400, 1400, 2400]);
});

test("local-only overrides never fetch, even on explicit online or refresh", async () => {
  const { client, starts } = start({
    flagOverrides: createFlagOverridesFromMap({ flag: true }, OverrideBehaviour.LocalOnly),
  });
  client.setOnline();
  expect(await client.getValueAsync("flag", false)).toBe(true);
  expect(starts).toEqual([]);
  await client.forceRefreshAsync();
  await advance(2000);
  expect(starts).toEqual([]);
});

test("the startup budget is shared across staggered readers and readiness fires once", async () => {
  const ready = vi.fn();
  const { client } = start({
    maxInitWaitTimeSeconds: 0.2,
    setupHooks: (hooks) => hooks.on("clientReady", ready),
  });
  await advance(150);
  const read = client.getAllKeysAsync();
  await advance(50);
  expect(await read).toEqual([]);
  await advance(200);
  expect(await client.getAllKeysAsync()).toEqual(["flag"]);
  client.dispose();
  expect(ready).toHaveBeenCalledTimes(1);
  expect(vi.getTimerCount()).toBe(0);
});

test("zero wait still notifies a listener attached immediately after construction once", async () => {
  const { client } = start({ maxInitWaitTimeSeconds: 0 });
  const ready = vi.fn();
  client.on("clientReady", ready);
  await advance(0);
  expect(ready).toHaveBeenCalledTimes(1);
  await advance(400);
  expect(ready).toHaveBeenCalledTimes(1);
});
