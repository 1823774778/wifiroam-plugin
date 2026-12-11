'use strict';
'require view';
'require ui';
'require poll';
'require dom';
'require wifiroam.common as wr';
'require wifiroam.appicons as ai';

var SVGNS = 'http://www.w3.org/2000/svg';
// 与 common.js 的 CSS_VER 保持一致：页面自己带版本号，避免 common.js
// 被浏览器缓存时仍引用旧样式（新布局会退化成整列堆叠）。
var APP_CSS_VER = '20261210n';
function svgNode(tag, attrs) {
    var n = document.createElementNS(SVGNS, tag);
    Object.keys(attrs || {}).forEach(function (k) {
        n.setAttribute(k, attrs[k]);
    });
    return n;
}
function safeCall(method, args) {
    return wr.call(method, args).catch(function () {
        return null;
    });
}
function keyOf(id) {
    id = (id || '').toLowerCase();
    if (/^g[0-9a-f]{12}$/.test(id)) return id;
    return id.replace(/[^0-9a-f]/g, '');
}
function pct(part, total) {
    if (!total) return 0;
    return Math.max(1, Math.min(100, Math.round((part / total) * 100)));
}
var CAT_COLORS = {
    video: '#ef6c00',
    chat: '#43a047',
    game: '#8e24aa',
    shopping: '#e53935',
    music: '#1e88e5',
    life: '#00897b',
    finance: '#f9a825',
    tools: '#546e7a',
    employee: '#5e35b1',
    download: '#0277bd',
    website: '#6d4c41',
    live: '#d81b60',
    social: '#00acc1',
    news: '#7cb342',
    office: '#3949ab',
    web: '#90a4ae',
    iot: '#fb8c00',
    other: '#90a4ae',
    _other: '#90a4ae',
};
var CAT_FALLBACK = ['#5c6bc0', '#26a69a', '#ec407a', '#7e57c2', '#66bb6a', '#ffa726', '#42a5f5', '#8d6e63'];
var ALL_SLOTS = [
    'overview',
    'ranking',
    'control',
    'live',
    'deviceRank',
    'category',
    'trend',
    'devices',
    'time',
];
function catColor(key, idx) {
    return CAT_COLORS[key] || CAT_FALLBACK[idx % CAT_FALLBACK.length];
}
function schedDays(rule) {
    var v = rule && rule.weekdays;
    var raw = [];
    if (Array.isArray(v)) raw = v;
    else if (v != null && v !== '') raw = String(v).split(/\s+/);
    var out = [];
    raw.forEach(function (x) {
        var d = parseInt(x, 10);
        if (d >= 1 && d <= 7 && out.indexOf(d) < 0) out.push(d);
    });
    if (!out.length) out = [1, 2, 3, 4, 5, 6, 7];
    return out.sort(function (a, b) {
        return a - b;
    });
}

