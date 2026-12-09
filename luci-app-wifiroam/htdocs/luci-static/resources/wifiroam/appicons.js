'use strict';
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
    'live',
    'social',
    'shop',
    'music',
    'news',
    'office',
    'game',
    'web',
    'iot',
];
var CAT_NAME = {
    video: _('Video'),
    live: _('Live'),
    social: _('Social'),
    shop: _('Shopping'),
    music: _('Music'),
    news: _('News'),
    office: _('Office'),
    game: _('Games'),
    web: _('Web'),
    iot: _('Smart Home'),
};
function appIcon(id) {
    var file = APP_ICONS[id];
    if (!file) return null;
    return E('img', {
        class: 'wr-app-ico',
        src: L.resource('wifiroam/apps/' + file + '.png'),
        alt: '',
        'aria-hidden': 'true',
        style:
            'width:18px;height:18px;border-radius:4px;object-fit:contain;' +
            'flex:0 0 18px;display:inline-block;vertical-align:middle',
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
            appIcon(id),
            live
                ? E('span', { class: 'wr-app-live', title: _('In use'), style: 'flex:0 0 7px' })
                : null,
            E('span', { class: 'wr-app-name', style: 'line-height:1.35' }, name),
        ],
    );
}
return {
    APP_ICONS: APP_ICONS,
    CAT_ORDER: CAT_ORDER,
    CAT_NAME: CAT_NAME,
    appIcon: appIcon,
    appCell: appCell,
};
