"use strict";

const fs = require("fs");
const path = require("path");
const crypto = require("crypto");

const BASE_DIR = path.join(__dirname, "data", "settings");

function safeKey(s){
  return String(s || "anon")
    .toLowerCase()
    .replace(/[^a-z0-9._-]+/g, "_")
    .slice(0, 80);
}

function userKeyFromReq(req){
  // Try common session shapes; fall back to "anon"
  const u = (req && req.session && (req.session.user || req.session.profile || req.session.me)) || null;
  const email = u && (u.email || u.emails && u.emails[0] && u.emails[0].value);
  const id = u && (u.id || u.sub || u.userId);
  const raw = email || id || "anon";
  // hash to avoid leaking email in filename
  const h = crypto.createHash("sha1").update(String(raw)).digest("hex").slice(0, 16);
  return raw === "anon" ? "anon" : `u_${h}`;
}

function defaultSettings(){
  return {
    uiLanguage: "en",
    site: {
      brandName: "CSS Studio",
      tagline: "Say “CSS”, witness the miracle.",
      wakeWord: "CSS",
      logoMainText: "CSS",
      logoSubText: "STUDIO",
      accentColor: "#00ff3a",
    },
    visuals: {
      discSize: 360,
      aura: 18,
      breathSeconds: 2.8,
      swirl: 0.18,
      drift: 0.12,
      bgPreset: "green_mystic",

      // ULTIMATE params (matches your CSS vars)
      halo: {
        outerInset: "-24%",   // smaller: -24% ; bigger: -32%
        outerBlur: 16,
        outerOpacity: 0.78,
        midInset: "-10%",
        midBlur: 12,
        midOpacity: 0.45,
        breathScale: 1.05,
        breathBright: 1.18,
        breathSat: 1.12,
        inhaleHold: 12,
        exhaleHold: 12,
      },

      title: {
        opacityLoggedOut: 0.55,
        opacityLoggedIn: 0.85,
        breathScale: 1.03
      }
    },
    customDomain: { enabled:false, domain:"", dnsTxtToken:"", verifiedAt:0 }
  };
}

function deepMerge(dst, src){
  if (!src || typeof src !== "object") return dst;
  for (const k of Object.keys(src)){
    const v = src[k];
    if (v && typeof v === "object" && !Array.isArray(v)){
      if (!dst[k] || typeof dst[k] !== "object") dst[k] = {};
      deepMerge(dst[k], v);
    } else {
      dst[k] = v;
    }
  }
  return dst;
}

function readJSON(p){
  try{
    const s = fs.readFileSync(p, "utf8");
    return JSON.parse(s);
  }catch(_){
    return null;
  }
}

function writeJSONAtomic(p, obj){
  const tmp = p + ".tmp";
  fs.writeFileSync(tmp, JSON.stringify(obj, null, 2), "utf8");
  fs.renameSync(tmp, p);
}

function loadSettings(req){
  const base = defaultSettings();
  const key = userKeyFromReq(req);
  const fp = path.join(BASE_DIR, safeKey(key) + ".json");
  const saved = readJSON(fp);
  if (saved) deepMerge(base, saved);
  return { key, fp, settings: base };
}

function saveSettings(req, patch){
  const loaded = loadSettings(req);
  const cur = loaded.settings;
  deepMerge(cur, patch || {});
  writeJSONAtomic(loaded.fp, cur);
  return cur;
}

module.exports = {
  defaultSettings,
  loadSettings,
  saveSettings,
};
