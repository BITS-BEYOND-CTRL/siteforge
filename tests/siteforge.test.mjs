import fs from "node:fs";import assert from "node:assert";
const html=fs.readFileSync(new URL("../index.html",import.meta.url),"utf8");
// Extract pure codec between markers and eval it (needs b64 helpers defined first)
const b64=html.match(/function b64urlEncode[\s\S]*?function parseCSV/)[0].replace(/function parseCSV[\s\S]*/,"");
const codec=html.match(/\/\*SF-CODEC-START\*\/([\s\S]*?)\/\*SF-CODEC-END\*\//)[1];
// strip tracking/error code that follows codec inside b64 slice: keep only b64 fns
const b64only=b64.split("/*SF-CODEC-START*/")[0];
const {encodePitch,decodePitch}=new Function(b64only+codec+";return{encodePitch,decodePitch}")();
// Round-trip incl. unicode + apostrophes
const payload={v:2,n:"Joe's Gym 🏋️",y:"Bikaner",q:"Best gym — trainers care! ".repeat(20),A:{n:"Ak",p:"919999999999"}};
assert.deepEqual(decodePitch(encodePitch(payload)),payload);
// Compression actually shortens repetitive custom HTML
const big={v:2,n:"X",x:1,m:"<section><h2>Services</h2><p>Quality training coaching nutrition</p></section>".repeat(80)};
const enc=encodePitch(big), plain=Buffer.from(JSON.stringify(big)).toString("base64url");
assert.ok(enc.length<plain.length*0.6,`compressed ${enc.length} vs plain ${plain.length}`);
// Legacy plain links still decode
assert.deepEqual(decodePitch(Buffer.from(JSON.stringify({v:1,name:"Old"})).toString("base64url")),{v:1,name:"Old"});
// Feature / safety assertions
for(const needle of ["manifest.webmanifest","serviceWorker","og:title","application/ld+json","trackUrl","Send test view event","samplePitchBtn","pvUndo","data-suggest","Skip to content","prefers-reduced-motion","Client edits are local-only","validHttps(a.trackUrl)"])assert.ok(html.includes(needle),"missing "+needle);
assert.ok(!html.includes("9799211121")&&!html.includes("fonz4616@gmail.com"),"personal info leaked");
const sw=fs.readFileSync(new URL("../sw.js",import.meta.url),"utf8");
assert.ok(sw.includes("siteforge-v10")&&sw.includes('e.request.method!=="GET"'));
const man=JSON.parse(fs.readFileSync(new URL("../manifest.webmanifest",import.meta.url),"utf8"));
assert.equal(man.display,"standalone");

// Placement regressions (review 29 Dec): onboarding only on landing, SW/test hook at script bottom
const gen=html.slice(html.indexOf("function generateSite"),html.indexOf("/* ---------- BYOK AI"));
assert.ok(!gen.includes("sf-onboard-done")&&!gen.includes("First sale in 4 steps"),"onboarding leaked into generated sites");
const landing=html.slice(html.indexOf("function viewLanding"),html.indexOf("let studio="));
assert.ok(landing.includes("First sale in 4 steps")&&landing.indexOf("First sale in 4 steps")>landing.indexOf('class="stats"'),"onboarding missing below landing stats");
const initNav=html.slice(html.indexOf("function initNav"),html.indexOf("/* ---------- Niche presets"));
assert.ok(!initNav.includes("serviceWorker")&&!initNav.includes("__SF_TEST__"),"SW/test hook still inside currency handler");
assert.ok(html.indexOf('navigator.serviceWorker.register("sw.js")')>html.indexOf("function route()"),"SW registration not at script bottom");
assert.ok((html.match(/AbortSignal\.timeout\?AbortSignal\.timeout\(45000\)/g)||[]).length>=2,"Gemini timeout parity missing");
assert.ok(html.indexOf("let undoStack=[];")<html.indexOf('eb.onclick='),"undo stack not persisted outside drawer handler");
assert.ok(html.includes('id="pvEditsLeft"'),"edits-left paragraph id missing");
console.log(`OK pitch codec: custom-html link ${enc.length} chars vs ${plain.length} plain (${Math.round(100-enc.length/plain.length*100)}% shorter)`);
