/* In-memory uloop stub used only by the offline regression tests. */
export const ULOOP_READ = 1;
export let timers = [], intervals = [], procs = [];

export function reset() { timers = []; intervals = []; procs = []; }
export function get_procs() { return procs; }
export function get_timers() { return timers; }
export function get_intervals() { return intervals; }
export function init() { return true; }
export function run() { return 0; }
export function handle() { return true; }
export function interval(ms, cb) { push(intervals, { ms: ms, cb: cb }); return true; }
export function timer(ms, cb) { push(timers, { ms: ms, cb: cb }); return true; }
export function timeout_set() { return true; }
export function process(cmd, args, env, cb) { push(procs, { cmd: cmd, args: args }); return true; }
export function run_now() {}
export function end() {}
