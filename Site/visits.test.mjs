import assert from "node:assert/strict";
import test from "node:test";
import { countVisits } from "./visits.mjs";
import { visitsWorker } from "./worker.mjs";

test("the worker only counts same-origin, bounded, allowlisted events", async () => {
  const worker = visitsWorker(["features", "downloads"]);
  const points = [];
  const env = { EVENTS: { writeDataPoint: point => points.push(point) } };
  async function send(event, headers = {}) {
    const body = JSON.stringify(event);
    return (await worker.fetch(new Request("https://example.org/event", {
      method: "POST", body, headers: { "Sec-Fetch-Site": "same-origin", "Content-Length": String(body.length), ...headers },
    }), env)).status;
  }
  assert.equal(await send({ event: "view", version: "1.2.3", user: "discard" }), 204);
  assert.equal(await send({ event: "scroll", detail: "features" }), 204);
  assert.equal(await send({ event: "download", detail: "mac" }), 204);
  assert.equal(await send({ event: "scroll", detail: "unknown" }), 400);
  assert.equal(await send({ event: "__proto__" }), 400);
  assert.equal(await send({ event: "view", version: "bad version" }), 400);
  assert.equal(await send({ event: "view" }, { "Sec-Fetch-Site": "cross-site" }), 403);
  assert.equal(await send({ event: "view", ignored: "x".repeat(210) }), 413);
  assert.deepEqual(points, [
    { indexes: ["view"], blobs: ["view", "", "1.2.3"] },
    { indexes: ["scroll"], blobs: ["scroll", "features", ""] },
    { indexes: ["download"], blobs: ["download", "mac", ""] },
  ]);
});

test("the browser respects both privacy controls before starting observers", () => {
  const previous = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  try {
    for (const preference of [{ doNotTrack: "1" }, { globalPrivacyControl: true }]) {
      Object.defineProperty(globalThis, "navigator", {
        configurable: true, value: { ...preference, sendBeacon: () => assert.fail("unexpected event") },
      });
      countVisits();
    }
  } finally {
    if (previous) Object.defineProperty(globalThis, "navigator", previous);
    else delete globalThis.navigator;
  }
});
