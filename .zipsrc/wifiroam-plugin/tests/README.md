# 离线回归测试

不依赖 LuCI 和路由器，直接用 ucode 解释器和 node 跑。

## 目录内容

| 文件 | 作用 |
| --- | --- |
| `test_daemon.uc` | 守护进程 `wifiroamd.uc` 的回归测试（142 项断言） |
| `mocks/*.uc` | ubus / uci / fs / uloop / socket / digest 的内存模拟桩 |
| `export_block.uc` | 追加到被测副本末尾的导出块，列出测试要调用的函数 |
| `build_daemon_copy.sh` | 从 `wifiroam/files/wifiroamd.uc` 生成测试用副本 |
| `test_frontend.js` | LuCI 前端 JS 的语法检查和 `setFormDisabled()` 行为测试 |
| `run.sh` | 一键执行全部测试 |

`daemon_under_test.uc` 是运行时生成的，不需要提交（已写入 `tests/.gitignore`）。

## 运行

```sh
sh tests/run.sh
```

需要 `ucode` 解释器。路由器上一般也有（`/usr/bin/ucode`），理论上把整个目录拷到路由器上也能跑，
但这条路径没有在真机上验证过，以电脑上的运行为准；
电脑上没有解释器的话，从 <https://github.com/jow-/ucode> 编译后用环境变量指定：

```sh
UCODE=/path/to/ucode sh tests/run.sh
```

如果装有 `node`，会顺带执行前端测试；没有则跳过。

## 测试在做什么

守护进程源码去掉末尾的 `main();`，把 `time()` 换成可控的假时钟后作为模块导入，
文件读写、外部命令、ubus 调用都走内存模拟桩。所以测试不会碰系统上的任何配置，
可以验证"经过多少秒之后会做什么"这类与时间有关的行为。

## 维护

- 改了 `wifiroamd.uc` 里被测函数的名字或签名时，同步修改 `export_block.uc` 和对应的 `test_daemon.uc` 用例。
- ucode 里**字符串不能用下标取字符**（`s[0]` 会报 `left-hand side expression is not an array or object`），模拟桩和被测代码都要用 `substr(s, i, 1)`。
- `wifiroamd.uc` 顶部到第一条 `import` 之间如果插入了内容，`build_daemon_copy.sh` 以最后一条 `import` 为分界，不需要改脚本。