return view.extend({
    ac: null,
    history: null,
    ban: null,
    nameMap: {},
    appMap: {},
    catMap: {},
    period: 'today',
    metric: 'time',
    search: '',
    category: '',
    showAllDevices: false,
    modalMac: null,
    modalEl: null,
    modalPanel: null,
    modalAll: false,
    modalSearch: '',
    modalCat: '',
    modalPage: 1,
    modalPageSize: 6,
    schedScope: 'global',
    schedSel: [],
    schedPickEl: null,
    schedPickSearch: '',
    _modalKey: null,
    _modalFocus: false,
    saving: 0,
    reqSeq: 0,
    bodyEl: null,
    _searchEl: null,
    _focusSearch: false,
    _slots: null,

    load: function (withApps) {
        return Promise.all([
            // 轮询时不再重复传输 2000+ 条应用库，首次渲染才需要
            safeCall('appctl_status', withApps === false ? { apps: false } : { apps: true }),
            safeCall('device_history'),
            safeCall('ban_list'),
        ]);
    },
    buildNames: function (h) {
        var map = {};
        ((h && h.devices) || []).forEach(function (d) {
            var k = keyOf(d.id || d.mac);
            if (k) map[k] = d.name || d.hostname || d.mac || k.toUpperCase();
        });
        this.nameMap = map;
    },
    devName: function (mac) {
        var d = this.ac && this.ac.devices && this.ac.devices[mac];
        return (d && d.name) || this.nameMap[mac] || mac.toUpperCase();
    },
    dayStr: function (offset) {
        var base =
            this.ac && this.ac.day ? new Date(this.ac.day + 'T00:00:00') : new Date();
        var d = new Date(base.getTime() - offset * 86400000);
        var p = function (x) {
            return (x < 10 ? '0' : '') + x;
        };
        return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate());
    },
    periodDays: function () {
        var out = [];
        var n = this.period === 'week' ? 7 : this.period === 'yesterday' ? 1 : 1;
        var start = this.period === 'yesterday' ? 1 : 0;
        for (var i = 0; i < n; i++) out.push(this.dayStr(start + i));
        return out;
    },
    appDur: function (st) {
        if (!st) return 0;
        var days = this.periodDays();
        if (this.period === 'today') return st.today || (st.days && st.days[days[0]]) || 0;
        var s = 0;
        days.forEach(function (d) {
            s += (st.days && st.days[d]) || 0;
        });
        return s;
    },
    appBytes: function (st) {
        if (!st) return 0;
        var days = this.periodDays();
        if (this.period === 'today')
            return st.btoday || (st.bdays && st.bdays[days[0]]) || 0;
        var s = 0;
        days.forEach(function (d) {
            s += (st.bdays && st.bdays[d]) || 0;
        });
        return s;
    },
    deviceTraffic: function (mac) {
        var nd = (this.ac && this.ac.ndata && this.ac.ndata[mac]) || {};
        var s = 0;
        this.periodDays().forEach(function (d) {
            s += nd[d] || 0;
        });
        if (s > 0) return s;
        var stats = (this.ac && this.ac.stats && this.ac.stats[mac]) || {};
        var self = this;
        Object.keys(stats).forEach(function (app) {
            s += self.appBytes(stats[app]);
        });
        return s;
    },
    deviceOnline: function (mac) {
        var od = (this.ac && this.ac.online && this.ac.online[mac]) || {};
        var s = 0;
        this.periodDays().forEach(function (d) {
            s += od[d] || 0;
        });
        return s;
    },
    statsBlock: function (mac) {
        var online = this.deviceOnline(mac);
        var traffic = this.deviceTraffic(mac);
        var od = (this.ac.online && this.ac.online[mac]) || {};
        var chart = svgNode('svg', { viewBox: '0 0 320 96', class: 'wr-chart' });
        [6, 12, 18, 24].forEach(function (h) {
            var y = 76 - (h * 70) / 24;
            chart.appendChild(
                svgNode('line', {
                    x1: 34,
                    y1: y,
                    x2: 320,
                    y2: y,
                    stroke: 'var(--wr-border)',
                    'stroke-width': 1,
                }),
            );
            var label = svgNode('text', { x: 32, y: y + 3, 'text-anchor': 'end' });
            label.textContent = h + 'h';
            chart.appendChild(label);
        });
        var slot = (320 - 34) / 7;
        for (var i = 6; i >= 0; i--) {
            var key = this.dayStr(i);
            var sec = od[key] || 0;
            var hbar = Math.max(sec > 0 ? 1.5 : 0, (sec * 70) / 86400);
            var cx = 34 + (6 - i) * slot + slot / 2;
            var bar = svgNode('rect', {
                x: cx - 11,
                y: 76 - hbar,
                width: 22,
                height: hbar,
                rx: 2,
                fill: i === 0 ? '#1e88e5' : '#64b5f6',
            });
            var tip = svgNode('title');
            tip.textContent = key + ' ' + (sec > 0 ? wr.fmtDur(sec) : '0');
            bar.appendChild(tip);
            chart.appendChild(bar);
            var dayLabel = svgNode('text', { x: cx, y: 90, 'text-anchor': 'middle' });
            dayLabel.textContent = key.slice(5).replace('-', '.');
            chart.appendChild(dayLabel);
        }
        return E('div', { class: 'wr-apps-stats' }, [
            E('div', { class: 'wr-apps-stats-head' }, [
                E('b', {}, _('Usage stats')),
                E('span', { class: 'wr-hint' }, _('Last 7 days')),
            ]),
            E('div', { class: 'wr-apps-stats-online' }, [
                E('div', {}, [
                    E('div', { class: 'wr-apps-cap' }, _('Online time')),
                    E('div', { class: 'wr-apps-big' }, wr.fmtDur(online)),
                ]),
                E('div', {}, [
                    E('div', { class: 'wr-apps-cap' }, _('Traffic')),
                    E('div', { class: 'wr-apps-big' }, wr.fmtBytes(traffic)),
                ]),
            ]),
            chart,
        ]);
    },
    schedRule: function (mac) {
        var items = (this.ban && this.ban.items) || [];
        for (var i = 0; i < items.length; i++)
            if ((items[i].mac || '') === mac) return items[i];
        return null;
    },
    schedCurrentRule: function () {
        if (this.schedScope !== 'devices') return this.schedRule('*');
        var sel = this.schedSel || [];
        for (var i = 0; i < sel.length; i++) {
            var r = this.schedRule(sel[i]);
            if (r) return r;
        }
        return null;
    },
    saveSched: function (timeOn, timeOff, wd, btn) {
        var self = this;
        var days = wd.value();
        if (!days.length) {
            wr.notify('danger', _('Select at least one day'));
            return Promise.resolve();
        }
        var target;
        if (this.schedScope === 'devices') {
            if (!this.schedSel.length) {
                wr.notify('danger', _('Select at least one device'));
                return Promise.resolve();
            }
            target = this.schedSel.map(function (mac) {
                return { mac: mac, name: self.devName(mac) };
            });
        } else {
            target = [{ mac: '*', name: '' }];
        }
        var timeon = timeOn.value || '22:00';
        var timeoff = timeOff.value || '07:00';
        var fail = null;
        wr.setBusy(btn, true, _('Saving...'));
        var chain = Promise.resolve();
        target.forEach(function (t) {
            chain = chain.then(function () {
                return wr
                    .call('ban_set', {
                        mac: t.mac,
                        name: t.name,
                        timeon: timeon,
                        timeoff: timeoff,
                        weekdays: days.join(' '),
                    })
                    .then(function (res) {
                        if (!res || !res.ok) fail = res;
                    });
            });
        });
        return chain
            .then(function () {
                wr.setBusy(btn, false);
                if (fail)
                    wr.notify(
                        'danger',
                        _('Failed') + ': ' + ((fail && fail.error) || _('unknown')),
                    );
                else wr.notify('success', _('Saved'));
                return self.refresh(['time'], true);
            })
            .catch(function () {
                wr.setBusy(btn, false);
                wr.notify('danger', _('Failed') + ': ' + _('request rejected'));
                return self.refresh(['time'], true);
            });
    },
    deleteSched: function (mac, btn) {
        var self = this;
        if (!window.confirm(_('Delete this schedule?'))) return;
        wr.setBusy(btn, true, _('Deleting...'));
        wr.call('ban_del', { mac: mac })
            .then(function (res) {
                wr.setBusy(btn, false);
                if (res && res.ok) wr.notify('success', _('Deleted'));
                else
                    wr.notify(
                        'danger',
                        _('Failed') + ': ' + ((res && res.error) || _('unknown')),
                    );
                return self.refresh(['time'], true);
            })
            .catch(function () {
                wr.setBusy(btn, false);
                wr.notify('danger', _('Failed') + ': ' + _('request rejected'));
                return self.refresh(['time'], true);
            });
    },
    closeSchedPicker: function () {
        if (this.schedPickEl && this.schedPickEl.parentNode)
            this.schedPickEl.parentNode.removeChild(this.schedPickEl);
        this.schedPickEl = null;
    },
    openSchedPicker: function () {
        var self = this;
        this.closeSchedPicker();
        var temp = {};
        (this.schedSel || []).forEach(function (m) {
            temp[m] = true;
        });
        var search = E('input', {
            type: 'text',
            class: 'cbi-input-text',
            placeholder: _('Search device'),
            value: this.schedPickSearch || '',
            input: function (ev) {
                self.schedPickSearch = ev.target.value;
                renderList();
            },
        });
        var listEl = E('div', { class: 'wr-apps-pick-list' });
        var countEl = E('span', { class: 'wr-hint' });
        var visible = [];
        function updateCount() {
            countEl.textContent = _('%d selected').format(Object.keys(temp).length);
        }
        function devices() {
            var all = (self.history && self.history.devices) || [];
            var q = (self.schedPickSearch || '').toLowerCase();
            if (!q) return all;
            return all.filter(function (d) {
                return (
                    (d.name || '').toLowerCase().indexOf(q) >= 0 ||
                    (d.mac || d.id || '').toLowerCase().indexOf(q) >= 0 ||
                    (d.ip || '').indexOf(q) >= 0
                );
            });
        }
        function renderList() {
            var ds = devices();
            visible = ds.map(function (d) {
                return d.id || d.mac;
            });
            dom.content(
                listEl,
                ds.length
                    ? ds.map(function (d) {
                          var key = d.id || d.mac;
                          var cb = E('input', {
                              type: 'checkbox',
                              change: function (ev) {
                                  if (ev.target.checked) temp[key] = true;
                                  else delete temp[key];
                                  updateCount();
                              },
                          });
                          cb.checked = !!temp[key];
                          return E('label', { class: 'wr-apps-pick-row' }, [
                              cb,
                              E(
                                  'span',
                                  { class: 'wr-apps-pick-name' },
                                  d.name || d.mac || key,
                              ),
                              E(
                                  'span',
                                  { class: 'wr-apps-pick-meta' },
                                  (d.online ? _('Online') : _('Offline')) +
                                      (d.ip ? ' · ' + d.ip : ''),
                              ),
                          ]);
                      })
                    : E('div', { class: 'wr-empty' }, _('No devices')),
            );
            updateCount();
        }
        renderList();
        var panel = E('div', { class: 'wr-apps-modal wr-apps-pick-modal' }, [
            E('div', { class: 'wr-apps-modal-head' }, [
                E('div', { class: 'wr-apps-modal-id' }, [
                    E('div', { class: 'wr-apps-modal-name' }, _('Select devices')),
                    countEl,
                ]),
                E('span', { class: 'wr-apps-modal-spacer' }),
                E(
                    'button',
                    {
                        class: 'wr-apps-modal-close',
                        title: _('Close'),
                        click: function () {
                            self.closeSchedPicker();
                        },
                    },
                    '×',
                ),
            ]),
            E('div', { class: 'wr-apps-pick-content' }, [search, listEl]),
            E('div', { class: 'wr-apps-pick-actions' }, [
                E(
                    'button',
                    {
                        class: 'btn cbi-button',
                        click: function () {
                            visible.forEach(function (k) {
                                temp[k] = true;
                            });
                            renderList();
                        },
                    },
                    _('Select all'),
                ),
                E(
                    'button',
                    {
                        class: 'btn cbi-button',
                        click: function () {
                            visible.forEach(function (k) {
                                delete temp[k];
                            });
                            renderList();
                        },
                    },
                    _('Clear'),
                ),
                E('span', { class: 'wr-apps-modal-spacer' }),
                E(
                    'button',
                    {
                        class: 'btn cbi-button',
                        click: function () {
                            self.closeSchedPicker();
                        },
                    },
                    _('Cancel'),
                ),
                E(
                    'button',
                    {
                        class: 'btn cbi-button-positive',
                        click: function () {
                            self.schedSel = Object.keys(temp).sort();
                            self.closeSchedPicker();
                            self.updateSlots(['time']);
                        },
                    },
                    _('Confirm'),
                ),
            ]),
        ]);
        var overlay = E(
            'div',
            {
                class: 'wr-apps-modal-overlay',
                click: function (ev) {
                    if (ev.target === overlay) self.closeSchedPicker();
                },
            },
            [panel],
        );
        document.body.appendChild(overlay);
        this.schedPickEl = overlay;
    },
    deviceApps: function (mac, all) {
        var stats = (this.ac && this.ac.stats && this.ac.stats[mac]) || {};
        var blocks =
            (this.ac && this.ac.devices && this.ac.devices[mac] && this.ac.devices[mac].block) || [];
        var out = [];
        (this.ac.apps || []).forEach(function (a) {
            var st = stats[a.id] || {};
            var dur = this.appDur(st);
            var bytes = this.appBytes(st);
            var blocked = blocks.indexOf(a.id) >= 0;
            if (!all && dur <= 0 && bytes <= 0 && !blocked) return;
            out.push({
                id: a.id,
                name: a.name,
                cat: a.cat || '',
                dur: dur,
                bytes: bytes,
                last: st.last || 0,
                blocked: blocked,
            });
        }, this);
        return out;
    },
    // 已识别设备：至少有一个应用被识别到（含已封禁应用）。
    // 默认只展示这类设备，避免在线但未识别出应用的终端刷屏。
    isRecognized: function (mac) {
        return this.deviceApps(mac).length > 0;
    },
    deviceTotals: function (mac) {
        var apps = this.deviceApps(mac);
        var dur = 0;
        var bytes = 0;
        var blocked = 0;
        var last = 0;
        apps.forEach(function (a) {
            dur += a.dur;
            bytes += a.bytes;
            if (a.blocked) blocked++;
            if (a.last > last) last = a.last;
        });
        return {
            dur: dur,
            bytes: bytes,
            blocked: blocked,
            last: last,
            traffic: this.deviceTraffic(mac),
            online: this.deviceOnline(mac),
        };
    },
    deviceList: function () {
        var seen = {};
        var out = [];
        var ac = this.ac;
        if (!ac) return out;
        ['devices', 'stats', 'online', 'ndata'].forEach(function (src) {
            Object.keys(ac[src] || {}).forEach(function (mac) {
                var k = keyOf(mac);
                if (!k || seen[k]) return;
                seen[k] = true;
                out.push(k);
            });
        });
        var self = this;
        out.sort(function (a, b) {
            var ta = self.deviceTotals(a);
            var tb = self.deviceTotals(b);
            return tb.dur + tb.bytes - (ta.dur + ta.bytes) || a.localeCompare(b);
        });
        return out;
    },
    buildAppMaps: function () {
        var apps = {};
        var cats = {};
        ((this.ac && this.ac.apps) || []).forEach(function (a) {
            apps[a.id] = a;
        });
        ((this.ac && this.ac.cats) || []).forEach(function (c) {
            cats[c.key] = c.name;
        });
        this.appMap = apps;
        this.catMap = cats;
    },
    appMeta: function (id) {
        return (this.appMap && this.appMap[id]) || null;
    },
    catName: function (cat) {
        return (this.catMap && this.catMap[cat]) || ai.CAT_NAME[cat] || cat || '-';
    },
    topApps: function () {
        var agg = {};
        var self = this;
        var now = Math.floor(Date.now() / 1000);
        this.deviceList().forEach(function (mac) {
            self.deviceApps(mac).forEach(function (a) {
                var o = (agg[a.id] = agg[a.id] || {
                    id: a.id,
                    name: a.name,
                    cat: a.cat,
                    dur: 0,
                    bytes: 0,
                    last: 0,
                });
                o.dur += a.dur;
                o.bytes += a.bytes;
                if ((a.last || 0) > o.last) o.last = a.last || 0;
            });
        });
        var out = Object.keys(agg).map(function (k) {
            return agg[k];
        });
        var metric = this.metric;
        out = out.filter(function (a) {
            if (self.search) {
                var q = self.search.toLowerCase();
                if (
                    a.name.toLowerCase().indexOf(q) < 0 &&
                    a.id.toLowerCase().indexOf(q) < 0
                )
                    return false;
            }
            if (self.category && a.cat !== self.category) return false;
            return metric === 'time' ? a.dur > 0 : a.bytes > 0;
        });
        out.forEach(function (a) {
            a.live = !!(a.last && now - a.last <= 90);
        });
        // 正在使用的应用置顶，其余仍按当前指标排序
        out.sort(function (a, b) {
            return (
                (b.live ? 1 : 0) - (a.live ? 1 : 0) ||
                (metric === 'time' ? b.dur - a.dur : b.bytes - a.bytes) ||
                a.name.localeCompare(b.name)
            );
        });
        return out.slice(0, 8);
    },
    topDevices: function () {
        var self = this;
        var out = this.deviceList().map(function (mac) {
            var t = self.deviceTotals(mac);
            return {
                mac: mac,
                name: self.devName(mac),
                value: self.metric === 'time' ? t.dur : t.traffic,
            };
        });
        out = out.filter(function (d) {
            return d.value > 0;
        });
        out.sort(function (a, b) {
            return b.value - a.value || a.name.localeCompare(b.name);
        });
        return out.slice(0, 6);
    },
    saveAppctl: function (patch) {
        if (!this.ac || this.saving) return;
        var self = this;
        var ac = this.ac;
        var payload = {
            enabled: patch.enabled != null ? patch.enabled : ac.enabled,
            enhanced: patch.enhanced != null ? patch.enhanced : ac.enhanced,
            strict:
                patch.strict != null ? (patch.strict ? '1' : '0') : ac.strict ? '1' : '0',
        };
        this.saving++;
        var toast = wr.notify('info', _('Applying...'), { loading: true, sticky: true });
        wr.call('set_appctl', payload)
            .then(function (res) {
                toast.dismiss();
                if (res && res.ok) wr.notify('success', _('Saved'));
                else wr.notify('danger', _('Failed') + ': ' + ((res && res.error) || _('unknown')));
            })
            .catch(function () {
                toast.dismiss();
                wr.notify('danger', _('Failed') + ': ' + _('request rejected'));
            })
            .then(function () {
                self.saving--;
                return self.refresh(null, true);
            });
    },
    setPolicy: function (mac, app, action, el) {
        if (!this.ac || !this.ac.enabled || this.saving) return;
        var self = this;
        if (el) el.disabled = true;
        this.saving++;
        wr.call('set_app_policy', { mac: mac, app: app, action: action })
            .then(function (res) {
                if (res && res.ok) wr.notify('success', _('Saved'));
                else wr.notify('danger', _('Failed') + ': ' + ((res && res.error) || _('unknown')));
            })
            .catch(function () {
                wr.notify('danger', _('Failed') + ': ' + _('request rejected'));
            })
            .then(function () {
                self.saving--;
                return self.refresh(null, true);
            });
    },
    bulkPolicy: function (mac, action) {
        if (!this.ac || !this.ac.enabled || this.saving) return;
        var apps = this.deviceApps(mac);
        var list = [];
        apps.forEach(function (a) {
            if (action === 'block' && !a.blocked) list.push(a.id);
            if (action === 'allow' && a.blocked) list.push(a.id);
        });
        if (!list.length) {
            wr.notify('info', _('Nothing to change'));
            return;
        }
        if (
            action === 'block' &&
            !window.confirm(
                _('Block all currently used apps for this device?') + '\n' + this.devName(mac),
            )
        )
            return;
        var self = this;
        var i = 0;
        this.saving++;
        function step() {
            if (i >= list.length) return Promise.resolve(true);
            var app = list[i++];
            return wr.call('set_app_policy', { mac: mac, app: app, action: action }).then(
                function (res) {
                    if (!res || !res.ok) throw new Error((res && res.error) || 'failed');
                    return step();
                },
            );
        }
        step()
            .then(function () {
                wr.notify('success', _('Saved'));
            })
            .catch(function (e) {
                wr.notify('danger', _('Failed') + ': ' + (e.message || _('unknown')));
            })
            .then(function () {
                self.saving--;
                return self.refresh(null, true);
            });
    },
    exportCsv: function () {
        var rows = [
            ['device', 'mac', 'app', 'category', 'seconds', 'bytes', 'blocked'],
        ];
        var self = this;
        this.deviceList().forEach(function (mac) {
            var apps = self.deviceApps(mac);
            apps.forEach(function (a) {
                rows.push([
                    self.devName(mac),
                    mac,
                    a.name,
                    a.cat,
                    a.dur,
                    a.bytes,
                    a.blocked ? '1' : '0',
                ]);
            });
            var t = self.deviceTotals(mac);
            var other = t.traffic - t.bytes;
            if (other >= 1024)
                rows.push([self.devName(mac), mac, _('Other apps'), '', 0, other, '0']);
        });
        var csv = rows
            .map(function (r) {
                return r
                    .map(function (v) {
                        return '"' + String(v).replace(/"/g, '""') + '"';
                    })
                    .join(',');
            })
            .join('\n');
        var blob = new Blob(['\ufeff' + csv], { type: 'text/csv;charset=utf-8' });
        var a = E('a', {
            href: URL.createObjectURL(blob),
            download: 'wifiroam-apps-' + this.period + '-' + (this.ac.day || 'today') + '.csv',
        });
        document.body.appendChild(a);
        a.click();
        window.setTimeout(function () {
            URL.revokeObjectURL(a.href);
            a.remove();
        }, 1000);
    },
    hasFocus: function () {
        var box = document.getElementById('wr-apps');
        var el = document.activeElement;
        if (!el || !/^(INPUT|SELECT|TEXTAREA)$/.test(el.tagName)) return false;
        if (box && box.contains(el)) return true;
        return !!(this.modalEl && this.modalEl.contains(el));
    },
    refresh: function (parts, force) {
        var seq = ++this.reqSeq;
        return this.load(false).then(
            L.bind(function (res) {
                if (seq !== this.reqSeq) return;
                var ac = res[0] || null;
                // 轮询响应不含应用库，沿用首次加载的数据
                if (
                    ac &&
                    (!ac.apps || !ac.apps.length) &&
                    this.ac &&
                    this.ac.apps &&
                    this.ac.apps.length
                )
                    ac.apps = this.ac.apps;
                this.ac = ac;
                this.history = res[1] || null;
                this.ban = res[2] || null;
                this.buildNames(this.history);
                this.buildAppMaps();
                if (!ac || !ac.ok || !Object.keys(ac.stats || {}).length) {
                    this.renderBody();
                    return;
                }
                if (this.saving > 0 || (!force && this.hasFocus())) return;
                this.updateSlots(parts || ALL_SLOTS);
            }, this),
        );
    },
    tabs: function () {
        var self = this;
        return E(
            'div',
            { class: 'wr-tabs' },
            [
                ['today', _('Today')],
                ['yesterday', _('Yesterday')],
                ['week', _('Last 7 days')],
            ].map(function (t) {
                return E(
                    'button',
                    {
                        class: 'wr-tab' + (self.period === t[0] ? ' active' : ''),
                        click: function (ev) {
                            self.period = t[0];
                            // 先即时切换高亮，再局部刷新数据面板，避免整页重绘造成卡顿
                            var box = ev && ev.target && ev.target.parentNode;
                            if (box)
                                Array.prototype.forEach.call(box.children, function (b) {
                                    b.classList.toggle('active', b === ev.target);
                                });
                            self.updateSlots([
                                'overview',
                                'ranking',
                                'live',
                                'deviceRank',
                                'category',
                                'trend',
                                'devices',
                            ]);
                        },
                    },
                    t[1],
                );
            }),
        );
    },
    metricTabs: function () {
        var self = this;
        return E(
            'div',
            { class: 'wr-tabs' },
            [
                ['time', _('Usage time')],
                ['bytes', _('Traffic')],
            ].map(function (t) {
                return E(
                    'button',
                    {
                        class: 'wr-tab' + (self.metric === t[0] ? ' active' : ''),
                        click: function (ev) {
                            self.metric = t[0];
                            var box = ev && ev.target && ev.target.parentNode;
                            if (box)
                                Array.prototype.forEach.call(box.children, function (b) {
                                    b.classList.toggle('active', b === ev.target);
                                });
                            self.updateSlots([
                                'ranking',
                                'category',
                                'trend',
                                'deviceRank',
                            ]);
                        },
                    },
                    t[1],
                );
            }),
        );
    },
    periodLabel: function () {
        return this.period === 'week'
            ? _('Last 7 days')
            : this.period === 'yesterday'
              ? _('Yesterday')
              : _('Today');
    },
    overviewCard: function () {
        var self = this;
        var dur = 0;
        var bytes = 0;
        var active = 0;
        var appSet = {};
        this.deviceList().forEach(function (mac) {
            var t = self.deviceTotals(mac);
            dur += t.dur;
            bytes += t.traffic;
            if (t.dur > 0 || t.bytes > 0) active++;
            self.deviceApps(mac).forEach(function (a) {
                if (a.dur > 0 || a.bytes > 0) appSet[a.id] = true;
            });
        });
        function tile(tone, label, value, hint) {
            return E('div', { class: 'wr-apps-stat tone-' + tone }, [
                E('div', { class: 'wr-apps-stat-label' }, label),
                E('div', { class: 'wr-apps-stat-value' }, value),
                E('div', { class: 'wr-apps-stat-hint' }, hint),
            ]);
        }
        return E('div', { class: 'wr-apps-panel wr-apps-overview-card' }, [
            E('div', { class: 'wr-apps-panel-head' }, [
                E('h3', {}, _('Overview')),
                E('span', { class: 'wr-hint' }, this.periodLabel()),
            ]),
            E('div', { class: 'wr-apps-stat-grid' }, [
                tile('blue', _('App usage time'), wr.fmtDur(dur), _('Identified apps')),
                tile('green', _('Traffic'), wr.fmtBytes(bytes), _('Total network traffic')),
                tile(
                    'orange',
                    _('Active devices'),
                    '' + active,
                    _('With app usage in this period'),
                ),
                tile(
                    'purple',
                    _('Active apps'),
                    '' + Object.keys(appSet).length,
                    _('Recognized in this period'),
                ),
            ]),
        ]);
    },
    categoryStats: function () {
        var self = this;
        var agg = {};
        this.deviceList().forEach(function (mac) {
            self.deviceApps(mac).forEach(function (a) {
                var meta = self.appMeta(a.id);
                var cat = (meta && meta.cat) || a.cat || 'other';
                var o = agg[cat] || (agg[cat] = { key: cat, time: 0, bytes: 0 });
                o.time += a.dur;
                o.bytes += a.bytes;
            });
        });
        var out = Object.keys(agg).map(function (k) {
            return agg[k];
        });
        return out.filter(function (c) {
            return c.time > 0 || c.bytes > 0;
        });
    },
    categoryPanel: function () {
        var self = this;
        var metric = this.metric;
        var valueKey = metric === 'time' ? 'time' : 'bytes';
        var format = metric === 'time' ? wr.fmtDur : wr.fmtBytes;
        var stats = this.categoryStats()
            .filter(function (c) {
                return c[valueKey] > 0;
            })
            .sort(function (a, b) {
                return b[valueKey] - a[valueKey];
            });
        var max = 6;
        var shown = stats.slice(0, max);
        if (stats.length > max) {
            var other = { key: '_other', time: 0, bytes: 0 };
            stats.slice(max).forEach(function (c) {
                other.time += c.time;
                other.bytes += c.bytes;
            });
            shown.push(other);
        }
        var total = shown.reduce(function (s, c) {
            return s + c[valueKey];
        }, 0);
        var chart = null;
        if (total > 0) {
            var C = 2 * Math.PI * 44;
            chart = svgNode('svg', { viewBox: '0 0 120 120', class: 'wr-apps-donut' });
            chart.appendChild(
                svgNode('circle', {
                    cx: 60,
                    cy: 60,
                    r: 44,
                    fill: 'none',
                    stroke: 'var(--wr-border)',
                    'stroke-width': 16,
                    opacity: '0.35',
                }),
            );
            var offset = 0;
            shown.forEach(function (c, idx) {
                var len = C * (c[valueKey] / total);
                chart.appendChild(
                    svgNode('circle', {
                        cx: 60,
                        cy: 60,
                        r: 44,
                        fill: 'none',
                        stroke: catColor(c.key, idx),
                        'stroke-width': 16,
                        'stroke-dasharray': Math.max(len - 1.5, 0.5) + ' ' + (C - len + 1.5),
                        'stroke-dashoffset': -offset,
                        transform: 'rotate(-90 60 60)',
                    }),
                );
                offset += len;
            });
            var t1 = svgNode('text', {
                x: 60,
                y: 57,
                'text-anchor': 'middle',
                class: 'wr-apps-donut-total',
            });
            t1.textContent = format(total);
            chart.appendChild(t1);
            var t2 = svgNode('text', {
                x: 60,
                y: 73,
                'text-anchor': 'middle',
                class: 'wr-apps-donut-label',
            });
            t2.textContent = metric === 'time' ? _('Usage time') : _('Traffic');
            chart.appendChild(t2);
        }
        var legend = E(
            'div',
            { class: 'wr-apps-donut-legend' },
            shown.map(function (c, idx) {
                var name = c.key === '_other' ? _('Other') : self.catName(c.key);
                var percent = total ? Math.round((c[valueKey] / total) * 100) : 0;
                return E('div', { class: 'wr-apps-donut-item' }, [
                    E('span', {
                        class: 'wr-apps-donut-dot',
                        style: 'background:' + catColor(c.key, idx),
                    }),
                    E('span', { class: 'wr-apps-donut-name', title: name }, name),
                    E(
                        'span',
                        { class: 'wr-apps-donut-val' },
                        format(c[valueKey]) + ' · ' + percent + '%',
                    ),
                ]);
            }),
        );
        return E('div', { class: 'wr-apps-panel wr-apps-category-panel' }, [
            E('div', { class: 'wr-apps-panel-head' }, [
                E('h3', {}, _('App categories')),
                E(
                    'span',
                    { class: 'wr-hint' },
                    metric === 'time' ? _('Usage time') : _('Traffic'),
                ),
            ]),
            total > 0
                ? E('div', { class: 'wr-apps-donut-row' }, [chart, legend])
                : E('div', { class: 'wr-empty' }, _('No app usage yet')),
        ]);
    },
    trendData: function () {
        var self = this;
        var days = [];
        for (var i = 6; i >= 0; i--) days.push(this.dayStr(i));
        var time = [];
        var traffic = [];
        days.forEach(function (day) {
            var t = 0;
            var b = 0;
            self.deviceList().forEach(function (mac) {
                var nd = (self.ac.ndata && self.ac.ndata[mac]) || {};
                b += nd[day] || 0;
                var stats = (self.ac.stats && self.ac.stats[mac]) || {};
                Object.keys(stats).forEach(function (id) {
                    var d = stats[id] && stats[id].days;
                    if (d) t += d[day] || 0;
                });
            });
            time.push(t);
            traffic.push(b);
        });
        return { days: days, time: time, traffic: traffic };
    },
    trendPanel: function () {
        var data = this.trendData();
        var metric = this.metric;
        var vals = metric === 'time' ? data.time : data.traffic;
        var format = metric === 'time' ? wr.fmtDur : wr.fmtBytes;
        var total = vals.reduce(function (s, v) {
            return s + v;
        }, 0);
        var chart = null;
        if (total > 0) {
            var W = 320;
            var H = 120;
            var left = 6;
            var right = 6;
            var top = 10;
            var bottom = 18;
            var max = Math.max.apply(null, vals.concat([1]));
            var step = (W - left - right) / vals.length;
            var bw = Math.min(26, step * 0.62);
            chart = svgNode('svg', { viewBox: '0 0 ' + W + ' ' + H, class: 'wr-apps-trend' });
            chart.appendChild(
                svgNode('line', {
                    x1: left,
                    y1: H - bottom,
                    x2: W - right,
                    y2: H - bottom,
                    stroke: 'var(--wr-border)',
                    'stroke-width': 1,
                }),
            );
            vals.forEach(function (v, idx) {
                var h = (v / max) * (H - top - bottom);
                var x = left + step * idx + (step - bw) / 2;
                var bar = svgNode('rect', {
                    x: x,
                    y: H - bottom - h,
                    width: bw,
                    height: Math.max(h, v > 0 ? 2 : 0),
                    rx: 3,
                    fill: 'var(--wr-primary)',
                    opacity: idx === vals.length - 1 ? '1' : '0.45',
                });
                var tip = svgNode('title', {});
                tip.textContent = data.days[idx] + ' · ' + format(v);
                bar.appendChild(tip);
                chart.appendChild(bar);
                var label = svgNode('text', {
                    x: x + bw / 2,
                    y: H - 5,
                    'text-anchor': 'middle',
                });
                label.textContent = data.days[idx].slice(5);
                chart.appendChild(label);
            });
        }
        return E('div', { class: 'wr-apps-panel wr-apps-trend-panel' }, [
            E('div', { class: 'wr-apps-panel-head' }, [E('h3', {}, _('7-day trend'))]),
            chart
                ? E('div', {}, [
                      E('div', { class: 'wr-apps-trend-wrap' }, [chart]),
                      E(
                          'div',
                          { class: 'wr-apps-trend-foot' },
                          _('Total') + ': ' + format(total),
                      ),
                  ])
                : E('div', { class: 'wr-empty' }, _('No app usage yet')),
        ]);
    },
    timeControlPanel: function () {
        var self = this;
        var ban = this.ban || {};
        var ok = !!ban.ok;
        var enabled = ban.enabled !== false;
        var items = (ban.items || []).slice();
        var scope = this.schedScope === 'devices' ? 'devices' : 'global';
        var rule = this.schedCurrentRule();
        var timeOn = E('input', { type: 'time', value: rule ? rule.timeon : '22:00' });
        var timeOff = E('input', { type: 'time', value: rule ? rule.timeoff : '07:00' });
        var wd = wr.weekdayPicker(schedDays(rule));
        var saveAttrs = {
            class: 'btn cbi-button-positive',
            click: function () {
                return self.saveSched(timeOn, timeOff, wd, saveBtn);
            },
        };
        if (!ok) saveAttrs.disabled = true;
        var saveBtn = E('button', saveAttrs, _('Save'));
        var cb = E('input', {
            type: 'checkbox',
            class: 'wr-switch-input',
            change: function (ev) {
                if (!ok) return;
                var on = ev.target.checked;
                ev.target.disabled = true;
                wr.call('set_ban', { enabled: on })
                    .then(function (res) {
                        if (res && res.ok)
                            wr.notify('success', on ? _('Enabled') : _('Disabled'));
                        else
                            wr.notify(
                                'danger',
                                _('Failed') + ': ' + ((res && res.error) || _('unknown')),
                            );
                        return self.refresh(['time'], true);
                    })
                    .catch(function () {
                        wr.notify('danger', _('Failed') + ': ' + _('request rejected'));
                        return self.refresh(['time'], true);
                    });
            },
        });
        cb.checked = enabled;
        cb.disabled = !ok;
        var tabs = E('div', { class: 'wr-tabs wr-apps-scope-tabs' }, [
            E(
                'button',
                {
                    type: 'button',
                    class: 'wr-tab' + (scope === 'global' ? ' active' : ''),
                    click: function () {
                        if (self.schedScope !== 'global') {
                            self.schedScope = 'global';
                            self.updateSlots(['time']);
                        }
                    },
                },
                _('Global'),
            ),
            E(
                'button',
                {
                    type: 'button',
                    class: 'wr-tab' + (scope === 'devices' ? ' active' : ''),
                    click: function () {
                        self.schedScope = 'devices';
                        self.updateSlots(['time']);
                    },
                },
                _('Devices') +
                    (this.schedSel.length ? ' (' + this.schedSel.length + ')' : ''),
            ),
        ]);
        var selRow = null;
        if (scope === 'devices') {
            var sel = this.schedSel || [];
            var chips = sel.map(function (mac) {
                return E('span', { class: 'wr-apps-sel-chip', title: self.devName(mac) }, [
                    E('span', {}, self.devName(mac)),
                    E(
                        'a',
                        {
                            class: 'wr-apps-sel-x',
                            click: function (ev) {
                                ev.stopPropagation();
                                self.schedSel = sel.filter(function (m) {
                                    return m !== mac;
                                });
                                self.updateSlots(['time']);
                            },
                        },
                        '×',
                    ),
                ]);
            });
            selRow = E('div', { class: 'wr-apps-sel-row' }, [
                E(
                    'div',
                    { class: 'wr-apps-sel-chips' },
                    chips.length
                        ? chips
                        : E('span', { class: 'wr-hint' }, _('No devices selected')),
                ),
                E(
                    'button',
                    {
                        class: 'btn cbi-button',
                        click: function () {
                            self.openSchedPicker();
                        },
                    },
                    _('Add devices'),
                ),
            ]);
        }
        var stateText = !enabled
            ? _('Disabled')
            : rule
              ? rule.active
                  ? _('Blocked now')
                  : _('Allowed now')
              : _('No rule yet');
        var stateKind = !enabled
            ? 'muted'
            : rule && rule.active
              ? 'on'
              : rule
                ? 'off'
                : 'muted';
        var editor = E('div', { class: 'wr-apps-time-editor' }, [
            tabs,
            selRow,
            E('div', { class: 'wr-sched-row' }, [
                E('label', {}, _('Blocked hours')),
                E('div', { class: 'wr-apps-time-range' }, [
                    timeOn,
                    E('span', {}, '—'),
                    timeOff,
                ]),
            ]),
            E('div', { class: 'wr-sched-row' }, [E('label', {}, _('Days')), wd.el]),
            E('div', { class: 'wr-apps-time-save' }, [
                saveBtn,
                E('span', { class: 'wr-apps-time-state ' + stateKind }, stateText),
                E(
                    'span',
                    { class: 'wr-hint' },
                    scope === 'global'
                        ? _('Applies to every connected device.')
                        : _('All selected devices will use this schedule.'),
                ),
            ]),
        ]);
        items.sort(function (a, b) {
            if (a.mac === '*') return -1;
            if (b.mac === '*') return 1;
            return String(a.name || '').localeCompare(String(b.name || ''));
        });
        var rows = items.map(function (b) {
            var global = b.mac === '*';
            var mac = global ? '*' : keyOf(b.mac || '');
            var name = global ? _('All devices') : b.name || self.devName(mac) || b.mac;
            var days = schedDays(b);
            var state = !enabled ? 'muted' : b.active ? 'on' : 'off';
            var editBtn = E(
                'button',
                {
                    class: 'wr-apps-mini-btn',
                    click: function (ev) {
                        ev.stopPropagation();
                        if (global) {
                            self.schedScope = 'global';
                        } else {
                            self.schedScope = 'devices';
                            self.schedSel = [mac];
                        }
                        self.updateSlots(['time']);
                    },
                },
                _('Edit'),
            );
            var delBtn = E(
                'button',
                {
                    class: 'wr-apps-mini-btn danger',
                    click: function (ev) {
                        ev.stopPropagation();
                        self.deleteSched(mac, delBtn);
                    },
                },
                _('Delete'),
            );
            return E('div', { class: 'wr-apps-time-item' }, [
                E('div', { class: 'wr-apps-time-main' }, [
                    E('div', { class: 'wr-apps-time-name' }, name),
                    E(
                        'div',
                        { class: 'wr-apps-time-meta' },
                        wr.weekdayText(days) +
                            ' · ' +
                            (b.timeon || '-') +
                            '–' +
                            (b.timeoff || '-'),
                    ),
                ]),
                E(
                    'span',
                    { class: 'wr-apps-time-state ' + state },
                    !enabled ? _('Disabled') : b.active ? _('Blocked now') : _('Allowed now'),
                ),
                E('div', { class: 'wr-apps-time-actions' }, [editBtn, delBtn]),
            ]);
        });
        return E('div', { class: 'wr-apps-panel wr-apps-time-panel' }, [
            E('div', { class: 'wr-apps-panel-head' }, [
                E('h3', {}, _('Internet Schedule')),
                ok ? E('label', { class: 'wr-apps-toggle' }, [cb, ' ' + _('Enable')]) : null,
            ]),
            E('div', { class: 'wr-apps-time-body' }, [
                editor,
                E('div', { class: 'wr-apps-time-rules' }, [
                    E('div', { class: 'wr-apps-time-rules-head' }, [
                        E('h4', {}, _('Existing schedules')),
                        E('span', { class: 'wr-hint' }, _('%d schedules').format(items.length)),
                    ]),
                    rows.length
                        ? E('div', { class: 'wr-apps-time-list' }, rows)
                        : E('div', { class: 'wr-apps-time-empty' }, _('No schedule yet')),
                ]),
            ]),
            E(
                'div',
                { class: 'wr-hint wr-apps-time-foot' },
                _(
                    'Global schedules apply to all connected devices; selected-device schedules apply only to the chosen devices.',
                ),
            ),
        ]);
    },
    // 当前正在使用的应用（90 秒内有流量），按使用时长聚合到应用维度。
    activeApps: function () {
        var now = Math.floor(Date.now() / 1000);
        var agg = {};
        this.deviceList().forEach(function (mac) {
            this.deviceApps(mac).forEach(function (a) {
                if (!a.last || now - a.last > 90) return;
                var o = (agg[a.id] = agg[a.id] || {
                    id: a.id,
                    name: a.name,
                    cat: a.cat,
                    dur: 0,
                    bytes: 0,
                    devices: 0,
                });
                o.dur += a.dur;
                o.bytes += a.bytes;
                o.devices++;
            });
        }, this);
        var out = Object.keys(agg).map(function (k) {
            return agg[k];
        });
        out.sort(function (a, b) {
            return b.dur - a.dur || b.bytes - a.bytes || a.name.localeCompare(b.name);
        });
        return out.slice(0, 16);
    },
    activeAppsPanel: function () {
        var rows = this.activeApps().map(function (a) {
            return E('div', { class: 'wr-apps-live-chip', title: a.name }, [
                ai.appIcon(a.id, a.name),
                E('span', { class: 'wr-apps-live-name' }, a.name),
                E(
                    'span',
                    { class: 'wr-apps-live-meta' },
                    wr.fmtDur(a.dur) +
                        (a.devices > 1 ? ' · ' + _('%d devices').format(a.devices) : ''),
                ),
            ]);
        });
        return E('div', { class: 'wr-apps-panel wr-apps-live-panel' }, [
            E('div', { class: 'wr-apps-panel-head' }, [
                E('h3', {}, _('In use now')),
                E('span', { class: 'wr-hint' }, _('Active in the last 90 seconds')),
            ]),
            rows.length
                ? E('div', { class: 'wr-apps-live-grid' }, rows)
                : E('div', { class: 'wr-empty' }, _('No app activity in the last 90 seconds')),
        ]);
    },
    rankingPanel: function () {
        var self = this;
        var apps = this.topApps();
        var cats = this.categoryStats().sort(function (a, b) {
            return (self.metric === 'time' ? b.time - a.time : b.bytes - a.bytes);
        });
        var chips = [
            E(
                'button',
                {
                    type: 'button',
                    class: 'wr-apps-chip' + (this.category ? '' : ' active'),
                    click: function () {
                        self.category = '';
                        self.updateSlots(['ranking', 'devices']);
                    },
                },
                _('All categories'),
            ),
        ].concat(
            cats.map(function (c) {
                return E(
                    'button',
                    {
                        type: 'button',
                        class: 'wr-apps-chip' + (self.category === c.key ? ' active' : ''),
                        click: function () {
                            self.category = c.key;
                            self.updateSlots(['ranking', 'devices']);
                        },
                    },
                    self.catName(c.key),
                );
            }),
        );
        var max = apps.reduce(function (m, a) {
            return Math.max(m, self.metric === 'time' ? a.dur : a.bytes);
        }, 0);
        var rows = apps.map(function (a, idx) {
            var value = self.metric === 'time' ? a.dur : a.bytes;
            var text = self.metric === 'time' ? wr.fmtDur(a.dur) : wr.fmtBytes(a.bytes);
            var cell = ai.appCell(a.id, a.name, false);
            if (a.live) cell.appendChild(E('span', { class: 'wr-apps-live-tag' }, _('In use')));
            return E('div', { class: 'wr-apps-rank-row' }, [
                E('span', { class: 'wr-apps-rank-n' }, '' + (idx + 1)),
                cell,
                E('div', { class: 'wr-apps-rank-bar' }, [
                    E('div', {
                        class: 'wr-apps-rank-fill',
                        style: 'width:' + pct(value, max) + '%',
                    }),
                ]),
                E('span', { class: 'wr-apps-rank-val' }, text),
            ]);
        });
        return E('div', { class: 'wr-apps-panel' }, [
            E('div', { class: 'wr-apps-panel-head' }, [E('h3', {}, _('Top apps'))]),
            cats.length > 1 ? E('div', { class: 'wr-apps-cat-chips' }, chips) : null,
            rows.length ? E('div', {}, rows) : E('div', { class: 'wr-empty' }, _('No app usage yet')),
        ]);
    },
    devicesPanel: function () {
        var self = this;
        var devices = this.topDevices();
        var max = devices.reduce(function (m, d) {
            return Math.max(m, d.value);
        }, 0);
        var rows = devices.map(function (d, idx) {
            return E(
                'div',
                {
                    class: 'wr-apps-rank-row wr-apps-rank-dev',
                    click: function () {
                        self.openDevice(d.mac);
                    },
                },
                [
                    E('span', { class: 'wr-apps-rank-n' }, '' + (idx + 1)),
                    E('span', { class: 'wr-apps-rank-name', title: d.mac }, d.name),
                    E('div', { class: 'wr-apps-rank-bar' }, [
                        E('div', {
                            class: 'wr-apps-rank-fill',
                            style: 'width:' + pct(d.value, max) + '%',
                        }),
                    ]),
                    E(
                        'span',
                        { class: 'wr-apps-rank-val' },
                        self.metric === 'time' ? wr.fmtDur(d.value) : wr.fmtBytes(d.value),
                    ),
                ],
            );
        });
        return E('div', { class: 'wr-apps-panel' }, [
            E('div', { class: 'wr-apps-panel-head' }, [
                E('h3', {}, _('Top devices')),
                E('span', { class: 'wr-hint' }, self.metric === 'time' ? _('Usage time') : _('Traffic')),
            ]),
            rows.length ? E('div', {}, rows) : E('div', { class: 'wr-empty' }, _('No devices')),
        ]);
    },
    appRow: function (mac, a) {
        var self = this;
        var ac = this.ac;
        var now = Math.floor(Date.now() / 1000);
        var live = a.last && now - a.last < 90;
        var meta = this.appMeta(a.id) || {};
        var ctl;
        if (!ac.enabled) {
            ctl = E('span', { class: 'wr-muted' }, '-');
        } else {
            ctl = E(
                'select',
                {
                    class: 'cbi-input-select wr-app-sel',
                    change: function (ev) {
                        self.setPolicy(mac, a.id, ev.target.value, ev.target);
                    },
                },
                [
                    E('option', { value: 'allow' }, _('Allowed')),
                    E('option', { value: 'block' }, _('Blocked')),
                ],
            );
            ctl.value = a.blocked ? 'block' : 'allow';
        }
        var cell = ai.appCell(a.id, a.name, false);
        if (live) cell.appendChild(E('span', { class: 'wr-apps-live-tag' }, _('In use')));
        return E('div', { class: 'wr-apps-app-row' + (a.blocked ? ' wr-apps-blocked' : '') }, [
            cell,
            E('span', { class: 'wr-apps-tag' }, this.catName(meta.cat)),
            E('span', { class: 'wr-app-dur' }, wr.fmtDur(a.dur)),
            E('span', { class: 'wr-app-dur' }, wr.fmtBytes(a.bytes)),
            ctl,
        ]);
    },
    currentAppOf: function (mac) {
        var now = Math.floor(Date.now() / 1000);
        var cur = null;
        this.deviceApps(mac).forEach(function (a) {
            if (a.last && now - a.last < 90 && (!cur || a.last > cur.last)) cur = a;
        });
        return cur;
    },
    deviceMatches: function (mac) {
        var self = this;
        var q = (this.search || '').toLowerCase();
        if (this.category) {
            var hasCat = this.deviceApps(mac).some(function (a) {
                return a.cat === self.category;
            });
            if (!hasCat) return false;
        }
        if (!q) return true;
        if (
            this.devName(mac).toLowerCase().indexOf(q) >= 0 ||
            mac.toLowerCase().indexOf(q) >= 0
        )
            return true;
        return this.deviceApps(mac).some(function (a) {
            return (
                a.name.toLowerCase().indexOf(q) >= 0 ||
                a.id.toLowerCase().indexOf(q) >= 0
            );
        });
    },
    deviceTile: function (mac) {
        var self = this;
        var t = this.deviceTotals(mac);
        var cur = this.currentAppOf(mac);
        var name = this.devName(mac);
        var letter = (name || '?').trim().charAt(0).toUpperCase();
        var ico = cur ? ai.appIcon(cur.id, cur.name, 24) : null;
        var lead = ico || E('span', { class: 'wr-apps-avatar' }, letter);
        var title =
            name +
            (cur ? ' · ' + cur.name : '') +
            (t.blocked ? ' · ' + _('%d blocked').format(t.blocked) : '');
        return E(
            'div',
            {
                class: 'wr-apps-tile' + (t.blocked ? ' has-block' : ''),
                title: title,
                click: function () {
                    self.openDevice(mac);
                },
            },
            [
                E('span', { class: 'wr-apps-tile-icon' }, [lead]),
                E('span', { class: 'wr-apps-tile-body' }, [
                    E('span', { class: 'wr-apps-tile-name' }, cur ? cur.name : name),
                    E(
                        'span',
                        { class: 'wr-apps-tile-dev' },
                        cur ? _('In use') + ' · ' + name : _('No app activity'),
                    ),
                ]),
                t.blocked
                    ? E('span', {
                          class: 'wr-apps-tile-dot',
                          title: _('%d blocked').format(t.blocked),
                      })
                    : null,
                E('span', { class: 'wr-apps-tile-dur' }, wr.fmtDur(cur ? cur.dur : t.dur)),
            ],
        );
    },
    devicesFilterBar: function () {
        var self = this;
        var search = E('input', {
            type: 'text',
            class: 'cbi-input-text',
            placeholder: _('Search device / app'),
            style: 'width:14em;max-width:100%',
            value: this.search,
            input: function (ev) {
                self.search = ev.target.value;
                self._focusSearch = true;
                self.updateSlots(['devices', 'ranking']);
            },
        });
        this._searchEl = search;
        var cats =
            this.ac && this.ac.cats && this.ac.cats.length
                ? this.ac.cats
                : ai.CAT_ORDER.map(function (c) {
                      return { key: c, name: ai.CAT_NAME[c] || c };
                  });
        var cat = E(
            'select',
            {
                class: 'cbi-input-select',
                change: function (ev) {
                    self.category = ev.target.value;
                    self.updateSlots(['ranking', 'devices']);
                },
            },
            [E('option', { value: '' }, _('All categories'))].concat(
                cats.map(function (c) {
                    return E('option', { value: c.key }, c.name || c.key);
                }),
            ),
        );
        cat.value = this.category;
        var allCb = E('input', {
            type: 'checkbox',
            change: function (ev) {
                self.showAllDevices = ev.target.checked;
                self.updateSlots(['devices']);
            },
        });
        allCb.checked = !!this.showAllDevices;
        return E('div', { class: 'wr-apps-devices-filters' }, [
            search,
            cat,
            E('label', { class: 'wr-apps-toggle' }, [allCb, ' ' + _('All devices')]),
            E(
                'button',
                {
                    class: 'btn cbi-button',
                    click: function () {
                        self.exportCsv();
                    },
                },
                _('Export CSV'),
            ),
        ]);
    },
    devicesGridCard: function () {
        var all = this.deviceList();
        var visible = (this.showAllDevices || this.search
            ? all
            : all.filter(this.isRecognized, this)
        ).filter(this.deviceMatches, this);
        var tiles = visible.map(this.deviceTile, this);
        var recognized = all.filter(this.isRecognized, this).length;
        return E('div', { class: 'wr-apps-panel wr-apps-devices-panel' }, [
            E('div', { class: 'wr-apps-panel-head' }, [
                E('h3', {}, _('Devices')),
                E('span', { class: 'wr-hint' }, _('%d recognized').format(recognized)),
            ]),
            this.devicesFilterBar(),
            tiles.length
                ? E('div', { class: 'wr-apps-tile-grid' }, tiles)
                : E(
                      'div',
                      { class: 'wr-empty' },
                      this.showAllDevices
                          ? _('No devices')
                          : _(
                                'No recognized devices yet. Turn on "All devices" to show every client.',
                            ),
                  ),
        ]);
    },
    openDevice: function (mac) {
        var self = this;
        this.closeModal();
        var body = E('div', { class: 'wr-apps-modal-body' });
        var panel = E(
            'div',
            {
                class: 'wr-apps-modal',
                click: function (ev) {
                    ev.stopPropagation();
                },
            },
            [body],
        );
        var overlay = E(
            'div',
            {
                class: 'wr-apps-modal-overlay',
                click: function (ev) {
                    if (ev.target === overlay) self.closeModal();
                },
            },
            [panel],
        );
        document.body.appendChild(overlay);
        this.modalEl = overlay;
        this.modalPanel = body;
        this.modalMac = mac;
        this.modalAll = false;
        this.modalSearch = '';
        this.modalCat = '';
        this.modalPage = 1;
        this._modalKey = function (ev) {
            if (ev.key === 'Escape') self.closeModal();
        };
        document.addEventListener('keydown', this._modalKey);
        this.renderModal();
    },
    closeModal: function () {
        if (this._modalKey) {
            document.removeEventListener('keydown', this._modalKey);
            this._modalKey = null;
        }
        if (this.modalEl && this.modalEl.parentNode)
            this.modalEl.parentNode.removeChild(this.modalEl);
        this.modalEl = null;
        this.modalPanel = null;
        this.modalMac = null;
    },
    renderModal: function () {
        if (!this.modalMac || !this.modalPanel) return;
        var mac = this.modalMac;
        var exists = this.deviceList().some(function (m) {
            return m === mac;
        });
        if (!exists) {
            this.closeModal();
            return;
        }
        // 轮询刷新时保留弹窗滚动位置，避免应用列表跳回顶部
        var box = this.modalEl && this.modalEl.firstChild;
        var top = box ? box.scrollTop || 0 : 0;
        dom.content(this.modalPanel, this.modalContent(mac));
        if (box) box.scrollTop = top;
        if (this._modalFocus) {
            this._modalFocus = false;
            var el = document.getElementById('wr-apps-modal-search');
            if (el) {
                el.focus();
                if (el.setSelectionRange) {
                    var v = el.value;
                    el.setSelectionRange(v.length, v.length);
                }
            }
        }
    },
    statTile: function (tone, label, value, hint) {
        return E('div', { class: 'wr-apps-stat tone-' + tone }, [
            E('div', { class: 'wr-apps-stat-label' }, label),
            E('div', { class: 'wr-apps-stat-value' }, value),
            E('div', { class: 'wr-apps-stat-hint' }, hint),
        ]);
    },
    modalContent: function (mac) {
        var self = this;
        var t = this.deviceTotals(mac);
        var name = this.devName(mac);
        var letter = (name || '?').trim().charAt(0).toUpperCase();
        var cur = this.currentAppOf(mac);
        var cats =
            this.ac && this.ac.cats && this.ac.cats.length
                ? this.ac.cats
                : ai.CAT_ORDER.map(function (c) {
                      return { key: c, name: ai.CAT_NAME[c] || c };
                  });
        var search = E('input', {
            type: 'text',
            id: 'wr-apps-modal-search',
            class: 'cbi-input-text',
            placeholder: _('Search app'),
            style: 'width:12em;max-width:100%',
            value: this.modalSearch,
            input: function (ev) {
                self.modalSearch = ev.target.value;
                self.modalPage = 1;
                self._modalFocus = true;
                self.renderModal();
            },
        });
        var cat = E(
            'select',
            {
                class: 'cbi-input-select',
                change: function (ev) {
                    self.modalCat = ev.target.value;
                    self.modalPage = 1;
                    self.renderModal();
                },
            },
            [E('option', { value: '' }, _('All categories'))].concat(
                cats.map(function (c) {
                    return E('option', { value: c.key }, c.name || c.key);
                }),
            ),
        );
        cat.value = this.modalCat;
        var allCb = E('input', {
            type: 'checkbox',
            change: function (ev) {
                self.modalAll = ev.target.checked;
                self.modalPage = 1;
                self.renderModal();
            },
        });
        allCb.checked = !!this.modalAll;
        var apps = this.deviceApps(mac, this.modalAll);
        var q = (this.modalSearch || '').toLowerCase();
        var filtered = apps.filter(function (a) {
            if (self.modalCat && a.cat !== self.modalCat) return false;
            if (
                q &&
                a.name.toLowerCase().indexOf(q) < 0 &&
                a.id.toLowerCase().indexOf(q) < 0
            )
                return false;
            return true;
        });
        // 正在使用的应用置顶，其余保持应用库顺序
        var now = Math.floor(Date.now() / 1000);
        filtered.sort(function (a, b) {
            var la = a.last && now - a.last <= 90 ? 1 : 0;
            var lb = b.last && now - b.last <= 90 ? 1 : 0;
            return lb - la;
        });
        // 分页展示，去掉应用列表内部滚动条
        var pageSize = this.modalPageSize || 10;
        var pages = Math.max(1, Math.ceil(filtered.length / pageSize));
        var page = Math.min(Math.max(1, this.modalPage || 1), pages);
        this.modalPage = page;
        var rows = filtered.slice((page - 1) * pageSize, page * pageSize).map(function (a) {
            return self.appRow(mac, a);
        });
        var pager = filtered.length > pageSize ? this.appPager(page, pages) : null;
        var other = t.traffic - t.bytes;
        return [
            E('div', { class: 'wr-apps-modal-head' }, [
                E('span', { class: 'wr-apps-avatar wr-apps-avatar-lg' }, letter),
                E('div', { class: 'wr-apps-modal-id' }, [
                    E('div', { class: 'wr-apps-modal-name' }, name),
                    E('div', { class: 'wr-apps-modal-mac' }, mac.toUpperCase()),
                ]),
                cur
                    ? E('span', { class: 'wr-apps-modal-cur' }, [
                          ai.appIcon(cur.id, cur.name),
                          E('span', {}, cur.name),
                          E('span', { class: 'wr-apps-live-tag' }, _('In use')),
                      ])
                    : null,
                E('span', { class: 'wr-apps-modal-spacer' }),
                E(
                    'button',
                    {
                        class: 'wr-apps-modal-close',
                        title: _('Close'),
                        click: function () {
                            self.closeModal();
                        },
                    },
                    '×',
                ),
            ]),
            E('div', { class: 'wr-apps-modal-content' }, [
                E('div', { class: 'wr-apps-stat-grid wr-apps-modal-stats' }, [
                    this.statTile(
                        'blue',
                        _('App usage time'),
                        wr.fmtDur(t.dur),
                        _('Identified apps'),
                    ),
                    this.statTile(
                        'green',
                        _('Traffic'),
                        wr.fmtBytes(t.traffic),
                        _('Total network traffic'),
                    ),
                    this.statTile('orange', _('Online'), wr.fmtDur(t.online), _('Online time')),
                    this.statTile('purple', _('Blocked'), '' + t.blocked, _('Blocked apps')),
                ]),
                this.statsBlock(mac),
                E('div', { class: 'wr-apps-device-actions' }, [
                    this.ac.enabled
                        ? E(
                              'button',
                              {
                                  class: 'btn cbi-button',
                                  click: function () {
                                      self.bulkPolicy(mac, 'block');
                                  },
                              },
                              _('Block all used'),
                          )
                        : null,
                    this.ac.enabled && t.blocked
                        ? E(
                              'button',
                              {
                                  class: 'btn cbi-button',
                                  click: function () {
                                      self.bulkPolicy(mac, 'allow');
                                  },
                              },
                              _('Allow all blocked'),
                          )
                        : null,
                ]),
                E('div', { class: 'wr-apps-modal-filters' }, [
                    search,
                    cat,
                    E('label', { class: 'wr-apps-toggle' }, [allCb, ' ' + _('All apps')]),
                ]),
                rows.length
                    ? E('div', { class: 'wr-apps-app-list wr-apps-modal-apps' }, rows)
                    : E('div', { class: 'wr-muted' }, _('No app usage in this period')),
                pager,
                other >= 1024
                    ? E('div', { class: 'wr-apps-app-row wr-apps-other' }, [
                          E('div', { class: 'wr-app-cell' }, [
                              E('span', { class: 'wr-app-name' }, _('Other apps')),
                          ]),
                          E('span', { class: 'wr-apps-tag' }, '-'),
                          E('span', { class: 'wr-app-dur' }, '-'),
                          E('span', { class: 'wr-app-dur' }, wr.fmtBytes(other)),
                          E('span', { class: 'wr-muted' }, '-'),
                      ])
                    : null,
                E(
                    'div',
                    { class: 'wr-appctl-tip' },
                    _(
                        'Identified by DNS, TLS/QUIC SNI and byte signatures; private encrypted protocols may still be missed.',
                    ),
                ),
            ]),
        ];
    },
    appPager: function (page, pages) {
        var self = this;
        var out = [];
        function btn(label, target, disabled, active) {
            var attrs = {
                type: 'button',
                class: 'wr-apps-page-btn' + (active ? ' active' : ''),
                click: function () {
                    if (disabled || active) return;
                    self.modalPage = target;
                    self.renderModal();
                },
            };
            if (disabled) attrs.disabled = true;
            return E('button', attrs, label);
        }
        out.push(btn(_('Previous'), page - 1, page <= 1, false));
        var nums = [];
        if (pages <= 7) {
            for (var i = 1; i <= pages; i++) nums.push(i);
        } else {
            nums.push(1);
            var start = Math.max(2, page - 1);
            var end = Math.min(pages - 1, page + 1);
            if (start > 2) nums.push('...');
            for (var j = start; j <= end; j++) nums.push(j);
            if (end < pages - 1) nums.push('...');
            nums.push(pages);
        }
        nums.forEach(function (n) {
            if (n === '...') out.push(E('span', { class: 'wr-apps-page-ellipsis' }, '…'));
            else out.push(btn('' + n, n, false, n === page));
        });
        out.push(btn(_('Next'), page + 1, page >= pages, false));
        return E('div', { class: 'wr-apps-pager' }, out);
    },
    pageHeader: function () {
        var self = this;
        return E('div', { class: 'wr-apps-head' }, [
            this.tabs(),
            E('div', { class: 'wr-apps-head-right' }, [
                this.metricTabs(),
                E('span', { class: 'wr-hint' }, _('Auto refresh every 10s')),
                E(
                    'button',
                    {
                        class: 'btn cbi-button wr-apps-refresh',
                        click: function (ev) {
                            var btn = ev && ev.target ? ev.target : null;
                            if (!btn || btn.disabled) return;
                            var label = btn.textContent;
                            btn.disabled = true;
                            btn.textContent = _('Refreshing...');
                            self.refresh(null, true)
                                .then(function () {
                                    btn.disabled = false;
                                    btn.textContent = label;
                                    if (self.ac && self.ac.ok)
                                        wr.notify('success', _('Refreshed'));
                                    else
                                        wr.notify(
                                            'danger',
                                            _('App statistics are unavailable.'),
                                        );
                                })
                                .catch(function () {
                                    btn.disabled = false;
                                    btn.textContent = label;
                                    wr.notify(
                                        'danger',
                                        _('Failed') + ': ' + _('request rejected'),
                                    );
                                });
                        },
                    },
                    _('Refresh'),
                ),
            ]),
        ]);
    },
    controlCard: function () {
        var self = this;
        var ac = this.ac;
        function toggle(label, checked, disabled, onchange, hint) {
            var cb = E('input', {
                type: 'checkbox',
                class: 'wr-switch-input',
                change: function (ev) {
                    onchange(ev.target.checked);
                },
            });
            cb.checked = !!checked;
            cb.disabled = !!disabled;
            return E('label', { class: 'wr-apps-toggle', title: hint || '' }, [
                cb,
                ' ' + label,
            ]);
        }
        function modeRow(label, on) {
            return E('div', { class: 'wr-apps-mode-row' }, [
                E('span', { class: 'wr-apps-mode-name' }, label),
                E(
                    'span',
                    { class: 'wr-apps-mode-state ' + (on ? 'on' : 'off') },
                    on ? _('Enabled') : _('Disabled'),
                ),
            ]);
        }
        return E('div', { class: 'wr-apps-panel wr-apps-side-card wr-apps-control' }, [
            E('div', { class: 'wr-apps-panel-head' }, [
                E('h3', {}, _('App Usage & Access Control')),
                toggle(
                    _('Enable'),
                    !!ac.enabled,
                    false,
                    function (on) {
                        self.saveAppctl({ enabled: on });
                    },
                    _('Collect app usage and enforce per-device rules'),
                ),
            ]),
            E('div', { class: 'wr-apps-mode-list' }, [
                modeRow(_('Precise mode'), ac.enhanced === true),
                modeRow(_('Strict mode'), ac.strict === true),
            ]),
            E(
                'div',
                { class: 'wr-apps-mode-tip' },
                _('Precise and Strict mode are configured in Advanced Settings.'),
            ),
            E(
                'a',
                { class: 'wr-apps-link', href: L.url('admin/mesh/management/advanced') },
                _('Go to Advanced Settings'),
            ),
            E(
                'div',
                { class: 'wr-hint' },
                _('Tracking %d of %d apps').format(
                    (ac.cfg && ac.cfg.tracked) || 0,
                    (ac.cfg && ac.cfg.apps) || 0,
                ),
            ),
            ac.enabled
                ? E(
                      'div',
                      { class: 'wr-hint' },
                      _('Changes apply immediately; DNS may restart briefly.'),
                  )
                : E(
                      'div',
                      { class: 'wr-apps-warn' },
                      _('Enable app control to start collecting usage.'),
                  ),
        ]);
    },
    guideCard: function () {
        var self = this;
        var ac = this.ac;
        var on = ac.enabled === true;
        var actions = [];
        if (!on)
            actions.push(
                E(
                    'button',
                    {
                        class: 'btn cbi-button-positive',
                        click: function () {
                            self.saveAppctl({ enabled: true });
                        },
                    },
                    _('Enable now'),
                ),
            );
        actions.push(
            E(
                'a',
                { class: 'btn cbi-button', href: L.url('admin/mesh/management/advanced') },
                _('Advanced Settings'),
            ),
        );
        actions.push(
            E(
                'button',
                {
                    class: 'btn cbi-button',
                    click: function () {
                        self.refresh();
                    },
                },
                _('Refresh'),
            ),
        );
        return E('div', { class: 'wr-apps-panel wr-apps-guide' }, [
            E('h3', {}, on ? _('Waiting for app data') : _('App recognition is off')),
            E(
                'div',
                { class: 'wr-hint' },
                on
                    ? _(
                          'App control is enabled. Turn on Precise mode in Advanced Settings for better recognition; data usually appears within 1-2 minutes.',
                      )
                    : _(
                          'Turn on app control to collect app usage. Precise mode can be enabled in Advanced Settings.',
                      ),
            ),
            on && ac.ecm
                ? E(
                      'div',
                      { class: 'wr-apps-warn' },
                      _(
                          'NSS hardware acceleration is still running; app statistics may stay empty. Restart the plugin service to apply the pause.',
                      ),
                  )
                : null,
            E('div', { class: 'wr-apps-guide-actions' }, actions),
        ]);
    },
    renderBody: function () {
        if (!this.bodyEl) return;
        this._slots = null;
        var ac = this.ac;
        if (!ac) {
            this.closeModal();
            dom.content(this.bodyEl, [
                E(
                    'div',
                    { class: 'alert-message danger' },
                    _('Cannot reach wifiroamd. Make sure the service is running.'),
                ),
            ]);
            return;
        }
        if (!ac.ok) {
            this.closeModal();
            dom.content(this.bodyEl, [
                E(
                    'div',
                    { class: 'alert-message warning' },
                    ac.error === 'not_cap'
                        ? _('Configure app usage and access control on the main AP.')
                        : _('App statistics are unavailable.'),
                ),
            ]);
            return;
        }
        // 还没有任何识别数据时，只显示开关和引导，避免整页空面板
        if (!Object.keys(ac.stats || {}).length) {
            this.closeModal();
            dom.content(this.bodyEl, [this.controlCard(), this.guideCard()]);
            return;
        }
        this.buildSlots();
    },
    buildSlots: function () {
        var names = [
            'header',
            'live',
            'overview',
            'ranking',
            'control',
            'deviceRank',
            'category',
            'trend',
            'devices',
            'time',
        ];
        var slots = {};
        names.forEach(function (n) {
            slots[n] = E('div', { class: 'wr-apps-slot' });
        });
        this._slots = slots;
        dom.content(this.bodyEl, [
            slots.header,
            E('div', { class: 'wr-apps-top' }, [slots.control]),
            E('div', { class: 'wr-apps-grid' }, [
                slots.overview,
                slots.category,
                slots.ranking,
                slots.deviceRank,
                slots.live,
                slots.trend,
                slots.devices,
                slots.time,
            ]),
            E(
                'div',
                { class: 'wr-appctl-tip' },
                _('Usage is counted only while app control is enabled.'),
            ),
        ]);
        this.updateSlots(names);
    },
    updateSlots: function (names) {
        if (!this._slots || !this.bodyEl) return this.renderBody();
        var map = {
            header: this.pageHeader,
            overview: this.overviewCard,
            ranking: this.rankingPanel,
            control: this.controlCard,
            live: this.activeAppsPanel,
            deviceRank: this.devicesPanel,
            category: this.categoryPanel,
            trend: this.trendPanel,
            devices: this.devicesGridCard,
            time: this.timeControlPanel,
        };
        names.forEach(function (n) {
            var slot = this._slots[n];
            if (!slot) return;
            var fn = map[n];
            var node = fn ? fn.call(this) : null;
            if (!node) {
                dom.content(slot, []);
                slot.style.display = 'none';
                return;
            }
            slot.style.display = '';
            dom.content(slot, [node]);
        }, this);
        this.renderModal();
        if (this._focusSearch && this._searchEl && this._searchEl.focus) {
            this._focusSearch = false;
            this._searchEl.focus();
            var v = this._searchEl.value;
            if (this._searchEl.setSelectionRange)
                this._searchEl.setSelectionRange(v.length, v.length);
        }
    },
    render: function (data) {
        this.ac = data[0] || null;
        this.history = data[1] || null;
        this.ban = data[2] || null;
        this.buildNames(this.history);
        this.buildAppMaps();
        poll.add(L.bind(this.refresh, this), 10);
        this.bodyEl = E('div', { id: 'wr-apps-body' });
        var root = E('div', { class: 'wr-page wr-apps-page', id: 'wr-apps' }, [
            E('link', {
                rel: 'stylesheet',
                href: L.resource('wifiroam/wifiroam.css') + '?v=' + APP_CSS_VER,
            }),
            this.bodyEl,
        ]);
        window.setTimeout(L.bind(this.renderBody, this), 0);
        return root;
    },
    handleSaveApply: null,
    handleSave: null,
    handleReset: null,
});
