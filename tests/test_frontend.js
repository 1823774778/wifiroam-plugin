/*
 * Frontend checks for luci-app-wifiroam (plain node, no LuCI required).
 *
 *  1. syntax check of every LuCI JS file (they are wrapped in a function so
 *     that the top-level `return baseclass.extend(...)` is legal here)
 *  2. behaviour test of wr.setFormDisabled(): restoring a form must not
 *     enable controls that were disabled on purpose
 *
 * Usage: node test_frontend.js <repo root>
 */
'use strict';

const fs = require('fs');
const vm = require('vm');
const path = require('path');

const root = process.argv[2] || path.join(__dirname, '..');
const resDir = path.join(root, 'luci-app-wifiroam/htdocs/luci-static/resources');
const skip = new Set(['oui.js']); // static OUI table, ~18k lines of data
let failed = 0;

function jsFiles(dir, out) {
    for (const f of fs.readdirSync(dir)) {
        const p = path.join(dir, f);
        if (fs.statSync(p).isDirectory()) jsFiles(p, out);
        else if (f.endsWith('.js') && !skip.has(f)) out.push(p);
    }
    return out;
}

const files = jsFiles(resDir, []);
for (const f of files) {
    const src = fs.readFileSync(f, 'utf8');
    try {
        new vm.Script('(function(L, E, dom, poll, rpc, baseclass){\n' + src + '\n})', { filename: f });
        console.log('syntax OK   ' + path.relative(root, f));
    } catch (e) {
        failed++;
        console.log('syntax FAIL ' + path.relative(root, f) + ': ' + e.message);
    }
}

/* ---- load common.js the way LuCI would: the module returns its object ---- */
const rpc = { declare: function() { return function() { return Promise.resolve({}); }; } };
const L = { dom: { append: function() {} }, resource: function() { return ''; } };
const commonSrc = fs.readFileSync(path.join(resDir, 'wifiroam/common.js'), 'utf8');
const wr = new vm.Script('(function(L, E, dom, poll, rpc, baseclass){\n' + commonSrc + '\n})').runInThisContext()(
    L, function() { return {}; }, {}, {}, rpc, { extend: function(o) { return o; } });

/* ---- setFormDisabled ---- */
function mk(disabled) {
    const attrs = new Set();
    if (disabled) attrs.add('disabled');
    return {
        attrs: attrs,
        get disabled() { return this.attrs.has('disabled'); },
        set disabled(v) { if (v) this.attrs.add('disabled'); else this.attrs.delete('disabled'); },
        setAttribute: function(k) { this.attrs.add(k); },
        removeAttribute: function(k) { this.attrs.delete(k); },
        hasAttribute: function(k) { return this.attrs.has(k); },
    };
}

function check(name, got, expect) {
    const ok = got === expect;
    if (!ok) failed++;
    console.log((ok ? 'PASS  ' : 'FAIL  ') + name);
    if (!ok) console.log('       got: ' + got + '\n       expect: ' + expect);
}

// a, c: editable; b: greyed out on purpose (e.g. FT options while FT is off)
const a = mk(false), b = mk(true), c = mk(false);
const form = { querySelectorAll: function() { return [a, b, c]; } };

wr.setFormDisabled(form, true);
check('disable: every control is disabled', [a, b, c].map(function(e) { return e.disabled; }).join(','), 'true,true,true');

wr.setFormDisabled(form, false);
check('restore: editable controls come back, the greyed one stays greyed', [a, b, c].map(function(e) { return e.disabled; }).join(','), 'false,true,false');

wr.setFormDisabled(form, true);
wr.setFormDisabled(form, true); // double disable must not lose the bookkeeping
wr.setFormDisabled(form, false);
check('restore after a repeated disable call', [a, b, c].map(function(e) { return e.disabled; }).join(','), 'false,true,false');

wr.setFormDisabled(form, true);
wr.setFormDisabled(form, true);
wr.setFormDisabled(form, false);
wr.setFormDisabled(form, false); // repeated restore is harmless
check('repeated restore call', [a, b, c].map(function(e) { return e.disabled; }).join(','), 'false,true,false');

// a form that is locked as a whole (not the main AP) and then restored:
// every control was editable before, so all of them come back
const p = mk(false), q = mk(false);
const panel = { querySelectorAll: function() { return [p, q]; } };
wr.setFormDisabled(panel, true);
wr.setFormDisabled(panel, false);
check('restore of a panel that was fully editable', [p, q].map(function(e) { return e.disabled; }).join(','), 'false,false');

process.exit(failed ? 1 : 0);
