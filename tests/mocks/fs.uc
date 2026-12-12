/* In-memory fs stub used only by the offline regression tests. */
let files = {}, cmds = [], globs = {}, calls = [], writes = [], procs = [];

export function reset() { files = {}; cmds = []; globs = {}; calls = []; writes = []; procs = []; }
export function set_file(p, c) { files[p] = "" + c; }
export function del_file(p) { delete files[p]; }
export function set_cmd(prefix, out) { push(cmds, { prefix: prefix, out: out }); }
export function set_glob(pattern, list) { globs[pattern] = list; }
export function get_calls() { return calls; }
export function get_writes() { return writes; }

export function popen(cmd, mode) {
	push(calls, cmd);
	let out = null;
	/* later registrations win, so a test can override a command's output */
	for (let i = length(cmds) - 1; i >= 0; i--) {
		let c = cmds[i];
		if (index(cmd, c.prefix) == 0) {
			out = (type(c.out) == "function") ? c.out(cmd) : c.out;
			break;
		}
	}
	if (out == null)
		out = "";
	return {
		read: function(what) { return out; },
		close: function() {}
	};
}

export function readfile(p) { return (files[p] != null) ? files[p] : null; }
export function writefile(p, d) { push(writes, p); files[p] = "" + d; return true; }
export function access(p) { return (files[p] != null) ? 1 : 0; }
export function glob(pattern) {
	let r = globs[pattern];
	return (type(r) == "array") ? slice(r) : [];
}
export function mkdir(p) { files[p] = ""; return true; }
export function unlink(p) { delete files[p]; return true; }
export function readlink(p) { return null; }
export function stat(p) { return (files[p] != null) ? { mtime: 1, mode: 33188 } : null; }
export function error() { return null; }
