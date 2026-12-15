// SPDX-License-Identifier: MIT
/** @vitest-environment happy-dom */
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import {
  createFlagOverridesFromMap,
  OverrideBehaviour,
  deriveCacheKeySync,
} from "@confeature/sdk-shared";
import { ConfeatureClient, User, PollingMode, type IAutoPollOptions } from "../../src/index.ts";

const key = "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
const clients: ConfeatureClient[] = [];
function client(seconds = 5, mode: PollingMode = PollingMode.AutoPoll, sdkKey = key) {
  const c = new ConfeatureClient(sdkKey, mode, {
    maxInitWaitTimeSeconds: seconds,
  } as IAutoPollOptions);
  clients.push(c);
  return c;
}
function response(value = true) {
  return new Response(
    JSON.stringify({ p: { r: 0 }, s: [], f: { flag: { t: 0, v: { b: value }, i: "on" } } }),
  );
}
function delayed() {
  const replies: ((result: Response) => void)[] = [];
  vi.spyOn(globalThis, "fetch").mockImplementation(
    () => new Promise<Response>((resolve) => replies.push(resolve)),
  );
  return replies;
}
beforeEach(() => {
  vi.useFakeTimers();
  localStorage.clear();
});
afterEach(() => {
  for (const c of clients.splice(0)) c.dispose();
  vi.restoreAllMocks();
  vi.useRealTimers();
});

test.each([PollingMode.AutoPoll, PollingMode.LazyLoad])(
  "cold reads share one download in mode %s",
  async (mode) => {
    const replies = delayed();
    const c = client(5, mode);
    const snapshot = c.snapshot();
    const results = Promise.all([
      c.getValueAsync("flag", false),
      c.getValueDetailsAsync("flag", false),
      c.getAllKeysAsync(),
      c.getAllValuesAsync(),
      c.getAllValueDetailsAsync(),
      c.getKeyAndValueAsync("on"),
    ]);
    await vi.advanceTimersByTimeAsync(400);
    expect(replies).toHaveLength(1);
    replies[0]!(response());
    expect(await results).toMatchObject([
      true,
      { value: true },
      ["flag"],
      [{ settingKey: "flag", settingValue: true }],
      [{ key: "flag", value: true }],
      { settingKey: "flag", settingValue: true },
    ]);
    expect(snapshot.getValue("flag", false)).toBe(false);
    expect(replies).toHaveLength(1);
  },
);
test("staggered callers share the original deadline and a late fetch warms subsequent reads", async () => {
  const replies = delayed();
  const c = client(1);
  const done = vi.fn();
  const reads = Array.from({ length: 100 }, async (_, i) => {
    await new Promise((resolve) => setTimeout(resolve, i * 9));
    done(await c.getValueAsync("flag", false));
  });
  await vi.advanceTimersByTimeAsync(999);
  expect(done).not.toHaveBeenCalled();
  await vi.advanceTimersByTimeAsync(1);
  await Promise.all(reads);
  expect(done).toHaveBeenCalledTimes(100);
  expect(await c.getValueAsync("flag", false)).toBe(false);
  expect(replies).toHaveLength(1);
  replies[0]!(response());
  await vi.advanceTimersByTimeAsync(1);
  expect(await c.getValueAsync("flag", false)).toBe(true);
});
test.each(["dispose", "setOffline"] as const)("%s releases unbounded readers", async (method) => {
  delayed();
  const c = client(-1);
  const read = c.getValueAsync("flag", false);
  c[method]();
  expect(await read).toBe(false);
});
test("returning online ignores an old response even if the transport ignored cancellation", async () => {
  const replies = delayed();
  const c = client();
  c.setOffline();
  c.setOnline();
  expect(replies).toHaveLength(2);
  replies[1]!(response());
  await vi.advanceTimersByTimeAsync(1);
  replies[0]!(response(false));
  await vi.advanceTimersByTimeAsync(1);
  expect(await c.getValueAsync("flag", false)).toBe(true);
  await vi.advanceTimersByTimeAsync(60001);
  expect(replies).toHaveLength(3);
});
test("manual and zero wait reads return without waiting", async () => {
  const replies = delayed();
  expect(await client(5, PollingMode.ManualPoll).getAllKeysAsync()).toEqual([]);
  expect(replies).toHaveLength(0);
  expect(await client(0).getAllKeysAsync()).toEqual([]);
});
test("a failed request cannot release a second client's readers", async () => {
  const replies = delayed();
  const a = client().getValueAsync("flag", false);
  const b = client(5, PollingMode.AutoPoll, key.replaceAll("B", "C")).getValueAsync("flag", false);
  replies[0]!(new Response(null, { status: 500 }));
  expect(await a).toBe(false);
  replies[1]!(response());
  expect(await b).toBe(true);
});

test("a hydrated client reads immediately while its first request is pending", async () => {
  const replies = delayed();
  const config = await response().json();
  localStorage.setItem(
    deriveCacheKeySync(key),
    JSON.stringify({ config, etag: "cached", fetchedAt: Date.now() }),
  );
  const c = client(-1);
  expect(await c.getValueAsync("flag", false)).toBe(true);
  expect(replies).toHaveLength(1);
});

test("local-only overrides never start a remote read", async () => {
  const replies = delayed();
  const c = new ConfeatureClient(key, PollingMode.AutoPoll, {
    flagOverrides: createFlagOverridesFromMap({ flag: true }, OverrideBehaviour.LocalOnly),
  });
  clients.push(c);
  expect(await c.getValueAsync("flag", false)).toBe(true);
  expect(await c.getValueAsync("other", false)).toBe(false);
  c.setOffline();
  c.setOnline();
  expect(c.isOffline).toBe(true);
  expect((await c.forceRefreshAsync()).isSuccess).toBe(false);
  expect(replies).toHaveLength(0);
});

test("a cold read keeps the user selected at call time", async () => {
  const replies = delayed();
  const c = client();
  const first = new User("first");
  c.setDefaultUser(first);
  const single = c.getValueDetailsAsync("flag", false);
  const all = c.getAllValueDetailsAsync();
  c.setDefaultUser(new User("second"));
  replies[0]!(response());
  expect((await single).user).toBe(first);
  expect((await all)[0]?.user).toBe(first);
});

test("a reconnect inside configChanged preserves the new refresh", async () => {
  const replies = delayed();
  const c = client();
  c.once("configChanged", () => {
    c.setOffline();
    c.setOnline();
  });
  replies[0]!(response());
  await vi.advanceTimersByTimeAsync(1);
  const refresh = c.forceRefreshAsync();
  expect(replies).toHaveLength(2);
  replies[1]!(response(false));
  await refresh;
  expect(await c.getValueAsync("flag", true)).toBe(false);
});
