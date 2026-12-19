import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import test from "node:test";

const source = readFileSync(new URL("./worker.mjs", import.meta.url), "utf8")
    .replace('import key from "./public-key.pem";', 'const key = "fixture";');
const {default: worker} = await import("data:text/javascript;base64," + Buffer.from(source).toString("base64"));
const get = (path, method = "GET") => worker.fetch(new Request("https://drive.example.org" + path, {method}));
const callback = "/oauth/tesla/callback";
const state = "a".repeat(43);

test("only the public key and launch pages are served", () => {
    assert.equal(get("/.well-known/appspecific/com.tesla.3p.public-key.pem").status, 200);
    assert.equal(get("/private-key.pem").status, 404);
    assert.equal(get("/mobile/v1/controls").status, 404);
    assert.equal(get(callback, "POST").status, 405);
    assert.equal(get(callback).status, 200);
});

test("the callback returns to the app without echoing unrelated input", async () => {
    const reply = get(callback + "?state=" + state + "&code=sample%2Btest%2F3&next=https://example.org");
    assert.equal(reply.status, 303);
    const target = new URL(reply.headers.get("Location"));
    assert.equal(target.protocol, "atriumdrive:");
    assert.equal(target.host, "fleet");
    assert.equal(target.pathname, "/callback");
    assert.deepEqual([...target.searchParams], [["state", state], ["code", "sample+test/3"]]);
    assert.equal(reply.headers.get("Cache-Control"), "no-store");
    assert.equal(reply.headers.get("Referrer-Policy"), "no-referrer");
    assert.equal(await reply.text(), "");
});

test("malformed and cancelled flows never forward codes", () => {
    for (const params of ["code=fixture", "code=fixture&state=wrong", "code=fixture&state="+state+"&state=other",
                          "code=fixture&state="+state+"&error=denied", "code=fixture&state="+state+"&code=two"]) {
        const result = get(callback + "?" + params);
        assert.equal(result.status, 303);
        assert(!result.headers.get("Location").includes("fixture"));
    }
});
