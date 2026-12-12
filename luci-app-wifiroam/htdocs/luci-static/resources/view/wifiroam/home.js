/*
 * wifiroam LuCI frontend - home page with the plugin service controls.
 */
'use strict';
'require view';
'require poll';
'require dom';
'require rpc';
'require wifiroam.common as wr';
var callServiceList = rpc.declare({
    object: 'service',
    method: 'list',
    params: ['name'],
    expect: { '': {} },
});
var callRcList = rpc.declare({ object: 'rc', method: 'list', expect: { '': {} } });
var callRcInit = rpc.declare({ object: 'rc', method: 'init', params: ['name', 'action'] });
var REQUIRED_VERSION = 27;
return view.extend({
    st: null,
    svc: null,
    rclist: null,
    load: function () {
        return Promise.all([
            wr.safeCall('status'),
            callServiceList('wifiroam').catch(function () {
                return null;
            }),
            callRcList().catch(function () {
                return null;
            }),
        ]);
    },
    versionStale: function () {
        var st = this.st;
        // 守护进程没起来时无法比较版本（这时页面应提示服务未运行，
        // 而不是让用户去「重启修复版本」）
        if (!st || !st.role || st.version == null) return false;
        return st.version !== REQUIRED_VERSION;
    },
    svcRunning: function () {
        var s = this.svc && this.svc.wifiroam;
        var inst = (s && s.instances) || {};
        for (var k in inst) if (inst[k] && inst[k].running) return true;
        return false;
    },
    svcEnabled: function () {
        var r = this.rclist && this.rclist.wifiroam;
        return !!(r && r.enabled);
    },
    svcInstance: function () {
        var s = this.svc && this.svc.wifiroam;
        var inst = (s && s.instances) || {};
        for (var k in inst) if (inst[k] && inst[k].running) return inst[k];
        return null;
    },
    actionText: function (action) {
        return (
            { start: _('Start'), stop: _('Stop'), restart: _('Restart') }[action] ||
            _('Service action applied')
        );
    },
    refreshService: function () {
        var self = this;
        return Promise.all([
            callServiceList('wifiroam').catch(function () {
                return null;
            }),
            callRcList().catch(function () {
                return null;
            }),
        ]).then(function (res) {
            self.svc = res[0];
            self.rclist = res[1];
            var box = document.getElementById('wr-svc');
            if (box) dom.content(box, self.renderServicePanel());
            var info = document.getElementById('wr-info');
            if (info) dom.content(info, self.renderInfoPanel());
        });
    },
    refreshStatus: function () {
        var self = this;
        return Promise.all([
            wr.safeCall('status'),
            callServiceList('wifiroam').catch(function () {
                return null;
            }),
            callRcList().catch(function () {
                return null;
            }),
        ]).then(function (res) {
            if (res[0]) {
                self.st = res[0];
                var sb = document.getElementById('wr-status');
                if (sb) dom.content(sb, wr.statusBar(self.st));
            }
            if (res[1]) self.svc = res[1];
            if (res[2]) self.rclist = res[2];
            var info = document.getElementById('wr-info');
            if (info) dom.content(info, self.renderInfoPanel());
            var vw = document.getElementById('wr-verwarn');
            if (vw) dom.content(vw, self.renderVerWarn());
        });
    },
    serviceAction: function (action) {
        var self = this;
        var label = this.actionText(action);
        var btn = this.svcBtns ? this.svcBtns[action] : null;
        wr.setBusy(btn, true, _('Working...'));
        return callRcInit('wifiroam', action)
            .then(function (rc) {
                if (rc) throw new Error(_('Command failed'));
                if (action !== 'restart') return null;
                return self.repairIfStale();
            })
            .then(function (repaired) {
                if (repaired === true)
                    wr.notify(
                        'warning',
                        _('The running version was outdated and has been repaired automatically.'),
                    );
                else if (repaired === false)
                    wr.notify(
                        'danger',
                        _(
                            'Version mismatch persists after repair. Please update the plugin packages.',
                        ),
                    );
                else wr.notify('success', _('Service action applied') + ': ' + label);
                return new Promise(function (resolve) {
                    window.setTimeout(resolve, 1500);
                }).then(function () {
                    window.location.reload();
                });
            })
            .catch(function (e) {
                wr.notify(
                    'danger',
                    _('Service action failed') + ': ' + (e && e.message ? e.message : label),
                );
                wr.setBusy(btn, false);
                return self.refreshService();
            });
    },
    repairIfStale: function () {
        function ready() {
            return wr.safeCall('status').then(function (st) {
                return !!(st && st.version === REQUIRED_VERSION);
            });
        }
        return wr.pollUntil(ready, 1000, 12000).then(function (ok) {
            if (ok) return null;
            return callRcInit('wifiroam', 'stop')
                .catch(function () {
                    return null;
                })
                .then(function () {
                    return new Promise(function (resolve) {
                        window.setTimeout(resolve, 800);
                    });
                })
                .then(function () {
                    return callRcInit('wifiroam', 'start').catch(function () {
                        return null;
                    });
                })
                .then(function () {
                    return wr.pollUntil(ready, 1000, 15000);
                })
                .then(function (ok2) {
                    return !!ok2;
                });
        });
    },
    toggleAutostart: function (on) {
        var self = this;
        return callRcInit('wifiroam', on ? 'enable' : 'disable')
            .then(function (rc) {
                if (rc) throw new Error(_('Command failed'));
                wr.notify(
                    'info',
                    on
                        ? _('Service will start automatically on boot')
                        : _('Service autostart disabled'),
                );
                return self.refreshService();
            })
            .catch(function () {
                wr.notify('danger', _('Service action failed'));
                return self.refreshService();
            });
    },
    renderServicePanel: function () {
        var self = this;
        var running = this.svcRunning();
        var enabled = this.svcEnabled();
        var btns = {};
        function actBtn(action, label, cls) {
            var attrs = {
                class: 'btn ' + cls,
                click: function () {
                    self.serviceAction(action);
                },
            };
            if ((action === 'start' && running) || (action === 'stop' && !running))
                attrs.disabled = 'disabled';
            var b = E('button', attrs, label);
            btns[action] = b;
            return b;
        }
        this.svcBtns = btns;
        var auto = E('input', { type: 'checkbox', class: 'wr-switch-input' });
        auto.checked = enabled;
        auto.addEventListener('change', function () {
            self.toggleAutostart(auto.checked).then(function () {
                if (!self.rclist) return;
                auto.checked = self.svcEnabled();
            });
        });
        return E('div', { class: 'wr-panel wr-panel-service' }, [
            E('h3', {}, _('Plugin Service')),
            E('div', { class: 'wr-svc-row' }, [
                E(
                    'span',
                    { class: 'wr-badge ' + (running ? 'wr-badge-on' : 'wr-badge-off') },
                    running ? _('Running') : _('Stopped'),
                ),
                E(
                    'span',
                    { class: 'wr-hint' },
                    _(
                        'wifiroamd is the daemon that discovers APs and applies roaming configuration.',
                    ),
                ),
            ]),
            E('div', { class: 'wr-toolbar' }, [
                actBtn('start', _('Start'), 'cbi-button-positive'),
                actBtn('stop', _('Stop'), 'cbi-button-negative'),
                actBtn('restart', _('Restart'), 'cbi-button-action'),
                E('label', { class: 'wr-svc-auto' }, [auto, ' ', _('Start automatically on boot')]),
            ]),
        ]);
    },
    renderInfoPanel: function () {
        var st = this.st || {};
        var running = this.svcRunning();
        var inst = this.svcInstance();
        var started = running && st.daemon_started ? Number(st.daemon_started) : null;
        var uptime = null;
        if (running) {
            if (inst && inst.uptime != null) uptime = Number(inst.uptime);
            else if (started) uptime = Math.max(0, Math.floor(Date.now() / 1000) - started);
        }
        var rows = [
            [_('Daemon Version'), st.version != null ? 'v' + st.version : '-'],
            [_('Service Status'), running ? _('Running') : _('Stopped')],
            [_('Start on Boot'), this.svcEnabled() ? _('Enabled') : _('Disabled')],
            [_('Started At'), started ? wr.fmtTime(started) : '-'],
            [_('Running For'), uptime != null ? wr.fmtDur(uptime) : '-'],
            [_('Firmware'), st.firmware || '-'],
        ];
        return E('div', { class: 'wr-panel wr-panel-info' }, [
            E('h3', {}, _('Plugin Information')),
            E(
                'div',
                { class: 'wr-info-grid' },
                rows.map(function (r) {
                    return E('div', { class: 'wr-info-item' }, [
                        E('div', { class: 'wr-info-key' }, r[0]),
                        E('div', { class: 'wr-info-val' }, r[1]),
                    ]);
                }),
            ),
        ]);
    },
    renderVerWarn: function () {
        if (!this.versionStale()) return '';
        return E(
            'div',
            { class: 'alert-message warning' },
            _(
                'The running wifiroamd version does not match this LuCI app. Click Restart to repair automatically.',
            ),
        );
    },
    render: function (data) {
        this.st = (data && data[0]) || {};
        this.svc = data && data[1];
        this.rclist = data && data[2];
        poll.add(L.bind(this.refreshStatus, this), 10);
        return E('div', { id: 'wr-home', class: 'wr-page' }, [
            wr.css(),
            E('div', { id: 'wr-status' }, wr.statusBar(this.st || {})),
            // 版本提示随轮询更新：重启修复后无需手动刷新页面即可消失
            E('div', { id: 'wr-verwarn' }, this.renderVerWarn()),
            E('div', { class: 'wr-home-grid' }, [
                E('div', { id: 'wr-svc' }, this.renderServicePanel()),
                E('div', { id: 'wr-info' }, this.renderInfoPanel()),
            ]),
        ]);
    },
    handleSaveApply: null,
    handleSave: null,
    handleReset: null,
});
