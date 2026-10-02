#!/usr/bin/env node
// App Store Connect helper for BumpyRide. Node 22+, no dependencies.
// Adapted from the Rosemont Club script (same Apple team, LAKT4757H4).
//
//   ASC_KEY_ID=… ASC_ISSUER_ID=… ASC_KEY_PATH=~/.appstoreconnect/private_keys/AuthKey_XXXX.p8 \
//     node scripts/asc.mjs <command>
//
// Commands:
//   status              App, recent versions, recent builds, and what this release would send.
//   check               Validate the release doc's three blocks against App Store Connect's
//                       length limits. Touches no network and needs no key.
//   metadata            Create version 2.2 if needed, then write Description + What's New
//                       from docs/RELEASE_v2.2.md.
//   review              Write App Review notes from the same doc.
//   attach-build [n]    Attach the newest processed build (or CFBundleVersion n) to the version.
//   submit              Submit the version for review. Irreversible — asks for ASC_CONFIRM=yes.
//
// Upload the IPA separately (altool reads the key from ~/.appstoreconnect/private_keys/):
//   xcrun altool --upload-app -f build/BumpyRide.ipa -t ios \
//     --apiKey $ASC_KEY_ID --apiIssuer $ASC_ISSUER_ID
//
// Unlike the Rosemont script this one does NOT write name, subtitle, categories, age rating,
// keywords, promotional text or URLs. BumpyRide is an established app and those are already
// correct in App Store Connect; an update has no reason to touch them, and a half-filled
// constant here would silently overwrite good data.

import { createSign } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const BUNDLE_ID = "com.herbertindustries.BumpyRide";
const VERSION = "2.2";
const API = "https://api.appstoreconnect.apple.com/v1";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const DOC = join(ROOT, "docs", `RELEASE_v${VERSION}.md`);

// ---------- the release doc is the source of truth ----------
// The doc already carries the exact text that gets pasted into App Store Connect,
// and its review-notes section is budgeted against the 4,000-character limit by
// hand. Re-typing any of it into this file would create two copies that drift,
// so we parse the first fenced block under each heading instead.
function blockUnder(md, headingPrefix) {
  const h = md.indexOf(headingPrefix);
  if (h < 0) throw new Error(`"${headingPrefix}" not found in ${DOC}`);
  const open = md.indexOf("\n```\n", h);
  if (open < 0) throw new Error(`no fenced block under "${headingPrefix}"`);
  const start = open + 5;
  const close = md.indexOf("\n```", start);
  if (close < 0) throw new Error(`unterminated block under "${headingPrefix}"`);
  return md.slice(start, close);
}

function release() {
  const md = readFileSync(DOC, "utf8");
  return {
    whatsNew: blockUnder(md, "## 1. What's New"),
    description: blockUnder(md, "## 2. Updated Description"),
    reviewNotes: blockUnder(md, "## 3. App Review Information"),
  };
}

// App Store Connect truncates nothing — it rejects. Catching it here is cheaper
// than catching it in a failed PATCH halfway through a release.
const LIMITS = { whatsNew: 4000, description: 4000, reviewNotes: 4000 };
function validate(r) {
  const rows = Object.entries(LIMITS).map(([k, max]) => {
    const n = r[k].length;
    return { field: k, chars: n, max, ok: n <= max && n > 0 };
  });
  for (const row of rows) {
    console.log(
      `${row.ok ? "ok  " : "FAIL"} ${row.field.padEnd(12)} ${String(row.chars).padStart(5)} / ${row.max}` +
      (row.ok ? ` (${row.max - row.chars} spare)` : "  ← over the limit"),
    );
  }
  if (rows.some((r) => !r.ok)) throw new Error("Fix the release doc before sending anything.");
  return rows;
}

// ---------- auth ----------
function need(name) { const v = process.env[name]; if (!v) { console.error(`Set ${name}`); process.exit(2); } return v; }
function b64url(buf) { return Buffer.from(buf).toString("base64").replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, ""); }

