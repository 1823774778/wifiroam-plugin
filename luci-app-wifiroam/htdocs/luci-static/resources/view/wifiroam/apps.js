'use strict';
'require view';
'require ui';
'require poll';
'require dom';
'require wifiroam.common as wr';
'require wifiroam.appicons as ai';

var SVGNS = 'http://www.w3.org/2000/svg';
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
    onlyUsed: true,
    onlyBlocked: false,
    showAllDevices: false,
    expanded: {},
    saving: 0,
    reqSeq: 0,
    bodyEl: null,
    _searchEl: null,
    _focusSearch: false,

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
    banRule: function (mac) {
        var rule = null;
        ((this.ban && this.ban.items) || []).forEach(function (b) {
            if (keyOf(b.mac || b) === mac) rule = b;
        });
        return rule;
    },
    scheduleBlock: function (mac) {
        var self = this;
        var ok = !!(this.ban && this.ban.ok);
        var btn = E(
            'button',
            { class: 'btn cbi-button-positive', disabled: true },
            _('Save'),
        );
        var ctl = wr.scheduleControls({
            mac: mac,
            loading: !ok,
            enabled: ok && this.ban.enabled !== false,
            onEnable: function (on) {
                if (!ok) return;
                ctl.setBusy(true);
                btn.disabled = true;
                wr.call('set_ban', { enabled: on })
                    .then(function (res) {
                        if (res && res.ok)
                            wr.notify('success', on ? _('Enabled') : _('Disabled'));
                        else
                            wr.notify(
                                'danger',
                                _('Failed') + ': ' + ((res && res.error) || _('unknown')),
                            );
                        return self.refresh().then(function () {
                            self.renderBody();
                        });
                    })
                    .catch(function () {
                        wr.notify('danger', _('Failed') + ': ' + _('request rejected'));
                        return self.refresh().then(function () {
                            self.renderBody();
                        });
                    });
            },
        });
        if (!ok) {
            ctl.setBusy(true);
            ctl.setStatus('', _('Configure on the main AP'));
        } else {
            var rule = this.banRule(mac);
            if (rule) ctl.load(rule);
            else {
                ctl.clear();
                ctl.setStatus('', _('No rule yet'));
            }
            btn.disabled = false;
        }
        btn.addEventListener('click', function () {
            if (!ok) return;
            if (!ctl.read().weekdays.length) {
                wr.notify('danger', _('Select at least one day'));
                return;
            }
            wr.setBusy(btn, true, _('Saving...'));
            ctl.setBusy(true);
            ctl.save({ name: self.devName(mac) })
                .then(function (res) {
                    wr.setBusy(btn, false);
                    if (res && res.ok) wr.notify('success', _('Saved'));
                    else
                        wr.notify(
                            'danger',
                            _('Failed') + ': ' + ((res && res.error) || _('unknown')),
                        );
                    return self.refresh().then(function () {
                        self.renderBody();
                    });
                })
                .catch(function () {
                    wr.setBusy(btn, false);
                    wr.notify('danger', _('Failed') + ': ' + _('request rejected'));
                    return self.refresh().then(function () {
                        self.renderBody();
                    });
                });
        });
        ctl.actions.appendChild(btn);
        return ctl.el;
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
        this.deviceList().forEach(function (mac) {
            self.deviceApps(mac).forEach(function (a) {
                var o = (agg[a.id] = agg[a.id] || {
                    id: a.id,
                    name: a.name,
                    cat: a.cat,
                    dur: 0,
                    bytes: 0,
                });
                o.dur += a.dur;
                o.bytes += a.bytes;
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
        out.sort(function (a, b) {
            return (metric === 'time' ? b.dur - a.dur : b.bytes - a.bytes) ||
                a.name.localeCompare(b.name);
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
                return self.refresh().then(function () {
                    self.renderBody();
                });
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
                return self.refresh().then(function () {
                    self.renderBody();
                });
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
                return self.refresh().then(function () {
                    self.renderBody();
                });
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
        return !!(box && el && box.contains(el) && /^(INPUT|SELECT|TEXTAREA)$/.test(el.tagName));
    },
    refresh: function () {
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
                if (this.saving > 0 || this.hasFocus()) return;
                this.renderBody();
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
                        click: function () {
                            self.period = t[0];
                            self.renderBody();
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
                        click: function () {
                            self.metric = t[0];
                            self.renderBody();
                        },
                    },
                    t[1],
                );
            }),
        );
    },
    summaryCards: function () {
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
        function card(label, value, hint) {
            return E('div', { class: 'wr-apps-card' }, [
                E('div', { class: 'wr-apps-cap' }, label),
                E('div', { class: 'wr-apps-value' }, value),
                hint ? E('div', { class: 'wr-apps-hint' }, hint) : null,
            ]);
        }
        return E('div', { class: 'wr-apps-summary' }, [
            card(_('App usage time'), wr.fmtDur(dur), _('Identified apps')),
            card(_('Traffic'), wr.fmtBytes(bytes), _('Total network traffic')),
            card(_('Active devices'), '' + active, _('With app usage in this period')),
            card(_('Active apps'), '' + Object.keys(appSet).length, _('Recognized in this period')),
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
        var max = apps.reduce(function (m, a) {
            return Math.max(m, self.metric === 'time' ? a.dur : a.bytes);
        }, 0);
        var rows = apps.map(function (a, idx) {
            var value = self.metric === 'time' ? a.dur : a.bytes;
            var text = self.metric === 'time' ? wr.fmtDur(a.dur) : wr.fmtBytes(a.bytes);
            return E('div', { class: 'wr-apps-rank-row' }, [
                E('span', { class: 'wr-apps-rank-n' }, '' + (idx + 1)),
                ai.appCell(a.id, a.name, false),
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
            E('div', { class: 'wr-apps-panel-head' }, [
                E('h3', {}, _('Top apps')),
                this.metricTabs(),
            ]),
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
                        self.expanded[d.mac] = true;
                        self.renderBody();
                        var el = document.getElementById('wr-apps-dev-' + d.mac);
                        if (el) el.scrollIntoView({ block: 'center', behavior: 'smooth' });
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
        return E('div', { class: 'wr-apps-app-row' + (a.blocked ? ' wr-apps-blocked' : '') }, [
            ai.appCell(a.id, a.name, live),
            E('span', { class: 'wr-apps-tag' }, this.catName(meta.cat)),
            E('span', { class: 'wr-app-dur' }, wr.fmtDur(a.dur)),
            E('span', { class: 'wr-app-dur' }, wr.fmtBytes(a.bytes)),
            ctl,
        ]);
    },
    deviceCard: function (mac) {
        var self = this;
        var t = this.deviceTotals(mac);
        var apps = this.deviceApps(mac);
        var open = !!this.expanded[mac];
        var now = Math.floor(Date.now() / 1000);
        var live = t.last && now - t.last < 90;
        var cur = null;
        apps.forEach(function (a) {
            if (a.last && now - a.last < 90 && (!cur || a.last > cur.last)) cur = a;
        });
        // 取消「仅看已用」、按分类筛选或搜索时，展示 cfg 中的全部应用，
        // 未进入常用跟踪列表的应用也能在这里直接封禁。
        var pool =
            !this.onlyUsed || this.search || this.category
                ? this.deviceApps(mac, true)
                : apps;
        var filtered = pool.filter(function (a) {
            if (self.onlyBlocked && !a.blocked) return false;
            if (self.onlyUsed && a.dur <= 0 && a.bytes <= 0 && !a.blocked) return false;
            if (self.category && a.cat !== self.category) return false;
            if (self.search) {
                var q = self.search.toLowerCase();
                var hit =
                    a.name.toLowerCase().indexOf(q) >= 0 ||
                    a.id.toLowerCase().indexOf(q) >= 0 ||
                    self.devName(mac).toLowerCase().indexOf(q) >= 0 ||
                    mac.toLowerCase().indexOf(q) >= 0;
                if (!hit) return false;
            }
            return true;
        });
        if (self.onlyUsed && !filtered.length && !t.blocked && t.traffic <= 0) return null;
        if (self.onlyBlocked && !filtered.length) return null;
        if (self.search && !filtered.length) {
            var q = self.search.toLowerCase();
            if (
                self.devName(mac).toLowerCase().indexOf(q) < 0 &&
                mac.toLowerCase().indexOf(q) < 0
            )
                return null;
        }
        var topNames = apps
            .slice()
            .sort(function (a, b) {
                return b.dur - a.dur;
            })
            .slice(0, 3)
            .map(function (a) {
                return a.name;
            });
        var head = E(
            'div',
            {
                class: 'wr-apps-device-head',
                click: function (ev) {
                    if (ev.target && /^(SELECT|OPTION|BUTTON|INPUT|A)$/.test(ev.target.tagName))
                        return;
                    self.expanded[mac] = !open;
                    self.renderBody();
                },
            },
            [
                E('span', { class: 'wr-apps-device-name' }, this.devName(mac)),
                E('span', { class: 'wr-apps-device-mac' }, mac.toUpperCase()),
                live ? E('span', { class: 'wr-app-live', title: _('In use') }, '') : null,
                cur
                    ? E('span', { class: 'wr-apps-device-cur', title: _('In use') }, [
                          ai.appIcon(cur.id, cur.name),
                          E('span', {}, cur.name),
                      ])
                    : null,
                E(
                    'span',
                    { class: 'wr-apps-device-meta' },
                    wr.fmtDur(t.dur) +
                        ' · ' +
                        wr.fmtBytes(t.traffic) +
                        (t.online > 0 ? ' · ' + _('Online') + ' ' + wr.fmtDur(t.online) : ''),
                ),
                t.blocked
                    ? E(
                          'span',
                          { class: 'wr-badge wr-badge-off' },
                          _('%d blocked').format(t.blocked),
                      )
                    : null,
                E('span', { class: 'wr-apps-chevron' }, open ? '▾' : '▸'),
            ],
        );
        var body = null;
        if (open) {
            var list = filtered.map(function (a) {
                return self.appRow(mac, a);
            });
            var other = t.traffic - t.bytes;
            body = E('div', { class: 'wr-apps-device-body' }, [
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
                    topNames.length
                        ? E('span', { class: 'wr-hint' }, _('Top') + ': ' + topNames.join(', '))
                        : null,
                ]),
                list.length
                    ? E('div', { class: 'wr-apps-app-list' }, list)
                    : E('div', { class: 'wr-muted' }, _('No app usage in this period')),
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
                E('div', { class: 'wr-apps-sched' }, [this.scheduleBlock(mac)]),
                E(
                    'div',
                    { class: 'wr-appctl-tip' },
                    _('Identified by DNS lookups; encrypted DNS may bypass detection.'),
                ),
            ]);
        }
        return E(
            'div',
            { class: 'wr-apps-device' + (open ? ' open' : ''), id: 'wr-apps-dev-' + mac },
            [head, body],
        );
    },
    toolbar: function () {
        var self = this;
        var search = E('input', {
            type: 'text',
            class: 'cbi-input-text',
            placeholder: _('Search device / app'),
            style: 'width:16em;max-width:100%',
            value: this.search,
            input: function (ev) {
                self.search = ev.target.value;
                self._focusSearch = true;
                self.renderBody();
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
                    self.renderBody();
                },
            },
            [E('option', { value: '' }, _('All categories'))].concat(
                cats.map(function (c) {
                    return E('option', { value: c.key }, c.name || c.key);
                }),
            ),
        );
        cat.value = this.category;
        var used = E('input', {
            type: 'checkbox',
            change: function (ev) {
                self.onlyUsed = ev.target.checked;
                self.renderBody();
            },
        });
        used.checked = !!this.onlyUsed;
        var allCb = E('input', {
            type: 'checkbox',
            change: function (ev) {
                self.showAllDevices = ev.target.checked;
                self.renderBody();
            },
        });
        allCb.checked = !!this.showAllDevices;
        var blocked = E('input', {
            type: 'checkbox',
            change: function (ev) {
                self.onlyBlocked = ev.target.checked;
                self.renderBody();
            },
        });
        blocked.checked = !!this.onlyBlocked;
        return E('div', { class: 'wr-toolbar wr-apps-toolbar' }, [
            search,
            cat,
            E('label', { class: 'wr-apps-toggle' }, [allCb, ' ' + _('All devices')]),
            E('label', { class: 'wr-apps-toggle' }, [used, ' ' + _('Only used')]),
            E('label', { class: 'wr-apps-toggle' }, [blocked, ' ' + _('Only blocked')]),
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
        return E('div', { class: 'wr-apps-panel wr-apps-control' }, [
            E('div', { class: 'wr-apps-panel-head' }, [
                E('h3', {}, _('App Usage & Access Control')),
                toggle(
                    _('Enable'),
                    !!ac.enabled,
                    false,
                    function (on) {
                        // 首次开启时同步启用精准模式，否则终端自带 DNS 会绕过识别
                        self.saveAppctl({ enabled: on, enhanced: on ? true : ac.enhanced });
                    },
                    _('Collect app usage and enforce per-device rules'),
                ),
            ]),
            E('div', { class: 'wr-apps-controls' }, [
                toggle(
                    _('Precise mode'),
                    ac.enhanced === true,
                    false,
                    function (on) {
                        self.saveAppctl({ enhanced: on });
                    },
                    _('Redirect client DNS and suspend hardware offload for accurate recognition'),
                ),
                toggle(
                    _('Strict mode'),
                    ac.strict === true,
                    false,
                    function (on) {
                        self.saveAppctl({ strict: on });
                    },
                    _('Also block DoT/DoH and QUIC for devices with blocked apps'),
                ),
                ac.enabled && !ac.enhanced
                    ? E(
                          'span',
                          { class: 'wr-apps-warn' },
                          _('Turn on Precise mode for reliable app recognition'),
                      )
                    : null,
                E(
                    'a',
                    { href: '#/admin/mesh/management/advanced' },
                    _('Advanced Settings'),
                ),
                E(
                    'span',
                    { class: 'wr-hint' },
                    _('Tracking %d of %d apps').format(
                        (ac.cfg && ac.cfg.tracked) || 0,
                        (ac.cfg && ac.cfg.apps) || 0,
                    ),
                ),
                E(
                    'span',
                    { class: 'wr-hint' },
                    _('Changes apply immediately; DNS may restart briefly.'),
                ),
            ]),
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
                            self.saveAppctl({ enabled: true, enhanced: true });
                        },
                    },
                    _('Enable now'),
                ),
            );
        actions.push(
            E(
                'a',
                { class: 'btn cbi-button', href: '#/admin/mesh/management/advanced' },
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
                          'App control is enabled. Precise mode and DNS redirection improve recognition; data usually appears within 1-2 minutes.',
                      )
                    : _('Turn on app control to collect app usage. Precise mode is recommended.'),
            ),
            E('div', { class: 'wr-apps-guide-actions' }, actions),
        ]);
    },
    renderBody: function () {
        if (!this.bodyEl) return;
        var ac = this.ac;
        if (!ac) {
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
            dom.content(this.bodyEl, [this.controlCard(), this.guideCard()]);
            return;
        }
        var allDevices = this.deviceList();
        // 默认只展示已识别出应用的设备；搜索时放开限制以便找到任意终端。
        var visible =
            this.showAllDevices || this.search
                ? allDevices
                : allDevices.filter(this.isRecognized, this);
        var devices = visible
            .map(L.bind(this.deviceCard, this))
            .filter(function (x) {
                return x != null;
            });
        dom.content(this.bodyEl, [
            E('div', { class: 'wr-toolbar' }, [
                this.tabs(),
                E('span', { class: 'wr-hint' }, _('Auto refresh every 15s')),
            ]),
            this.controlCard(),
            this.summaryCards(),
            this.activeApps().length ? this.activeAppsPanel() : null,
            E('div', { class: 'wr-apps-grid' }, [
                this.rankingPanel(),
                this.devicesPanel(),
            ]),
            this.toolbar(),
            devices.length
                ? E('div', { class: 'wr-apps-devices' }, devices)
                : E(
                      'div',
                      { class: 'wr-empty' },
                      this.showAllDevices
                          ? _('No devices')
                          : _(
                                'No recognized devices yet. Turn on "All devices" to show every client.',
                            ),
                  ),
            E(
                'div',
                { class: 'wr-appctl-tip' },
                _('Usage is counted only while app control is enabled.'),
            ),
        ]);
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
        poll.add(L.bind(this.refresh, this), 15);
        this.bodyEl = E('div', { id: 'wr-apps-body' });
        var root = E('div', { class: 'wr-page wr-apps-page', id: 'wr-apps' }, [
            wr.css(),
            this.bodyEl,
        ]);
        window.setTimeout(L.bind(this.renderBody, this), 0);
        return root;
    },
    handleSaveApply: null,
    handleSave: null,
    handleReset: null,
});
