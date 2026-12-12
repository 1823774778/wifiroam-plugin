把当前目录下的 apk 上传到路由器同一目录，然后执行：

apk add --allow-untrusted ucode-mod-socket*.apk wifiroam-*.apk luci-app-wifiroam-*.apk luci-i18n-wifiroam-zh-cn-*.apk

说明：SDK 产出的 apk 使用临时密钥签名，必须加 --allow-untrusted，
或先把 SDK 公钥加入 /etc/apk/keys。