let _auth = null;
function auth() {
  if (_auth) return _auth;
  const keyId = need("ASC_KEY_ID"), issuer = need("ASC_ISSUER_ID");
  const keyPath = need("ASC_KEY_PATH").replace(/^~/, process.env.HOME);
  _auth = { keyId, issuer, privateKey: readFileSync(keyPath, "utf8") };
  return _auth;
}
function token() {
  const { keyId, issuer, privateKey } = auth();
  const now = Math.floor(Date.now() / 1000);
  const header = b64url(JSON.stringify({ alg: "ES256", kid: keyId, typ: "JWT" }));
  const payload = b64url(JSON.stringify({ iss: issuer, iat: now, exp: now + 15 * 60, aud: "appstoreconnect-v1" }));
  const sig = createSign("SHA256").update(`${header}.${payload}`).sign({ key: privateKey, dsaEncoding: "ieee-p1363" });
  return `${header}.${payload}.${b64url(sig)}`;
}
async function api(method, path, body) {
  const res = await fetch(path.startsWith("http") ? path : API + path, {
    method,
    headers: { Authorization: `Bearer ${token()}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  const data = text ? JSON.parse(text) : {};
  if (!res.ok) throw new Error(`${method} ${path} -> ${res.status}: ${JSON.stringify(data.errors || data).slice(0, 800)}`);
  return data;
}
const get = (p) => api("GET", p), post = (p, b) => api("POST", p, b), patch = (p, b) => api("PATCH", p, b);

// ---------- lookups ----------
const EDITABLE = /PREPARE|DEVELOPER_REJECTED|REJECTED|WAITING|METADATA/;

async function app() {
  const { data } = await get(`/apps?filter[bundleId]=${BUNDLE_ID}`);
  if (!data.length) throw new Error(`No App Store Connect app has bundle ID ${BUNDLE_ID}.`);
  return data[0];
}
async function version(appId, create = false) {
  const { data } = await get(`/apps/${appId}/appStoreVersions?filter[platform]=IOS&limit=10`);
  const state = (x) => x.attributes.appVersionState || x.attributes.appStoreState || "";
  let v = data.find((x) => x.attributes.versionString === VERSION);
  if (v && !EDITABLE.test(state(v))) {
    throw new Error(`Version ${VERSION} exists but is ${state(v)} — not editable. Check App Store Connect.`);
  }
  if (!v && create) {
    ({ data: v } = await post("/appStoreVersions", {
      data: {
        type: "appStoreVersions",
        attributes: { platform: "IOS", versionString: VERSION },
        relationships: { app: { data: { type: "apps", id: appId } } },
      },
    }));
    console.log(`Created version ${VERSION}`);
  }
  if (!v) throw new Error(`Version ${VERSION} does not exist yet. Run "metadata" to create it.`);
  return v;
}
async function versionLocalization(versionId) {
  const { data } = await get(`/appStoreVersions/${versionId}/appStoreVersionLocalizations`);
  let l = data.find((x) => x.attributes.locale === "en-US") || data[0];
  if (!l) {
    ({ data: l } = await post("/appStoreVersionLocalizations", {
      data: {
        type: "appStoreVersionLocalizations",
        attributes: { locale: "en-US" },
        relationships: { appStoreVersion: { data: { type: "appStoreVersions", id: versionId } } },
      },
    }));
  }
  return l;
}

// ---------- commands ----------
const commands = {
  async check() {
    console.log(`Reading ${DOC}\n`);
    validate(release());
    console.log("\nNo network calls made.");
  },

  async status() {
    const r = release();
    const a = await app();
    console.log(`App: ${a.attributes.name} (${a.id}) bundle=${a.attributes.bundleId}`);
    const { data: versions } = await get(`/apps/${a.id}/appStoreVersions?filter[platform]=IOS&limit=5`);
    for (const v of versions) {
      console.log(`  version ${v.attributes.versionString}: ${v.attributes.appVersionState || v.attributes.appStoreState}`);
    }
    const { data: builds } = await get(`/builds?filter[app]=${a.id}&sort=-uploadedDate&limit=5`);
    for (const b of builds) {
      console.log(`  build ${b.attributes.version}: ${b.attributes.processingState} (${b.attributes.uploadedDate})`);
    }
    console.log(`\nThis release would send, from ${DOC}:`);
    validate(r);
  },

  async metadata() {
    const r = release();
    validate(r);
    const a = await app();
    const v = await version(a.id, true);
    const l = await versionLocalization(v.id);
    await patch(`/appStoreVersionLocalizations/${l.id}`, {
      data: {
        type: "appStoreVersionLocalizations",
        id: l.id,
        attributes: { description: r.description, whatsNew: r.whatsNew },
      },
    });
    console.log(`Description + What's New written for version ${VERSION}.`);
  },

  async review() {
    const r = release();
    validate(r);
    const a = await app();
    const v = await version(a.id, true);
    // BumpyRide needs no demo account — the review notes say so explicitly,
    // and the app is fully usable signed-out.
    const attrs = {
      demoAccountRequired: false,
      notes: r.reviewNotes,
      contactFirstName: process.env.ASC_CONTACT_FIRST || "",
      contactLastName: process.env.ASC_CONTACT_LAST || "",
      contactEmail: process.env.ASC_CONTACT_EMAIL || "",
      contactPhone: process.env.ASC_CONTACT_PHONE || "",
    };
    for (const k of ["contactFirstName", "contactLastName", "contactEmail", "contactPhone"]) {
      if (!attrs[k]) delete attrs[k]; // keep whatever App Store Connect already has
    }
    let existing = null;
    try { ({ data: existing } = await get(`/appStoreVersions/${v.id}/appStoreReviewDetail`)); } catch {}
    if (existing) {
      await patch(`/appStoreReviewDetails/${existing.id}`, { data: { type: "appStoreReviewDetails", id: existing.id, attributes: attrs } });
    } else {
      await post("/appStoreReviewDetails", {
        data: {
          type: "appStoreReviewDetails",
          attributes: attrs,
          relationships: { appStoreVersion: { data: { type: "appStoreVersions", id: v.id } } },
        },
      });
    }
    console.log("Review notes written.");
  },

  async "attach-build"(buildNumber) {
    const a = await app();
    const v = await version(a.id, true);
    const { data: builds } = await get(`/builds?filter[app]=${a.id}&filter[processingState]=VALID&sort=-uploadedDate&limit=10`);
    const b = buildNumber ? builds.find((x) => x.attributes.version === buildNumber) : builds[0];
    if (!b) throw new Error("No processed build found yet; wait for App Store Connect to finish processing.");
    await patch(`/appStoreVersions/${v.id}/relationships/build`, { data: { type: "builds", id: b.id } });
    console.log(`Attached build ${b.attributes.version} to version ${VERSION}`);
  },

  // Deliberately gated. Everything above is editable in App Store Connect
  // afterwards; this one hands the build to Apple and starts the review.
  async submit() {
    if (process.env.ASC_CONFIRM !== "yes") {
      console.error("Refusing to submit without ASC_CONFIRM=yes.\n" +
        "Submitting sends this build to Apple for review. Check `status` first.");
      process.exit(2);
    }
    const a = await app();
    const v = await version(a.id);
    const { data: sub } = await post("/reviewSubmissions", {
      data: {
        type: "reviewSubmissions",
        attributes: { platform: "IOS" },
        relationships: { app: { data: { type: "apps", id: a.id } } },
      },
    });
    await post("/reviewSubmissionItems", {
      data: {
        type: "reviewSubmissionItems",
        relationships: {
          reviewSubmission: { data: { type: "reviewSubmissions", id: sub.id } },
          appStoreVersion: { data: { type: "appStoreVersions", id: v.id } },
        },
      },
    });
    await patch(`/reviewSubmissions/${sub.id}`, {
      data: { type: "reviewSubmissions", id: sub.id, attributes: { submitted: true } },
    });
    console.log(`Submitted version ${VERSION} for review (submission ${sub.id}).`);
  },
};

const [cmd, ...args] = process.argv.slice(2);
if (!commands[cmd]) { console.error("Commands: " + Object.keys(commands).join(", ")); process.exit(2); }
commands[cmd](...args).catch((e) => { console.error(e.message); process.exit(1); });
