// SPDX-License-Identifier: MIT

import { once } from "node:events";
import { createServer } from "node:http";
import * as configcat from "configcat-node";
import { getClient } from "../../src/client.ts";
import { PollingMode } from "../../src/options.ts";
import shapes from "@confeature/test-fixtures-sdk-parity/fixtures/sdk-key-shapes.json" with { type: "json" };
import { describe, expect, test } from "vitest";

import {
  LoggerWrapper,
  NullLogger,
  ProjectConfig,
  RolloutEvaluator,
  type IConfig,
} from "@confeature/sdk-shared";
import fixturePayload from "@confeature/test-fixtures-sdk-parity/fixtures/config-v6.boolean.json" with { type: "json" };

const PARITY_MATRIX = [
  { key: "feature.dark-mode", defaultValue: false, expected: true },
  { key: "feature.beta-toggle", defaultValue: true, expected: false },
  { key: "feature.unused-key", defaultValue: false, expected: true },
  { key: "feature.absent", defaultValue: true, expected: true }, // missing → default
  { key: "feature.absent", defaultValue: false, expected: false }, // missing → default
];

describe("Parity with configcat-node@11 (boolean evaluation)", () => {
  test("both transports wait for the first response and evaluate the same fixture", async () => {
    const sdkKey = shapes.valid.find((v) => v.key.startsWith("configcat-sdk-1/"))!.key;
    // Stock uses node:http and the native client uses fetch. Serve both on loopback.
    const server = createServer((_req, res) => {
      res.setHeader("Content-Type", "application/json");
      res.end(JSON.stringify({ ...fixturePayload, p: { r: 0 } }));
    });
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    try {
      const address = server.address();
      if (!address || typeof address === "string") throw new Error("Expected a TCP listener");
      const baseUrl = `http://127.0.0.1:${address.port}`;
      const stock = configcat.getClient(sdkKey, configcat.PollingMode.AutoPoll, { baseUrl });
      const native = getClient(sdkKey, PollingMode.AutoPoll, { baseUrl });
      try {
        for (const { key, defaultValue, expected } of PARITY_MATRIX) {
          const results = await Promise.all([
            native.getValueAsync(key, defaultValue),
            stock.getValueAsync(key, defaultValue),
          ]);
          expect(results).toEqual([expected, expected]);
        }
      } finally {
        native.dispose();
        stock.dispose();
      }
    } finally {
      server.close();
      server.closeAllConnections();
      await once(server, "close");
    }
  });

  test("evaluates the shared fixture identically to configcat-node's documented behaviour", () => {
    const cfg = new ProjectConfig(
      fixturePayload as unknown as IConfig,
      '"parity-etag"',
      Date.now(),
    );
    const evaluator = new RolloutEvaluator(new LoggerWrapper(new NullLogger()));
    for (const { key, defaultValue, expected } of PARITY_MATRIX) {
      const value = evaluator.evaluate(cfg, key, defaultValue).value;
      expect(value).toBe(expected);
    }
  });

  test("non-boolean default + boolean payload returns default (TYPE_MISMATCH)", () => {
    const cfg = new ProjectConfig(
      fixturePayload as unknown as IConfig,
      '"parity-etag"',
      Date.now(),
    );
    const evaluator = new RolloutEvaluator(new LoggerWrapper(new NullLogger()));
    const value = evaluator.evaluate(cfg, "feature.dark-mode", "string-default").value;
    expect(value).toBe("string-default");
  });

  // An explicit timeout (#866): the dynamic import transforms the whole src/
  // graph cold, which took over vitest's 5 s default at a host load of 10–15
  // (dagger:all, 2026-10-05). The assertions are instant; only the import is slow.
  test(
    "public surface re-exports are present and named per configcat-common",
    { timeout: 30_000 },
    async () => {
      // Pulls the index — if any expected export disappeared, this would
      // throw on import. We avoid pulling node:http via configcat-node.
      const surface = await import("../../src/index.ts");
      expect(typeof surface.getClient).toBe("function");
      expect(typeof surface.disposeAllClients).toBe("function");
      expect(typeof surface.createConsoleLogger).toBe("function");
      expect(typeof surface.createFlagOverridesFromMap).toBe("function");
      expect(surface.PollingMode.AutoPoll).toBe(0);
      expect(surface.PollingMode.LazyLoad).toBe(1);
      expect(surface.PollingMode.ManualPoll).toBe(2);
      expect(surface.LogLevel.Error).toBe(1);
      expect(surface.ClientCacheState.NoFlagData).toBe(0);
      expect(surface.OverrideBehaviour.LocalOnly).toBe(0);
    },
  );
});
