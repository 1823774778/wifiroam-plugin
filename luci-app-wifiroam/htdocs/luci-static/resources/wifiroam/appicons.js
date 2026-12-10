'use strict';
'require baseclass';
/*
 * Shared app icon / category helpers used by the topology client modal and
 * the dedicated app statistics page.
 */
var APP_ICONS = {
    wechat: 'wechat',
    qq: 'qq',
    douyin: 'douyin',
    kuaishou: 'kuaishou',
    bilibili: 'bilibili',
    xiaohongshu: 'xiaohongshu',
    weibo: 'weibo',
    taobao: 'taobao',
    iqiyi: 'iqiyi',
    netease_music: 'netease_music',
    youku: 'youku',
    mgtv: 'mgtv',
    zhihu: 'zhihu',
    toutiao: 'toutiao',
    xigua: 'xigua',
    jd: 'jd',
    pinduoduo: 'pinduoduo',
    meituan: 'meituan',
    eleme: 'eleme',
    dingtalk: 'dingtalk',
    baidu: 'baidu',
    ximalaya: 'ximalaya',
    huya: 'huya',
    douyu: 'douyu',
    mihoyo: 'mihoyo',
    kugou: 'kugou',
};
var CAT_ORDER = [
    'video',
    'chat',
    'game',
    'shopping',
    'music',
    'life',
    'finance',
    'tools',
    'employee',
    'download',
    'website',
    'live',
    'social',
    'shop',
    'news',
    'office',
    'web',
    'iot',
];
var CAT_NAME = {
    video: _('Video'),
    chat: _('Chat'),
    game: _('Games'),
    shopping: _('Shopping'),
    music: _('Music'),
    life: _('Life'),
    finance: _('Finance'),
    tools: _('Tools'),
    employee: _('Jobs'),
    download: _('Download'),
    website: _('Website'),
    live: _('Live'),
    social: _('Social'),
    shop: _('Shopping'),
    news: _('News'),
    office: _('Office'),
    web: _('Web'),
    iot: _('Smart Home'),
};
// cfg 使用数字应用 id，图标按应用名匹配
var APP_NAME_ICONS = {
    '微信': 'wechat',
    'QQ': 'qq',
    '抖音': 'douyin',
    'TikTok': 'douyin',
    '快手': 'kuaishou',
    '哔哩哔哩': 'bilibili',
    '小红书': 'xiaohongshu',
    '微博': 'weibo',
    '淘宝': 'taobao',
    '爱奇艺': 'iqiyi',
    '网易云音乐': 'netease_music',
    '优酷': 'youku',
    '芒果': 'mgtv',
    '知乎': 'zhihu',
    '今日头条': 'toutiao',
    '西瓜视频': 'xigua',
    '京东': 'jd',
    '拼多多': 'pinduoduo',
    '美团': 'meituan',
    '饿了么': 'eleme',
    '钉钉': 'dingtalk',
    '百度': 'baidu',
    '喜马拉雅': 'ximalaya',
    '虎牙': 'huya',
    '斗鱼': 'douyu',
    '原神': 'mihoyo',
    '酷狗': 'kugou',
};
// 没有品牌图标的 App 用首字色块兜底，避免列表出现“无图标”的空白
var FALLBACK_COLORS = [
    '#1e88e5', '#43a047', '#ef6c00', '#8e24aa', '#00897b',
    '#d81b60', '#5e35b1', '#546e7a', '#c62828', '#0277bd',
];
function fallbackColor(seed) {
    var s = String(seed || '?');
    var h = 0;
    for (var i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) >>> 0;
    return FALLBACK_COLORS[h % FALLBACK_COLORS.length];
}
function appIcon(id, name, size) {
    var file = APP_ICONS[id];
    if (!file && name) {
        for (var n in APP_NAME_ICONS)
            if (name.indexOf(n) >= 0) {
                file = APP_NAME_ICONS[n];
                break;
            }
    }
    var px = size || 18;
    if (!file) {
        var label = String(name || id || '?').trim().charAt(0).toUpperCase() || '?';
        return E(
            'span',
            {
                class: 'wr-app-ico wr-app-ico-fallback',
                'aria-hidden': 'true',
                style:
                    'width:' + px + 'px;height:' + px + 'px;border-radius:' +
                    (px >= 22 ? 6 : 4) + 'px;flex:0 0 ' + px + 'px;' +
                    'background:' + fallbackColor(name || id) + ';' +
                    'font-size:' + Math.round(px * 0.52) + 'px',
            },
            label,
        );
    }
    return E('img', {
        class: 'wr-app-ico',
        src: L.resource('wifiroam/apps/' + file + '.png'),
        alt: '',
        'aria-hidden': 'true',
        style:
            'width:' + px + 'px;height:' + px + 'px;border-radius:' +
            (px >= 22 ? 6 : 4) + 'px;object-fit:contain;' +
            'flex:0 0 ' + px + 'px;display:inline-block;vertical-align:middle',
    });
}
function appCell(id, name, live) {
    return E(
        'div',
        {
            class: 'wr-app-cell',
            style: 'display:flex;align-items:center;gap:0.45em;white-space:nowrap',
        },
        [
            appIcon(id, name),
            live
                ? E('span', { class: 'wr-app-live', title: _('In use'), style: 'flex:0 0 7px' })
                : null,
            E('span', { class: 'wr-app-name', style: 'line-height:1.35' }, name),
        ],
    );
}
return baseclass.extend({
    APP_ICONS: APP_ICONS,
    CAT_ORDER: CAT_ORDER,
    CAT_NAME: CAT_NAME,
    appIcon: appIcon,
    appCell: appCell,
});
